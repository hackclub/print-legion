# Joining Print Legion. Someone who signs in with Hack Club Auth and has no
# printer record lands here: their Slack ID and email come from Hack Club
# Auth (kept in the session, never from the form), and they fill in their
# country, bio and website.
class SignupsController < ApplicationController
  TTL = 30.minutes

  before_action :load_identity
  rate_limit to: 10, within: 1.minute, only: :create, with: -> { redirect_to join_path, alert: "Slow down a little, then try again." }

  def new
    @values = { name: @slack_name, country: "", bio: "", website: "" }
    prepare_form
  end

  def create
    @values = params.permit(:name, :country, :bio, :website).to_h.symbolize_keys.transform_values(&:to_s)
    eligibility = Eligibility.for(PrinterAccount::Account.new(slack_id: @signup["slack_id"], hackatime: nil), hca_id: @signup["hca_id"])
    begin
      # One sign-up per Slack ID, held in the database, so a double click
      # can't make two printer rows (which would lock them out).
      reservation = Event.create!(category: "audit", action: "signed_up", result: "sending", slack_id: @signup["slack_id"],
                                  dedupe_key: "signup:#{@signup["slack_id"]}", created_at: Time.current, updated_at: Time.current)
    rescue ActiveRecord::RecordNotUnique
      return redirect_to login_path, alert: "You've already signed up. Sign in again."
    end
    begin
      avatar = SlackDirectory.people([@signup["slack_id"]])[@signup["slack_id"]]&.avatar
      id = PrinterAccount.sign_up!(slack_id: @signup["slack_id"], email: @signup["email"], name: @values[:name],
                                   country: @values[:country], bio: @values[:bio], website: @values[:website],
                                   active: eligibility.can_activate?, avatar_url: avatar)
    rescue PrinterAccount::Invalid, PrinterAccount::Duplicate, AirtableClient::Error => e
      reservation.destroy
      flash.now[:alert] = e.is_a?(PrinterAccount::Invalid) ? e.message : "Couldn't save that to Airtable. Try again in a minute."
      prepare_form
      return render :new, status: :unprocessable_content
    end
    signup = @signup
    sign_in!(id, hca_id: signup["hca_id"], email: signup["email"], name: @values[:name].squish, slack_id: signup["slack_id"])
    reservation.update!(result: "ok", printer_id: id, printer_name: @values[:name].squish, summary: @values[:country], updated_at: Time.current)
    notice = eligibility.can_activate? ? "Welcome to Print Legion! You're on the printers page now." :
                                         "Welcome to Print Legion! You'll show as active once your eligibility checks pass."
    redirect_to dashboard_path, notice:
  end

  private

  def load_identity
    @signup = session[:signup]
    fresh = @signup.is_a?(Hash) && Time.now.to_i - @signup["at"].to_i < TTL.to_i
    unless fresh && @signup["slack_id"].to_s.match?(PrinterAccount::SLACK_ID)
      session.delete(:signup)
      return redirect_to login_path
    end
    @slack_name = SlackDirectory.people([@signup["slack_id"]])[@signup["slack_id"]]&.name.to_s
  end

  def prepare_form
    @countries = PrinterAccount.countries
    @eligibility = Eligibility.for(PrinterAccount::Account.new(slack_id: @signup["slack_id"], hackatime: nil), hca_id: @signup["hca_id"])
  rescue AirtableClient::Error
    @countries = []
  end
end
