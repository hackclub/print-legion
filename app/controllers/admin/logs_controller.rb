require "csv"

# The audit log (printer sign-ins, requests, submissions, cancellations) and
# the admin log (grants sent, topped up or cancelled, prizes, HCB). Both are
# kept for 3 months.
module Admin
  class LogsController < BaseController
    PER_PAGE = 100
    CSV_MAX = 10_000

    def audit = show_log("audit")
    def admin = show_log("admin")

    # Finishes an entry that stopped partway: the Airtable writes for a grant
    # HCB already sent, or the steps left of a print approval.
    def retry
      unless Event.claim_retry(params[:id])
        return redirect_to admin_log_path, alert: "Nothing to retry there, or it's already being retried."
      end
      event = Event.find(params[:id])
      if event.action == "print_approved"
        begin
          PrintCharger.run!(event)
          return redirect_to admin_log_path, notice: "Finished approving #{event.printer_name || "that"}'s print."
        rescue PrintCharger::Failed => e
          return redirect_to admin_log_path, alert: e.message
        end
      end
      if GrantSender.run_steps!(event)
        redirect_to admin_log_path, notice: "Airtable updated for #{event.printer_name || "that entry"}."
      else
        redirect_to admin_log_path, alert: "Airtable still didn't take it. Try again in a minute."
      end
    end

    # After checking HCB: did the money call the site was making when it
    # stopped go through?
    def resolve
      event = Event.find_by(id: params[:id], category: "admin")
      return redirect_to admin_log_path, alert: "Nothing to answer there." unless event&.needs_check?
      went_through = params[:went_through] == "1"
      # Take it, so two answers can't both apply.
      taken = Event.where(id: event.id, result: event.result).update_all(result: "resolving", updated_at: Time.current) == 1
      return redirect_to admin_log_path, alert: "Someone else just answered that one." unless taken
      event.reload
      if event.action == "print_approved"
        PrintCharger.resolve!(event, went_through:)
      else
        GrantSender.resolve!(event, went_through:)
      end
      Event.admin("hcb_checked", actor: admin_email, printer_id: event.printer_id, printer_name: event.printer_name, result: "ok",
                                 summary: "#{event.label} ##{event.id}: #{went_through ? "went through" : "didn't go through"} on HCB")
      notice = if event.destroyed? then "Got it. Nothing was sent, so it can be done again."
               elsif %w[grant_sent prize_sent].include?(event.action) then "Got it. Marked as sent and ticked off; add its Grants Issued row in Airtable by hand."
               else "Got it. Use retry to finish the rest."
               end
      redirect_to admin_log_path, notice:
    end

    private

    def show_log(category)
      @category = category
      @q = params[:q].to_s.strip.first(100)
      @kind = params[:kind].to_s
      @from = (Date.iso8601(params[:from].to_s) rescue nil)
      @to = (Date.iso8601(params[:to].to_s) rescue nil)
      @kinds = Event.where(category:).distinct.pluck(:action).sort_by { Event::ACTIONS.keys.index(_1) || 99 }

      scope = Event.where(category:).newest
      scope = scope.where(action: @kind) if Event::ACTIONS.key?(@kind)
      scope = scope.where(created_at: @from.beginning_of_day..) if @from
      scope = scope.where(created_at: ..@to.end_of_day) if @to
      if @q.present?
        like = "%#{Event.sanitize_sql_like(@q.downcase)}%"
        scope = scope.where("lower(coalesce(printer_name,'')) LIKE :q OR lower(coalesce(slack_id,'')) LIKE :q OR " \
                            "lower(coalesce(actor,'')) LIKE :q OR lower(coalesce(summary,'')) LIKE :q OR lower(coalesce(hcb_grant_id,'')) LIKE :q", q: like)
      end

      respond_to do |format|
        format.html do
          @page = [params[:page].to_i, 1].max
          @total = scope.count
          @events = scope.offset((@page - 1) * PER_PAGE).limit(PER_PAGE)
          render :index
        end
        format.csv do
          send_data to_csv(scope.limit(CSV_MAX)), type: "text/csv",
                                                  filename: "print-legion-#{category}-log-#{Date.current.iso8601}.csv"
        end
      end
    end

    def to_csv(events)
      CSV.generate do |csv|
        csv << %w[time action result admin printer slack_id amount_usd summary hcb_grant card_url]
        events.each do |e|
          csv << [e.created_at.utc.iso8601, e.action, e.result, e.actor, e.printer_name, e.slack_id,
                  e.amount_cents && format("%.2f", e.amount_cents / 100.0), e.summary, e.hcb_grant_id, e.details_hash["card_url"]]
            .map { |v| v.is_a?(String) && v.match?(/\A[=+\-@\t\r]/) ? "'#{v}" : v } # no spreadsheet formulas
        end
      end
    end
  end
end
