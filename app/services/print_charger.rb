# Approving a print charges its YSWS, in this order:
#
#   1. withdraw the cost from the recipient's card grant (back to the YSWS's
#      HCB organization). If the card has less than that (or has expired or
#      been cancelled), take what's left and ping the YSWS's organizers in
#      Slack, with the print's photo and details in the message's thread.
#      Organizers who opted out on the YSWS tab aren't pinged.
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
                   "shipping" => print.shipping, "message_url" => print.message_url, "organizers" => ysws.pinged,
                   "country" => print.country, "github_url" => print.github_url,
                   "state" => {} }.to_json
      )
      run!(event)
    rescue ActiveRecord::RecordNotUnique
      raise Failed, "That print was already approved or marked paid. Check the admin log."
    end

    # Does whatever steps are left. Returns the event; raises Failed with what
    # happened if a step failed (the event then holds a retry).
    #
    # Before each HCB money call the amount is saved as "withdrawing" or
    # "transferring". If the site dies mid-call, the next run finds that mark
    # with no result and stops, asking an admin to check HCB (see resolve!),
    # instead of possibly doing it twice.
    def run!(event)
      d = event.details_hash
      st = d["state"] ||= {}
      cost = event.amount_cents
      hcb = HcbClient.instance
      save = -> { event.update!(details: d.to_json, updated_at: Time.current) }
      step = "checking the recipient's card"

      if (pending = %w[withdrawing transferring].find { st.key?(_1) })
        event.update!(result: "needs_check", updated_at: Time.current)
        raise Failed, "The last try stopped while #{pending} #{usd(st[pending])}. Check HCB to see whether it went through, then pick an answer in the admin log."
      end

      unless st.key?("withdrawn")
        grant = hcb.card_grant_with_org(d["grant_id"])
        org = grant["organization"] || {}
        unless [org["slug"], org["id"]].compact.any? { _1.to_s.casecmp?(d["hcb_org"]) }
          nothing_done!(event, "The recipient's card was issued by #{org["name"] || org["slug"] || "another organization"}, not #{d["ysws"]} (#{d["hcb_org"]}). Check the YSWS or the card link.")
        end
        balance = grant["balance_cents"].to_i
        take = grant["status"] == "active" ? [balance, cost].min : 0
        st.merge!("card_balance" => balance, "card_amount" => grant["amount_cents"].to_i, "card_status" => grant["status"])
        if take.positive?
          step = "withdrawing #{usd(take)} from the recipient's card"
          st["withdrawing"] = take
          save.()
          hcb.withdraw_card_grant(d["grant_id"], amount_cents: take)
        end
        st.delete("withdrawing")
        st["withdrawn"] = take
        save.()
      end

      if st["withdrawn"] < cost && !st.key?("notified")
        step = "posting in Slack"
        ok, error, ts = SlackNotifier.post(CHANNEL, ping_message(d, st, cost))
        st["notified"] = ok ? "sent" : "failed: #{error}"
        if ok
          text, blocks = details_message(d, st, cost, event.printer_name)
          t_ok, t_error, = SlackNotifier.post(CHANNEL, text, blocks:, thread_ts: ts)
          st["thread"] = t_ok ? "sent" : "failed: #{t_error}"
        end
        save.()
      end

      unless st["transferred"]
        step = "transferring #{usd(cost)} from #{d["hcb_org"]} to Print Legion"
        st["transferring"] = cost
        save.()
        t = hcb.transfer(from: d["hcb_org"], to: HcbConfig::ORG, amount_cents: cost,
                         name: "Print Legion: #{d["ysws"]} print, #{d["weight"].to_f.round}g")
        st.delete("transferring")
        st["transferred"] = t["id"].presence || true
        save.()
      end

      unless st["airtable"]
        step = "ticking approved in Airtable"
        PrintReview.mark!(d["print_id"], approved: true, fulfilled: true)
        st["airtable"] = true
      end
      event.update!(result: "ok", details: d.except("error").to_json, updated_at: Time.current)
      RecipientCard.forget(d["grant_id"])
      event
    rescue Failed
      raise
    rescue HcbClient::Error => e
      raise Failed, e.message if e.message.start_with?("The recipient") # from nothing_done!
      st&.delete("withdrawing") if e.status.to_i.between?(400, 499) # HCB refused: nothing moved
      st&.delete("transferring") if e.status.to_i.between?(400, 499)
      fail_step!(event, d, "hcb_failed", "#{step}: #{e.is_a?(HcbClient::NotConnected) ? "HCB isn't connected (connect it on the HCB tab)" : e.message}")
    rescue AirtableClient::Error => e
      fail_step!(event, d, "airtable_failed", "#{step}: #{e.message}")
    rescue StandardError => e
      # Never leave an entry "sending": keep any withdrawing/transferring mark,
      # so the next run asks an admin to check HCB.
      Rails.logger.error("Print approval #{event.id} crashed while #{step}: #{e.class}: #{e.message}")
      event.update_columns(result: "hcb_failed", updated_at: Time.current,
                           details: (d || {}).merge("error" => "#{step}: #{e.class}: #{e.message}".first(300)).to_json)
      raise Failed, "Something broke while #{step}. Check the admin log before trying again."
    end

    # An admin's answer after checking HCB: did the call the site was making
    # when it stopped go through?
    def resolve!(event, went_through:)
      d = event.details_hash
      st = d["state"] || {}
      if (amount = st.delete("withdrawing"))
        st["withdrawn"] = amount if went_through
      elsif (amount = st.delete("transferring"))
        st["transferred"] = "checked by an admin" if went_through
      end
      event.update!(result: "hcb_failed", updated_at: Time.current, details: d.merge("state" => st).to_json)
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
      if st.except("card_balance", "card_amount", "card_status").empty? # nothing happened yet: free the print to be approved again
        event.destroy
        raise Failed, "HCB said no (#{message.delete_prefix("HCB ")}). Nothing was charged."
      end
      done = []
      done << "withdrew #{usd(st["withdrawn"])} from the card" if st.key?("withdrawn")
      done << "transferred the cost" if st["transferred"]
      event.update!(result:, updated_at: Time.current, details: details.merge("error" => message.first(300)).to_json)
      raise Failed, "Stopped partway: #{done.to_sentence.presence || "nothing moved"}, then #{result == "hcb_failed" ? "HCB" : "Airtable"} failed (#{message.first(220)}). Retry it from the admin log; finished steps won't repeat."
    end

    # The message in the channel: who to ping and what's wrong with the card.
    def ping_message(d, st, cost)
      pings = Array(d["organizers"]).grep(/\A[UW][A-Z0-9]{6,20}\z/).map { SlackNotifier.mention(_1) }.join(" ")
      problem = case st["card_status"]
                when "active" then "only had #{usd(st["card_balance"])} of the #{usd(cost)} it costs"
                when "canceled" then "was cancelled"
                else "has #{SlackNotifier.escape(st["card_status"].presence || "a problem")}"
                end
      ysws = SlackNotifier.escape(d["ysws"])
      text = "#{pings} A *#{ysws}* print was just approved on Print Legion, but the recipient's card grant #{problem}. " \
             "The full #{usd(cost)} is being charged to #{ysws}'s HCB organization instead. Details in the thread."
      text += "\n_(Nobody to ping for #{ysws}: no organizers are listed, or they've all opted out.)_" if pings.empty?
      text.strip
    end

    # The thread reply: the print's photo and everything about it.
    # Returns [fallback text, blocks].
    def details_message(d, st, cost, printer)
      image = begin
        PrintReview.find(d["print_id"]).images.first&.dig(:thumb) # fresh: Airtable's links expire
      rescue StandardError
        nil
      end
      weight = d["weight"].to_f.round(1).to_s.delete_suffix(".0")
      print_cents = (d["weight"].to_f / 1000 * PrintReview::PER_KG_CENTS).round
      shipping_cents = (d["shipping"].to_f * 100).round
      esc = SlackNotifier.method(:escape)
      card = "#{st["card_status"] == "canceled" ? "cancelled" : esc.(st["card_status"])} · #{usd(st["card_balance"])} left of #{usd(st["card_amount"])}"
      card += " (#{usd(st["withdrawn"])} taken off)" if st["withdrawn"].to_i.positive?
      fields = {
        "Recipient" => d["recipient"] ? SlackNotifier.mention(d["recipient"]) : "unknown",
        "Printer" => esc.(printer || "unknown"),
        "Weight" => "#{weight} g",
        "Country" => esc.(d["country"] || "not given"),
        "Print" => "#{usd(print_cents)} (#{weight} g × $50/kg)",
        "Shipping" => usd(shipping_cents),
        "Total" => "*#{usd(cost)}*",
        "Recipient's card" => card
      }
      links = [["Slack post", d["message_url"]], ["GitHub", d["github_url"]], ["card", d["card_url"]]]
              .filter_map { |label, url| "<#{url}|#{label}>" if url.to_s.match?(%r{\Ahttps://[^\s|>]+\z}) }
      blocks = [
        { type: "section", text: { type: "mrkdwn", text: "*#{esc.(d["ysws"])}* print · #{usd(cost)} charged to `#{esc.(d["hcb_org"])}` on HCB" } },
        { type: "section", fields: fields.map { |k, v| { type: "mrkdwn", text: "*#{k}*\n#{v}" } } }
      ]
      blocks << { type: "image", image_url: image, alt_text: "photo of the print" } if image.to_s.start_with?("https://")
      blocks << { type: "context", elements: [{ type: "mrkdwn", text: links.join(" · ") }] } if links.any?
      text = "#{esc.(d["ysws"])} print: #{weight} g, shipping #{usd(shipping_cents)}, total #{usd(cost)}. Recipient's card: #{card}."
      [text, blocks]
    end

    def usd(cents) = ActiveSupport::NumberHelper.number_to_currency(cents.to_i / 100.0)
  end
end
