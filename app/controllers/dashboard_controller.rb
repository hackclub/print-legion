# The signed-in printer's dashboard. Every action works on current_printer_id
# (from the session); no param can point it at another record.
class DashboardController < ApplicationController
  before_action :require_printer!
  before_action { response.headers["Cache-Control"] = "no-store" }
  rate_limit to: 10, within: 1.minute, only: %i[update_profile update_email request_shipping_grant cancel_grant],
             with: -> { redirect_to dashboard_path, alert: "Slow down a little, then try again." }

  rescue_from AirtableClient::Error, with: :airtable_down

  def show
    @account = PrinterAccount.load(current_printer_id)
    @eligibility = Eligibility.for(@account, hca_id: session[:hca_id])
    @countries = begin
      PrinterAccount.countries
    rescue AirtableClient::Error
      [@account.country].compact
    end
    # A failing check switches the printer off (and keeps them off: see update_profile).
    if @eligibility.locked? && @account.active
      PrinterAccount.update_details(current_printer_id, active: false)
      @account.active = false
      @switched_off = true
    end
  end

  def stats
    @account = PrinterAccount.load(current_printer_id)
    @prints = PrinterAccount.prints(@account)
    @recipients = SlackDirectory.people(@prints.filter_map { _1[:recipient] })
    @rank = rank_for(@account.id)
  end

  def grants
    @account = PrinterAccount.load(current_printer_id)
    @grants = begin
      GrantLedger.for_account(@account)
    rescue AirtableClient::Error => e # keep the email form usable
      Rails.logger.warn("Grants: #{e.message}")
      nil
    end
    if @grants
      status = ShippingGrantRequest.status_for(@account)
      @pending_request = status[:pending]
      @rejected_request = status[:rejected]
    end
    @cards = live_cards(@grants) if @grants&.any?
  end

  # Cancels one of this printer's own grant cards on HCB, returning what's left
  # on it. The grant must be linked to the signed-in printer in Airtable.
  def cancel_grant
    account = PrinterAccount.load(current_printer_id)
    id = "cdg_#{params[:grant]}"
    unless GrantLedger.for_account(account).any? { HcbClient.grant_id_from_url(_1[:url]) == id }
      return redirect_to dashboard_grants_path, alert: "That isn't one of your grants."
    end
    lock = "grant-cancel-lock:#{id}"
    unless Rails.cache.write(lock, true, unless_exist: true, expires_in: 30.seconds)
      return redirect_to dashboard_grants_path, alert: "That grant is already being cancelled."
    end
    GrantCard.forget(id)
    card = GrantCard.fetch(id)
    unless card&.cancelable?
      Rails.cache.delete(lock)
      return redirect_to dashboard_grants_path, alert: card ? "That grant is already #{card.status.humanize(capitalize: false)}." : "Couldn't reach HCB. Try again in a minute."
    end
    HcbClient.instance.cancel_card_grant(id)
    GrantCard.forget(id)
    Event.audit("grant_cancelled", hcb_grant_id: id, amount_cents: card.balance_cents, summary: card.purpose, **audit_who)
    Rails.logger.info("Grant #{id} cancelled by printer #{account.id}")
    redirect_to dashboard_grants_path, notice: "Grant cancelled. Anything left on it went back to Print Legion."
  rescue HcbClient::NotConnected
    Rails.cache.delete(lock) if lock
    redirect_to dashboard_grants_path, alert: "Grant cards can't be changed right now. Ask in #printing-legion."
  rescue HcbClient::Error => e
    Rails.logger.warn("Cancel #{id}: #{e.message}")
    Rails.cache.delete(lock) if lock
    GrantCard.forget(id) if id
    redirect_to dashboard_grants_path, alert: "HCB didn't cancel that grant. Try again in a minute."
  end

  # One click on the grants tab: a shipping grant request for this printer.
  def request_shipping_grant
    account = PrinterAccount.load(current_printer_id)
    if Eligibility.for(account, hca_id: session[:hca_id]).locked?
      return redirect_to dashboard_grants_path, alert: "You can't request a grant until your eligibility checks pass."
    end
    # A double click sends two requests at once; both would pass the pending
    # check before either row exists. Only one gets through this lock.
    lock = "grant-request-lock:#{account.id}"
    raise ShippingGrantRequest::AlreadyPending unless Rails.cache.write(lock, true, unless_exist: true, expires_in: 30.seconds)
    begin
      ShippingGrantRequest.create!(account)
      PrinterAccount.forget(account.id)
    rescue AirtableClient::Error
      Rails.cache.delete(lock) # nothing was made, so let them try again
      raise
    end
    Event.audit("grant_requested", summary: "Shipping grant", **audit_who)
    redirect_to dashboard_grants_path, notice: "Shipping grant requested! The card will go to #{account.email || "your email"}."
  rescue ShippingGrantRequest::AlreadyPending
    redirect_to dashboard_grants_path, alert: "You already have a shipping grant request waiting."
  end

  def update_profile
    raw = params[:profile]
    profile = raw.is_a?(ActionController::Parameters) ? raw.permit(:display_name, :bio, :website, :country, :active, :avatar) : {}
    active = profile.key?(:active) ? ActiveModel::Type::Boolean.new.cast(profile[:active]) : nil
    blocked = nil
    # Switching on needs both eligibility checks to pass, whatever the form sent.
    if active
      eligibility = Eligibility.for(PrinterAccount.load(current_printer_id), hca_id: session[:hca_id])
      unless eligibility.can_activate?
        active = nil
        blocked = "You can't switch to active right now (#{eligibility.reasons.presence&.to_sentence || "couldn't check your eligibility"})."
      end
    end
    saved = PrinterAccount.update_details(current_printer_id, name: profile[:display_name].presence, bio: profile[:bio],
                                                          website: profile[:website], country: profile[:country].presence, active:)
    if profile[:avatar].present?
      PrinterAccount.update_avatar(current_printer_id, profile[:avatar])
      saved << "picture"
    end
    notice = saved.any? ? "Saved your #{saved.to_sentence}." : ("Nothing to change." unless blocked)
    redirect_to dashboard_path, notice:, alert: blocked
  rescue PrinterAccount::Invalid => e
    redirect_to dashboard_path, alert: e.message
  end

  def update_email
    old, email = PrinterAccount.update_email(current_printer_id, params[:email])
    # Grants are paid to this address, so every change is on the audit log
    # and flagged to admins for a week.
    Event.audit("email_changed", summary: "#{old || "none"} → #{email}", **audit_who) if old != email
    redirect_to dashboard_grants_path, notice: "Email set to #{email}."
  rescue PrinterAccount::Invalid => e
    redirect_to dashboard_grants_path, alert: e.message
  end

  private

  # url => GrantCard::Info, or nil when HCB isn't connected or answering (the
  # tab then shows the Airtable details only).
  def live_cards(grants)
    GrantCard.for_urls(grants.filter_map { _1[:url] })
  rescue HcbClient::Error => e
    Rails.logger.warn("Grants: live card details unavailable: #{e.message}")
    nil
  end

  # Rank among active printers by prints shipped, ties broken by weight (the
  # same order as the public printers page).
  def rank_for(id)
    table = PrinterDirectory.stats["printers"]
    order = table.select { |_, s| s["prints"].positive? }.sort_by { |_, s| [-s["prints"], -s["grams"]] }.map(&:first)
    (i = order.index(id)) && { place: i + 1, of: order.size }
  end

  def airtable_down(error)
    Rails.logger.warn("Dashboard: #{error.message}")
    if error.message.include?("404") # record was deleted: sign out
      reset_session
      return redirect_to login_path
    end
    # A save that Airtable refused (e.g. the token lacks data.records:write).
    return redirect_to dashboard_path, alert: "Couldn't save that to Airtable. Try again in a minute." if request.patch?
    @message = "Airtable isn't answering right now. Try again in a minute."
    render "sessions/failed", status: :service_unavailable
  end
end
