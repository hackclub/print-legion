# Prizes from the current ladder (see PrizeLadder): who has earned what, what
# has gone out, and sending or marking the next one.
module Admin
  class PrizesController < BaseController
    def index
      @email_changes = Event.recent_email_changes
      @q = params[:q].to_s.strip.first(200)
      @show = params[:show] == "all" ? "all" : "owed"
      printers = @q.present? ? AdminDirectory.search(@q, limit: 200) : AdminDirectory.printers.values
      rows = printers.map { |p| [p, PrizeLadder.standings(p)] }
      @filament = rows.select { |_, s| s["filament"].owed? }.sort_by { |p, s| [-s["filament"].owed, -p.total_grams] }
      rows = rows.select { |_, s| s.values.any?(&:owed?) } if @show == "owed"
      @rows = rows.sort_by { |p, s| [-s.values.sum(&:owed), -p.total_prints, p.name.downcase] }.first(300)
    end

    def send_prize
      found = owed_standing or return
      printer, standing = found
      prize = standing.prize
      cents = cents_param(params[:amount]) || prize.amount_cents
      return back(alert: large_message(cents)) unless large_confirmed?(cents)
      event = GrantSender.send!(admin: admin_email, printer:, amount_cents: cents, airtable_purpose: prize.airtable_purpose,
                                kind: prize.key, one_time_use: false, dedupe_key: standing.key,
                                action: "prize_sent", summary: prize.airtable_purpose, steps: standing.steps)
      message = "#{helpers.number_to_currency(cents / 100.0)} #{prize.label} grant sent to #{printer.name} (#{printer.email})."
      back(**(event.result == "ok" ? { notice: message } : { alert: "#{message} HCB sent it, but Airtable wasn't updated. Retry it from the admin log." }))
    rescue GrantSender::AlreadyDone
      back(alert: "That prize was already sent or marked. Check the admin log.")
    rescue GrantSender::Failed => e
      back(alert: e.message)
    end

    def mark
      found = owed_standing or return
      printer, standing = found
      event = GrantSender.mark!(admin: admin_email, printer:, dedupe_key: standing.key,
                                summary: "#{standing.prize.airtable_purpose} (given without a grant)", steps: standing.steps)
      message = "Marked #{printer.name}'s #{standing.prize.label} as given."
      back(**(event.result == "ok" ? { notice: message } : { alert: "Airtable wasn't updated. Retry it from the admin log." }))
    rescue GrantSender::AlreadyDone
      back(alert: "That prize was already sent or marked. Check the admin log.")
    end

    private

    # The prize box again, read fresh, for the page to swap in.
    def prize_html
      printer = AdminDirectory.printer!(params[:printer])
      @email_changes = Event.recent_email_changes
      @async_html = render_to_string(partial: "admin/prizes/prize", formats: [:html],
                                     locals: { printer:, standing: PrizeLadder.standing(printer, params[:prize]) })
    rescue StandardError => e
      Rails.logger.warn("Prize box: #{e.class}: #{e.message}")
    end

    # Read fresh from Airtable, so nothing is paid twice off a stale page.
    def owed_standing
      printer = AdminDirectory.printer!(params[:printer])
      standing = PrizeLadder.standing(printer, params[:prize])
      return [printer, standing] if standing.owed?
      back(alert: "#{printer.name} isn't owed #{standing.prize.label} any more.")
      nil
    rescue AirtableClient::Error => e
      raise unless e.message.include?("404")
      back(alert: "That printer doesn't exist.")
      nil
    end

    def back(**flash)
      prize_html if async? && params[:printer] && params[:prize]
      redirect_to admin_prizes_path(q: params[:q].presence, show: params[:show].presence), **flash
    end
  end
end
