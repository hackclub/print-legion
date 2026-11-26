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
      event = Event.find_by(id: params[:id], category: "admin")
      return redirect_to admin_log_path, alert: "Nothing to retry there." unless event && Event.needs_retry.exists?(event.id)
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
