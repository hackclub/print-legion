# Every admin page: only for ADMIN_EMAILS (others get a 404), never cached.
module Admin
  class BaseController < ApplicationController
    before_action :require_admin!
    before_action { response.headers["Cache-Control"] = "no-store" }
    # Every admin form (sends, top-ups, cancels, prizes, retries).
    rate_limit to: 30, within: 1.minute, if: -> { request.post? }, name: "admin-writes",
               with: -> { redirect_back_or_to admin_root_path, alert: "Slow down a little, then try again." }

    rescue_from AirtableClient::Error do |e|
      Rails.logger.warn("Admin: #{e.message}")
      @message = "Airtable isn't answering right now. Try again in a minute."
      render "sessions/failed", status: :service_unavailable
    end

    private

    def admin_email = current_admin_email

    # Sending more than this needs the amount typed a second time.
    LARGE_CENTS = 100_00

    def large_confirmed?(cents) = cents <= LARGE_CENTS || cents_param(params[:confirm]) == cents

    def large_message(cents) = "That's #{helpers.number_to_currency(cents / 100.0)}, over $100: type the amount again in the confirm box."

    # "12.50" -> 1250, or nil.
    def cents_param(raw)
      s = raw.to_s.strip.delete_prefix("$")
      s.match?(/\A\d{1,4}(\.\d{1,2})?\z/) ? (s.to_f * 100).round : nil
    end
  end
end
