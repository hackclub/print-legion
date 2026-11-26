# Reviewing prints: check the details, fix the YSWS, weight or shipping, then
# approve (charges the YSWS: see PrintCharger) or mark approved and paid.
module Admin
  class PrintsController < BaseController
    STATUSES = %w[pending approved all].freeze

    def index
      @status = STATUSES.include?(params[:status]) ? params[:status] : "pending"
      @ysws = params[:ysws].to_s.strip.first(60).presence
      @prints = PrintReview.list(status: @status, ysws: @ysws).first(200)
      @printers = AdminDirectory.printers
      @recipients = SlackDirectory.people(@prints.filter_map(&:recipient))
      @ysws_rows = YswsDirectory.all.index_by { _1.name.downcase }
      @every_ysws = YswsDirectory.every_name
      @card_usage = (PrintReview.card_usage rescue {})
      @cards = begin
        RecipientCard.for_urls(@prints.reject(&:approved).map(&:recipient_grant))
      rescue HcbClient::Error => e
        Rails.logger.warn("Prints: recipient cards unavailable: #{e.message}")
        nil
      end
    end

    def update
      changes = PrintReview.edit!(params[:id], ysws: params[:ysws], weight: params[:weight], shipping: params[:shipping])
      if changes.empty?
        back(notice: "Nothing to change.")
      else
        printer = AdminDirectory.printers[PrintReview.find(params[:id]).printer_id] rescue nil
        summary = changes.map { |k, (from, to)| "#{k} #{from.inspect.delete('"')} → #{to.inspect.delete('"')}" }.join(", ")
        Event.admin("print_edited", actor: admin_email, printer_id: printer&.id, printer_name: printer&.name, slack_id: printer&.slack_id,
                                    result: "ok", summary:, details: { "print_id" => params[:id] })
        new_ysws = changes[:ysws] && YswsDirectory.find_by_name(changes[:ysws].last)
        note = new_ysws && !new_ysws.hcb_org ? " #{new_ysws.name} needs an HCB organization on the YSWS tab before it can be approved." : ""
        back(notice: "Saved: #{summary}.#{note}")
      end
    rescue PrintReview::Invalid, YswsDirectory::Invalid => e
      back(alert: e.message)
    end

    def approve
      cost = PrintReview.find(params[:id]).cost_cents
      return back(alert: large_message(cost)) unless large_confirmed?(cost)
      event = PrintCharger.approve!(admin: admin_email, print_id: params[:id])
      d = event.details_hash
      st = d["state"]
      usd = ->(cents) { helpers.number_to_currency(cents.to_i / 100.0) }
      message = "Approved. Charged #{usd.(event.amount_cents)} to #{d["ysws"]}"
      if st["withdrawn"].to_i >= event.amount_cents
        message += ", taken from the recipient's card."
      else
        pinged = Array(d["organizers"]).size
        slack = if st["notified"] != "sent" then "the Slack post failed (#{st["notified"]})"
                elsif pinged.zero? then "it was posted in Slack (no organizers to ping)"
                else "#{pinged} #{"organizer".pluralize(pinged)} #{pinged == 1 ? "was" : "were"} pinged in Slack"
                end
        card = st["card_status"] == "active" ? "the card only covered #{usd.(st["withdrawn"])}" : "the card was #{st["card_status"] == "canceled" ? "cancelled" : st["card_status"]}"
        message += ": #{card}, so #{slack}."
      end
      back(notice: message)
    rescue PrintCharger::Failed => e
      back(alert: e.message)
    end

    def mark_paid
      PrintCharger.mark_paid!(admin: admin_email, print_id: params[:id])
      back(notice: "Marked approved and paid. No money moved.")
    rescue PrintCharger::Failed => e
      back(alert: e.message)
    end

    private

    def back(**flash)
      redirect_to admin_prints_path(status: params[:status].presence, ysws: params[:filter_ysws].presence, anchor: params[:id] && "print-#{params[:id]}"), **flash
    end
  end
end
