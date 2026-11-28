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
    # kind: a GrantMessages key (purpose, invite message and instructions on HCB).
    def send!(admin:, printer:, amount_cents:, airtable_purpose:, kind:, one_time_use:, dedupe_key:,
              action: "grant_sent", summary: airtable_purpose, steps: [])
      raise Failed, "#{printer.name} has no email on their printer record." if printer.email.blank?
      raise Failed, "Amount must be between $1 and $500." unless amount_cents.between?(100, 50_000)

      # Saved as "sending" before HCB is asked: if the site dies before HCB
      # answers, the entry shows as stuck and an admin checks HCB (resolve!).
      # The follow-up Airtable steps are saved now too, so an admin's "it went
      # through" can still tick the request or prize off.
      event = reserve!(action:, admin:, printer:, amount_cents:, summary:, dedupe_key:, details: { "email" => printer.email, "steps" => steps })
      begin
        message = GrantMessages.for(kind)
        grant = HcbClient.instance.create_card_grant(amount_cents:, email: printer.email, purpose: message.purpose, one_time_use:,
                                                     invite_message: message.invite, instructions: message.instructions)
      rescue HcbClient::Error => e
        if e.status.to_i.between?(400, 499) || e.is_a?(HcbClient::NotConnected)
          event.destroy # HCB refused: nothing was sent, so free the key for another try
          raise Failed, "#{hcb_message(e)} Nothing was sent."
        end
        # No answer (timeout, 5xx): it may or may not have been sent.
        event.update_columns(result: "needs_check", updated_at: Time.current)
        raise Failed, "HCB didn't answer (#{e.message}), so the grant may or may not have gone out. Check HCB, then answer in the admin log."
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
      # One top-up per card at a time: the entry holds a unique key on the card
      # until HCB has answered (a double click gets AlreadyDone). A top-up HCB
      # never answered keeps the key until an admin checks HCB.
      # And none within 30 seconds of the last one, which catches a double
      # click whose first request already finished.
      raise AlreadyDone if Event.where(action: "grant_topped_up", hcb_grant_id: grant.hcb_id, created_at: 30.seconds.ago..).exists?
      new_amount = (grant.amount.to_f + amount_cents / 100.0).round(2)
      event = Event.create!(
        dedupe_key: "topup-lock:#{grant.hcb_id}",
        category: "admin", action: "grant_topped_up", result: "sending", actor: admin, created_at: Time.current, updated_at: Time.current,
        printer_id: printer&.id, printer_name: printer&.name, slack_id: printer&.slack_id, amount_cents:,
        hcb_grant_id: grant.hcb_id, summary: grant.purpose,
        details: { "card_url" => grant.url, "steps" => [{ "op" => "update", "table" => G[:table], "id" => grant.id,
                                                          "fields" => { G[:amount] => new_amount } }] }.to_json
      )
    rescue ActiveRecord::RecordNotUnique
      raise AlreadyDone
    else
      begin
        HcbClient.instance.topup_card_grant(grant.hcb_id, amount_cents:)
      rescue HcbClient::Error => e
        if e.status.to_i.between?(400, 499) || e.is_a?(HcbClient::NotConnected)
          event.destroy
          raise Failed, hcb_message(e)
        end
        event.update_columns(result: "needs_check", updated_at: Time.current)
        raise Failed, "HCB didn't answer (#{e.message}), so the top-up may or may not have happened. Check HCB, then answer in the admin log."
      end
      GrantCard.forget(grant.hcb_id)
      event.update_columns(dedupe_key: nil) # HCB answered: free the card for the next top-up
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
    def mark!(admin:, printer:, dedupe_key:, summary:, steps:, action: "prize_marked")
      event = reserve!(action:, admin:, printer:, amount_cents: nil, summary:, dedupe_key:,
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
      event.update!(result: "ok", updated_at: Time.current, details: details.merge("steps" => steps).except("error").to_json)
      true
    rescue AirtableClient::Error => e
      Rails.logger.warn("Admin log #{event.id}: Airtable write failed: #{e.message}")
      event.update!(result: "airtable_failed", updated_at: Time.current, details: details.merge("steps" => steps, "error" => e.message.first(200)).to_json)
      false
    rescue StandardError => e # never leave it "sending"
      event.update_columns(result: "airtable_failed", updated_at: Time.current,
                           details: details.merge("steps" => steps, "error" => "#{e.class}: #{e.message}".first(200)).to_json)
      raise
    ensure
      AdminDirectory.forget!
      PrinterAccount.forget(event.printer_id) if event.printer_id
    end

    # An admin's answer after checking HCB for a send or top-up that never
    # finished. Sent: carry on with the Airtable steps (a send's Grants Issued
    # row needs adding by hand, since HCB's grant id never arrived). Not sent:
    # drop the entry so it can be done again.
    def resolve!(event, went_through:)
      return event.destroy unless went_through
      if event.action == "grant_topped_up"
        event.update!(result: "airtable_failed", dedupe_key: nil, updated_at: Time.current) # retry does the Airtable step
      else
        event.update!(details: event.details_hash.merge("note" => "Sent on HCB; add its Grants Issued row by hand.").to_json)
        run_steps!(event) # tick the request or prize off (failures show a retry)
      end
    end

    private

    def reserve!(action:, admin:, printer:, amount_cents:, summary:, dedupe_key:, details:)
      Event.create!(category: "admin", action:, result: "sending", actor: admin, printer_id: printer&.id,
                    printer_name: printer&.name, slack_id: printer&.slack_id, amount_cents:, summary:,
                    dedupe_key:, details: details.to_json, created_at: Time.current, updated_at: Time.current)
    rescue ActiveRecord::RecordNotUnique
      raise AlreadyDone
    end

    def hcb_message(error)
      return "HCB isn't connected. Connect it on the HCB tab." if error.is_a?(HcbClient::NotConnected)
      "HCB said no (#{error.message.delete_prefix("HCB ")})."
    end
  end
end
