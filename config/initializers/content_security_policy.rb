# Content Security Policy: scripts only from this site (the loader's two
# inline scripts carry a per-request nonce), no framing, and forms may only
# post here or hand off to Hack Club Auth and HCB (the sign-in redirects).
# Inline style attributes are used for small things (progress bar widths),
# so styles allow 'unsafe-inline'.
Rails.application.configure do
  config.content_security_policy do |policy|
    policy.default_src :self
    policy.script_src :self
    policy.style_src :self, :unsafe_inline, "https://fonts.googleapis.com"
    policy.font_src :self, :data, "https://fonts.gstatic.com"
    policy.img_src :self, :https, :data, :blob # Airtable attachments, Slack avatars, Hack Club banner
    policy.connect_src :self
    policy.object_src :none
    policy.base_uri :self
    policy.frame_ancestors :none
    policy.form_action :self, -> { HackClubAuthConfig::HOST }, -> { HcbConfig::HOST } # read per request: those initializers load later
  end
  config.content_security_policy_nonce_generator = ->(_request) { SecureRandom.base64(16) }
  config.content_security_policy_nonce_directives = %w[script-src]
end
