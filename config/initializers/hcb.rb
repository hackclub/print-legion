# HCB (hcb.hackclub.com) v4 API, used to read, send and cancel grant cards.
#
# HCB only issues OAuth tokens, so the site connects once as the
# printlegion@hackclub.com account (an admin opens /admin/hcb and approves),
# then keeps that account's token in storage/ and refreshes it by itself.
module HcbConfig
  HOST = ENV["HCB_HOST"].presence || "https://hcb.hackclub.com"
  CLIENT_ID = ENV["HCB_CLIENT_ID"].presence
  CLIENT_SECRET = ENV["HCB_CLIENT_SECRET"].presence
  REDIRECT_URI = ENV["HCB_REDIRECT_URI"].presence # default: <site>/admin/hcb/callback
  # Must be scopes the HCB OAuth app has (space separated): card grants for
  # sending, cancelling and withdrawing; transfers for charging a YSWS's
  # organization when a print is approved.
  SCOPES = (ENV["HCB_SCOPES"].presence || "card_grants:write transfers:write").freeze
  ORG = ENV["HCB_ORG"].presence || "printing-legion"
  # Encrypted with the app's secret_key_base. Needs a persistent volume in production.
  TOKEN_PATH = Rails.root.join(ENV["HCB_TOKEN_PATH"].presence || "storage/hcb_token.enc")
  # Live card details are cached this long (seconds).
  CACHE_SECONDS = (ENV["HCB_CACHE_SECONDS"].presence || 120).to_i

  def self.configured? = CLIENT_ID.present? && CLIENT_SECRET.present?
end

# Who can open /admin pages: the verified Hack Club Auth email must be listed.
module AdminConfig
  EMAILS = ENV["ADMIN_EMAILS"].to_s.split(",").map { _1.strip.downcase }.reject(&:empty?).freeze

  def self.admin?(email) = email.is_a?(String) && EMAILS.include?(email.strip.downcase)
end
