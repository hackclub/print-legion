# Approving a print charges its YSWS, in this order:
#
#   1. withdraw the cost from the recipient's card grant (back to the YSWS's
#      HCB organization). If the card has less than that, take what's left and
#      ping the YSWS's organizers in Slack.
#   2. transfer the full cost from the YSWS's organization to Print Legion.
#   3. tick approved and fulfilled on the print.
#
# Each step is saved on the admin log entry as it finishes. If one fails, the
# entry shows a retry that carries on from that step, so nothing is withdrawn
# or transferred twice. The entry's key ("print:<id>:approve") also stops a
# print being approved twice, or approved after being marked paid.
class PrintCharger
  Failed = Class.new(StandardError) # message is safe to show admins
  CHANNEL = ENV["SLACK_REVIEW_CHANNEL"].presence || "C0BRL38V8H4"

  class << self
    def approve!(admin:, print_id:)
      print = PrintReview.find(print_id)
      raise Failed, "That print is already approved." if print.approved
      ysws = print.ysws && YswsDirectory.find_by_name(print.ysws)
      raise Failed, "#{print.ysws || "This print"} has no row on the YSWS tab yet. Add it there with its HCB organization." unless ysws
      raise Failed, "#{ysws.name} has no HCB organization set. Add it on the YSWS tab." unless ysws.hcb_org
      grant_id = HcbClient.grant_id_from_url(print.recipient_grant)
      raise Failed, "This print has no recipient grant link (hcb.hackclub.com/grants/…), so there's no card to charge. Use \"approved and paid\" if it was paid another way." unless grant_id
      cost = print.cost_cents
      raise Failed, "This print's cost is $0. Check the weight and shipping." unless cost.positive?

      printer = AdminDirectory.printers[print.printer_id]
      event = Event.create!(
        category: "admin", action: "print_approved", result: "sending", actor: admin, created_at: Time.current,
        printer_id: print.printer_id, printer_name: printer&.name, slack_id: printer&.slack_id, amount_cents: cost,
        summary: "#{ysws.name} · #{print.weight.to_f.round(1).to_s.delete_suffix(".0")} g", dedupe_key: "print:#{print.id}:approve",
        details: { "print_id" => print.id, "ysws" => ysws.name, "hcb_org" => ysws.hcb_org, "grant_id" => grant_id,
                   "card_url" => print.recipient_grant, "recipient" => print.recipient, "weight" => print.weight,
                   "shipping" => print.shipping, "message_url" => print.message_url, "organizers" => ysws.organizers,
                   "state" => {} }.to_json
      )
      run!(event)
    rescue ActiveRecord::RecordNotUnique
      raise Failed, "That print was already approved or marked paid. Check the admin log."
    end

    # Does whatever steps are left. Returns the event; raises Failed with what
    # happened if a step failed (the event then holds a retry).
    def run!(event)
      d = event.details_hash
      st = d["state"] ||= {}
      cost = event.amount_cents
      hcb = HcbClient.instance
      save = -> { event.update!(details: d.to_json) }

      unless st.key?("withdrawn")
        grant = hcb.card_grant_with_org(d["grant_id"])
        org = grant["organization"] || {}
        unless [org["slug"], org["id"]].compact.any? { _1.to_s.casecmp?(d["hcb_org"]) }
          nothing_done!(event, "The recipient's card was issued by #{org["name"] || org["slug"] || "another organization"}, not #{d["ysws"]} (#{d["hcb_org"]}). Check the YSWS or the card link.")
        end
        balance = grant["balance_cents"].to_i
        take = grant["status"] == "active" ? [balance, cost].min : 0
        hcb.withdraw_card_grant(d["grant_id"], amount_cents: take) if take.positive?
        st.merge!("withdrawn" => take, "card_balance" => balance, "card_status" => grant["status"])
        save.()
      end

      if st["withdrawn"] < cost && !st.key?("notified")
        ok, error = SlackNotifier.post(CHANNEL, short_message(d, st, cost, event.printer_name))
        st["notified"] = ok ? "sent" : "failed: #{error}"
        save.()
      end

      unless st["transferred"]
        name = "Print Legion: #{d["ysws"]} print, #{d["weight"].to_f.round}g"
        t = hcb.transfer(from: d["hcb_org"], to: HcbConfig::ORG, amount_cents: cost, name:)
        st["transferred"] = t["id"].presence || true
        save.()
      end

      unless st["airtable"]
        PrintReview.mark!(d["print_id"], approved: true, fulfilled: true)
        st["airtable"] = true
      end
      event.update!(result: "ok", details: d.except("error").to_json)
      RecipientCard.forget(d["grant_id"])
      event
    rescue HcbClient::Error => e
      raise Failed, e.message if e.message.start_with?("The recipient") # from nothing_done!
      fail_step!(event, d, "hcb_failed", e.is_a?(HcbClient::NotConnected) ? "HCB isn't connected (connect it on the HCB tab)" : e.message)
    rescue AirtableClient::Error => e
      fail_step!(event, d, "airtable_failed", e.message)
    end

    def mark_paid!(admin:, print_id:)
      print = PrintReview.find(print_id)
      raise Failed, "That print is already approved." if print.approved
      printer = AdminDirectory.printers[print.printer_id]
      event = Event.create!(
        category: "admin", action: "print_marked_paid", result: "ok", actor: admin, created_at: Time.current,
        printer_id: print.printer_id, printer_name: printer&.name, slack_id: printer&.slack_id, amount_cents: print.cost_cents,
        summary: "#{print.ysws || "no YSWS"} · paid another way", dedupe_key: "print:#{print.id}:approve",
        details: { "print_id" => print.id, "ysws" => print.ysws }.to_json
      )
      PrintReview.mark!(print.id, approved: true, fulfilled: true)
      event
    rescue ActiveRecord::RecordNotUnique
      raise Failed, "That print was already approved or marked paid. Check the admin log."
    rescue AirtableClient::Error
      event&.destroy
      raise Failed, "Airtable didn't save that. Nothing changed; try again."
    end

    private

    # A check failed before any money moved: drop the entry so it can be
    # approved again once fixed.
    def nothing_done!(event, message)
      event.destroy
      raise HcbClient::Error, message
    end

    def fail_step!(event, details, result, message)
      st = details["state"] || {}
      if st.empty? # nothing happened yet: free the print to be approved again
        event.destroy
        raise Failed, "HCB said no (#{message.delete_prefix("HCB ")}). Nothing was charged."
      end
      done = []
      done << "withdrew #{usd(st["withdrawn"])} from the card" if st.key?("withdrawn")
      done << "transferred the cost" if st["transferred"]
      event.update!(result:, details: details.merge("error" => message.first(300)).to_json)
      raise Failed, "Stopped partway: #{done.to_sentence.presence || "nothing moved"}, then #{result == "hcb_failed" ? "HCB" : "Airtable"} failed (#{message.first(120)}). Retry it from the admin log; finished steps won't repeat."
    end

    def short_message(d, st, cost, printer)
      pings = Array(d["organizers"]).map { "<@#{_1}>" }.join(" ")
      lines = []
      lines << "#{pings} heads up from Print Legion:".strip
      lines << "A *#{d["ysws"]}* print was approved, but the recipient's card grant #{st["card_status"] == "active" ? "only had #{usd(st["card_balance"])}" : "is #{st["card_status"]}"} of the #{usd(cost)} it costs. The full #{usd(cost)} is being charged to #{d["ysws"]}'s HCB instead#{st["withdrawn"].to_i.positive? ? " (the #{usd(st["withdrawn"])} on the card went back to #{d["ysws"]} first)" : ""}."
      lines << "• Recipient: #{d["recipient"] ? "<@#{d["recipient"]}>" : "unknown"} · printed by #{printer || "a Print Legion printer"}"
      lines << "• Weight #{d["weight"].to_f.round(1).to_s.delete_suffix(".0")} g, shipping #{usd((d["shipping"].to_f * 100).round)}, total #{usd(cost)}"
      lines << "• Card: #{d["card_url"]}" if d["card_url"]
      lines << "• Post: #{d["message_url"]}" if d["message_url"]
      lines << "(No organizers are listed for #{d["ysws"]} on Print Legion's YSWS tab.)" if Array(d["organizers"]).empty?
      lines.join("\n")
    end

    def usd(cents) = ActiveSupport::NumberHelper.number_to_currency(cents.to_i / 100.0)
  end
end
