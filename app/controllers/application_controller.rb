class ApplicationController < ActionController::Base
  # Signed-in printers keep their dashboard session this long.
  SESSION_TTL = 14.days

  helper_method :current_printer_id, :signed_in?, :admin?, :admin_only?

  private

  # The printer record this browser signed in as, from the encrypted session
  # cookie. This is the only thing that decides whose record the dashboard
  # reads or writes.
  def current_printer_id
    return @current_printer_id if defined?(@current_printer_id)
    id = session[:printer_id]
    @current_printer_id = id.is_a?(String) && session_fresh? ? id : nil
  end

  def session_fresh? = Time.now.to_i - session[:signed_in_at].to_i < SESSION_TTL.to_i

  def signed_in? = current_printer_id.present?

  def require_printer!
    return if signed_in?
    return redirect_to admin_root_path if admin? # admins without a printer record
    reset_session
    redirect_to login_path
  end

  # A new session on every sign-in, so a cookie planted beforehand is useless.
  def sign_in!(printer_id, hca_id: nil, email: nil, name: nil, slack_id: nil)
    reset_session
    session[:printer_id] = printer_id
    session[:hca_id] = hca_id # Hack Club Auth identity, for the eligibility check
    session[:email] = email # Hack Club Auth's verified email, for admin access
    session[:printer_name] = name # for the audit log
    session[:slack_id] = slack_id
    session[:signed_in_at] = Time.now.to_i
  end

  # Who did it, for audit log entries.
  def audit_who
    { printer_id: current_printer_id, printer_name: session[:printer_name], slack_id: session[:slack_id] }
  end

  # Admins are listed by email in ADMIN_EMAILS. The email is the one Hack Club
  # Auth gave at sign-in, never the editable printer email.
  # Admin pages move money, so admin access lasts 12 hours from sign-in (the
  # printer dashboard keeps its 14 days).
  ADMIN_TTL = 12.hours

  def admin? = session_fresh? && Time.now.to_i - session[:signed_in_at].to_i < ADMIN_TTL.to_i && AdminConfig.admin?(session[:email])

  # Signed in only as an admin (no printer record): admin pages only.
  def admin_only? = admin? && !signed_in?

  def current_admin_email = (session[:email].to_s.strip.downcase if admin?)

  # Anyone else gets the same 404 as a page that doesn't exist.
  def require_admin!
    raise ActionController::RoutingError, "Not Found" unless admin?
  end
end
