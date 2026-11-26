# Connects the HCB account that sends Print Legion's grants (OAuth). Only
# admins (ADMIN_EMAILS) can see or use it. Sign in to HCB as
# printlegion@hackclub.com before pressing "connect".
module Admin
  class HcbController < ApplicationController
    STATE_TTL = 10.minutes

    before_action :require_printer!
    before_action :require_admin!
    before_action { response.headers["Cache-Control"] = "no-store" }
    rate_limit to: 10, within: 1.minute, only: %i[connect callback]

    def show
      @configured = HcbConfig.configured?
      @connected = HcbTokenStore.connected?
      @connected_at = HcbTokenStore.connected_at
    end

    def connect
      return redirect_to admin_hcb_path, alert: "Set HCB_CLIENT_ID and HCB_CLIENT_SECRET in .env first." unless HcbConfig.configured?

      state = SecureRandom.urlsafe_base64(32)
      session[:hcb_state] = state
      session[:hcb_state_at] = Time.now.to_i
      redirect_to HcbClient.authorize_url(state:, redirect_uri:), allow_other_host: true
    end

    def callback
      expected = session.delete(:hcb_state)
      issued_at = session.delete(:hcb_state_at).to_i
      return redirect_to admin_hcb_path, alert: "HCB connection was cancelled." if params[:error].present?

      state, code = params[:state], params[:code]
      unless expected.is_a?(String) && state.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, state) &&
             Time.now.to_i - issued_at < STATE_TTL.to_i && code.is_a?(String) && code.length.between?(1, 512)
        return redirect_to admin_hcb_path, alert: "That HCB link has expired. Try connecting again."
      end

      HcbTokenStore.save(HcbClient.exchange_code(code:, redirect_uri:))
      Rails.logger.info("HCB connected by #{session[:email]}")
      redirect_to admin_hcb_path, notice: "HCB connected."
    rescue HcbClient::Error, ArgumentError => e
      Rails.logger.warn("HCB connect failed: #{e.message}")
      redirect_to admin_hcb_path, alert: "HCB didn't accept that. Try connecting again."
    end

    private

    def redirect_uri = HcbConfig::REDIRECT_URI || "#{request.base_url}/admin/hcb/callback"
  end
end
