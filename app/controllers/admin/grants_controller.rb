# Shipping grant requests waiting to be sent, and looking up, topping up or
# cancelling any of Print Legion's grant cards.
module Admin
  class GrantsController < BaseController
    def index
      @requests = ShippingQueue.pending
      @printers = AdminDirectory.printers
      @default_cents = ShippingQueue.default_cents
      @email_changes = Event.recent_email_changes
      queue_printers = @requests.filter_map { @printers[_1.printer_id] }.uniq
      @eligibility = checks_for(queue_printers)
      @last_grants = queue_printers.to_h { |p| [p.id, AdminDirectory.grants_for(p.id)] }
      lookup(params[:q]) if params[:q].present?
    end

    def send_request
      request = ShippingQueue.find(params[:request])
      return redirect_to admin_grants_path, alert: "That request was already sent." if request.sent
      return redirect_to admin_grants_path, alert: "That request isn't linked to a printer." unless request.printer_id
      cents = cents_param(params[:amount]) or return redirect_to admin_grants_path, alert: "Enter an amount like 10 or 12.50."
      return redirect_to admin_grants_path, alert: large_message(cents) unless large_confirmed?(cents)
      printer = AdminDirectory.printer!(request.printer_id)
      event = GrantSender.send!(admin: admin_email, printer:, amount_cents: cents, airtable_purpose: "Shipping Grant",
                                hcb_purpose: "Shipping Grant", one_time_use: true, dedupe_key: "shipping:#{request.id}",
                                steps: [ShippingQueue.mark_sent_step(request)])
      redirect_to admin_grants_path, **sent_flash(event, "#{helpers.number_to_currency(cents / 100.0)} shipping grant sent to #{printer.name} (#{printer.email}).")
    rescue GrantSender::AlreadyDone
      redirect_to admin_grants_path, alert: "That request is already being sent, or was sent. Check the admin log."
    rescue GrantSender::Failed => e
      redirect_to admin_grants_path, alert: e.message
    end

    def topup
      grant = AdminDirectory.grant_by_hcb_id("cdg_#{params[:grant]}") or return not_ours
      cents = cents_param(params[:amount]) or return redirect_back_to(alert: "Enter an amount like 5 or 2.50.")
      return redirect_back_to(alert: large_message(cents)) unless large_confirmed?(cents)
      printer = AdminDirectory.printers[grant.printer_id]
      event = GrantSender.top_up!(admin: admin_email, grant:, printer:, amount_cents: cents)
      redirect_back_to(**sent_flash(event, "Added #{helpers.number_to_currency(cents / 100.0)} to #{printer&.name || "that"}'s #{grant.purpose || "grant"}."))
    rescue GrantSender::AlreadyDone
      redirect_back_to(alert: "That card was just topped up (or is being). Wait 30 seconds and check it before topping up again.")
    rescue GrantSender::Failed => e
      redirect_back_to(alert: e.message)
    end

    def cancel
      grant = AdminDirectory.grant_by_hcb_id("cdg_#{params[:grant]}") or return not_ours
      printer = AdminDirectory.printers[grant.printer_id]
      GrantSender.cancel!(admin: admin_email, grant:, printer:)
      redirect_back_to(notice: "Cancelled #{printer&.name || "that"}'s #{grant.purpose || "grant"}. What was left went back to Print Legion.")
    rescue GrantSender::Failed => e
      redirect_back_to(alert: e.message)
    end

    private

    # Card link, or a printer's name, Slack ID or email.
    def lookup(query)
      @q = query.to_s.strip.first(200)
      if (hcb_id = HcbClient.grant_id_from_url(@q))
        grant = AdminDirectory.grant_by_hcb_id(hcb_id)
        @lookup = grant ? [[AdminDirectory.printers[grant.printer_id], [grant]]] : []
        @lookup_note = "That card isn't in Grants Issued, so it isn't one of Print Legion's." unless grant
      else
        @lookup = AdminDirectory.search(@q, limit: 5).map { |p| [p, AdminDirectory.grants_for(p.id).first(12)] }
      end
      urls = @lookup.flat_map { _2 }.filter_map(&:url)
      @cards = begin
        GrantCard.for_urls(urls)
      rescue HcbClient::Error => e
        Rails.logger.warn("Admin lookup: #{e.message}")
        nil
      end
    end

    def checks_for(printers)
      jobs = printers.map { |p| -> { [p.id, Eligibility.for(p.eligibility_account, hca_id: nil)] } }
      ActiveSupport::Dependencies.interlock.permit_concurrent_loads do
        jobs.each_slice(4).flat_map { |batch| batch.map { |j| Thread.new { Rails.application.executor.wrap { j.call } } }.map(&:value) }
      end.to_h
    end

    def sent_flash(event, message)
      if event.result == "ok" then { notice: message }
      else { alert: "#{message} HCB sent it, but Airtable wasn't updated. Retry it from the admin log." }
      end
    end

    def not_ours = redirect_back_to(alert: "That grant isn't one of Print Legion's (it's not in Grants Issued).")

    def redirect_back_to(**flash)
      q = params[:q].to_s.strip.first(200).presence
      redirect_to admin_grants_path(q:, anchor: q && "lookup"), **flash
    end
  end
end
