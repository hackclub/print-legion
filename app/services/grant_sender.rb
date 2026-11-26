# Sends, tops up and cancels HCB card grants for admins, and records each one
# in the admin log.
#
# A send is reserved in the log first (a unique key per request or prize
# step), so a double click or two admins at once can't pay twice. Once HCB has
# sent the money, the Airtable writes (the Grants Issued row and whatever the
# prize ticks off) are kept on the log entry; if Airtable fails they can be
# retried from the admin log without touching HCB again.
class GrantSender
  G = AirtableConfig::GRANTS
  AlreadyDone = Class.new(StandardError)
  Failed = Class.new(StandardError) # message is safe to show admins

  class << self
    # steps: Airtable writes to make after the Grants Issued row, e.g.
    # [{ "op" => "update", "table" => …, "id" => …, "fields" => { … } }]
    def send!(admin:, printer:, amount_cents:, airtable_purpose:, hcb_purpose:, one_time_use:, dedupe_key:,
              action: "grant_sent", summary: airtable_purpose, steps: [])
      raise Failed, "#{printer.name} has no email on their printer record." if printer.email.blank?
      raise Failed, "Amount must be between $1 and $500." unless amount_cents.between?(100, 50_000)

      event = reserve!(action:, admin:, printer:, amount_cents:, summary:, dedupe_key:, details: { "email" => printer.email })
      begin
        grant = HcbClient.instance.create_card_grant(amount_cents:, email: printer.email, purpose: hcb_purpose, one_time_use:)
      rescue HcbClient::Error => e
        event.destroy # nothing was sent: free the key so it can be tried again
        raise Failed, "#{hcb_message(e)} Nothing was sent."
      end

      hcb_id = grant["id"].to_s
      url = "https://hcb.hackclub.com/grants/#{hcb_id.delete_prefix("cdg_")}"
      issued = { "op" => "create", "table" => G[:table], "fields" => {
        G[:card_url] => url, G[:printer] => [printer.id], G[:purpose] => airtable_purpose,
        G[:amount] => amount_cents / 100.0, G[:issued] => Date.current.iso8601
      } }
      event.update!(hcb_grant_id: hcb_id, details: event.details_hash.merge("card_url" => url, "steps" => [issued, *steps]).to_json)
      run_steps!(event)
      event
    end

    # Adds money to one of Print Legion's grants and raises its Airtable amount.
    def top_up!(admin:, grant:, printer:, amount_cents:)
      raise Failed, "Top-ups must be between $1 and $500." unless amount_cents.between?(100, 50_000)
      raise Failed, "That grant has no HCB link." unless grant.hcb_id
      lock = "topup-lock:#{grant.hcb_id}"
      raise AlreadyDone unless Rails.cache.write(lock, true, unless_exist: true, expires_in: 20.seconds)

      begin
        HcbClient.instance.topup_card_grant(grant.hcb_id, amount_cents:)
      rescue HcbClient::Error => e
        Rails.cache.delete(lock)
        raise Failed, hcb_message(e)
      end
      GrantCard.forget(grant.hcb_id)
      new_amount = (grant.amount.to_f + amount_cents / 100.0).round(2)
      event = Event.create!(
        category: "admin", action: "grant_topped_up", result: "sending", actor: admin, created_at: Time.current,
        printer_id: printer&.id, printer_name: printer&.name, slack_id: printer&.slack_id, amount_cents:,
        hcb_grant_id: grant.hcb_id, summary: grant.purpose,
        details: { "card_url" => grant.url, "steps" => [{ "op" => "update", "table" => G[:table], "id" => grant.id,
                                                          "fields" => { G[:amount] => new_amount } }] }.to_json
      )
      run_steps!(event)
      event
    end

    def cancel!(admin:, grant:, printer:)
      raise Failed, "That grant has no HCB link." unless grant.hcb_id
      card = GrantCard.fetch(grant.hcb_id.tap { GrantCard.forget(_1) })
      raise Failed, "Couldn't reach HCB. Try again in a minute." unless card
      raise Failed, "That grant is already #{card.status.humanize(capitalize: false)}." unless card.cancelable?
      begin
        HcbClient.instance.cancel_card_grant(grant.hcb_id)
      rescue HcbClient::Error => e
        raise Failed, hcb_message(e)
      ensure
        GrantCard.forget(grant.hcb_id)
      end
      Event.admin("grant_cancelled", actor: admin, printer_id: printer&.id, printer_name: printer&.name,
                                     slack_id: printer&.slack_id, hcb_grant_id: grant.hcb_id, amount_cents: card.balance_cents,
                                     summary: grant.purpose, result: "ok", details: { "card_url" => grant.url })
    end

    # Admin-only Airtable change with no money involved (e.g. a prize given by
    # hand), reserved the same way so it can't happen twice.
    def mark!(admin:, printer:, dedupe_key:, summary:, steps:)
      event = reserve!(action: "prize_marked", admin:, printer:, amount_cents: nil, summary:, dedupe_key:,
                       details: { "steps" => steps })
      run_steps!(event)
      event
    end

    # Makes the Airtable writes still to do. True when all are done.
    def run_steps!(event)
      details = event.details_hash
      steps = details["steps"] || []
      client = AirtableClient.instance
      steps.each do |s|
        next if s["done"]
        s["op"] == "create" ? client.create(s["table"], s["fields"]) : client.update(s["table"], s["id"], s["fields"])
        s["done"] = true
      end
      event.update!(result: "ok", details: details.merge("steps" => steps).except("error").to_json)
      true
    rescue AirtableClient::Error => e
      Rails.logger.warn("Admin log #{event.id}: Airtable write failed: #{e.message}")
      event.update!(result: "airtable_failed", details: details.merge("steps" => steps, "error" => e.message.first(200)).to_json)
      false
    ensure
      AdminDirectory.forget!
    end

    private

    def reserve!(action:, admin:, printer:, amount_cents:, summary:, dedupe_key:, details:)
      Event.create!(category: "admin", action:, result: "sending", actor: admin, printer_id: printer.id,
                    printer_name: printer.name, slack_id: printer.slack_id, amount_cents:, summary:,
                    dedupe_key:, details: details.to_json, created_at: Time.current)
    rescue ActiveRecord::RecordNotUnique
      raise AlreadyDone
    end

    def hcb_message(error)
      return "HCB isn't connected. Connect it on the HCB tab." if error.is_a?(HcbClient::NotConnected)
      "HCB said no (#{error.message.delete_prefix("HCB ")})."
    end
  end
end
