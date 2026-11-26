# Sign-in with Hack Club Auth (OAuth authorization-code flow).
class SessionsController < ApplicationController
  STATE_TTL = 10.minutes

  rate_limit to: 20, within: 1.minute, only: %i[new callback]

  def new
    return redirect_to dashboard_path if signed_in?
    return redirect_to admin_root_path if admin?
    return render :unavailable, status: :service_unavailable unless HackClubAuthConfig.configured?

    state = SecureRandom.urlsafe_base64(32)
    session[:oauth_state] = state
    session[:oauth_state_at] = Time.now.to_i
    redirect_to HackClubAuth.authorize_url(state:, redirect_uri:), allow_other_host: true
  end

  def callback
    expected = session.delete(:oauth_state)
    issued_at = session.delete(:oauth_state_at).to_i
    return failed("Sign-in was cancelled.") if params[:error].present?

    state, code = params[:state], params[:code]
    unless expected.is_a?(String) && state.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, state) &&
           Time.now.to_i - issued_at < STATE_TTL.to_i
      return failed("That sign-in link has expired. Give it another go.")
    end
    return failed("Hack Club Auth didn't send a sign-in code.") unless code.is_a?(String) && code.length.between?(1, 512)

    identity = HackClubAuth.identify(code:, redirect_uri:)
    printer_id = identity.slack_id && PrinterAccount.record_id_for(identity)
    if printer_id
      name = (PrinterAccount.load(printer_id).name rescue nil)
      sign_in!(printer_id, hca_id: identity.id, email: identity.email, name:, slack_id: identity.slack_id)
      Event.audit("sign_in", result: "signed_in", **audit_who)
      redirect_to dashboard_path
    elsif AdminConfig.admin?(identity.email) # an admin who isn't a printer
      sign_in!(nil, hca_id: identity.id, email: identity.email, slack_id: identity.slack_id)
      Event.audit("sign_in", result: "admin_only", actor: identity.email.downcase, slack_id: identity.slack_id)
      redirect_to admin_root_path
    elsif identity.slack_id # new: join Print Legion
      reset_session
      session[:signup] = { "slack_id" => identity.slack_id, "email" => identity.email, "hca_id" => identity.id, "at" => Time.now.to_i }
      Event.audit("sign_in", result: "new_printer", slack_id: identity.slack_id)
      redirect_to join_path
    else
      reset_session
      Event.audit("sign_in", result: "no_slack_id")
      render :no_slack, status: :forbidden
    end
  rescue PrinterAccount::Duplicate
    reset_session
    failed("There's more than one printer record with your Slack ID, so we can't tell which is yours. Ask in #printing-legion to get them merged.")
  rescue HackClubAuth::Error, AirtableClient::Error => e
    Rails.logger.warn("Sign-in failed: #{e.class}: #{e.message}")
    failed("We couldn't finish signing you in. Try again in a minute.")
  end

  def destroy
    Event.audit("sign_out", actor: current_admin_email, **audit_who) if signed_in? || admin?
    reset_session
    redirect_to root_path
  end

  # Development only (the route doesn't exist elsewhere), and only from this
  # machine: sign in as any printer record without Hack Club Auth, to work on
  # the dashboard offline. A dev server that's reachable from outside still
  # can't be used to sign in as someone.
  def dev
    raise ActionController::RoutingError, "Not Found" unless Rails.env.development? && request.local?
    # Signing in as an admin without Hack Club Auth needs DEV_ADMIN_LOGIN=1 too:
    # a dev machine may hold a real HCB token.
    if (params[:id] == "admin" || params[:email].present?) && ENV["DEV_ADMIN_LOGIN"] != "1"
      raise ActionController::RoutingError, "Not Found"
    end
    if params[:id] == "admin" # /dev/login/admin?email=…: an admin with no printer record
      sign_in!(nil, email: params[:email].presence)
      return redirect_to admin_root_path
    end
    account = PrinterAccount.load(params[:id]) # must be a real printer record
    sign_in!(params[:id], email: params[:email].presence, name: account.name, slack_id: account.slack_id) # ?email= to try admin pages
    redirect_to dashboard_path
  rescue ArgumentError, AirtableClient::Error
    raise ActionController::RoutingError, "Not Found"
  end

  private

  def redirect_uri = HackClubAuthConfig::REDIRECT_URI || "#{request.base_url}/oauth/callback"

  def failed(message)
    @message = message
    render :failed, status: :unprocessable_content
  end
end
