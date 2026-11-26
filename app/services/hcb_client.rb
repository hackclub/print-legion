require "net/http"
require "json"

# HCB v4 API client (https://hcb.hackclub.com/api/v4), acting as the connected
# account (see HcbTokenStore). Only the card grant endpoints the site uses.
class HcbClient
  class Error < StandardError
    attr_reader :status, :code

    def initialize(message, status: nil, code: nil)
      super(message)
      @status = status
      @code = code
    end
  end
  NotConnected = Class.new(Error)

  # Grant links as stored in Airtable: https://hcb.hackclub.com/grants/<hashid>
  GRANT_URL = %r{\Ahttps://hcb\.hackclub\.com/grants/([A-Za-z0-9]{4,32})/?\z}
  PUBLIC_ID = /\A[a-z]{3}_[A-Za-z0-9]{4,32}\z/

  # "https://hcb.hackclub.com/grants/AbC123" -> "cdg_AbC123" (the API id).
  def self.grant_id_from_url(url)
    (m = url.to_s.strip.match(GRANT_URL)) && "cdg_#{m[1]}"
  end

  def self.instance = @instance ||= new

  # --- OAuth (authorization code, then refresh) -----------------------------

  def self.authorize_url(state:, redirect_uri:)
    query = URI.encode_www_form(client_id: HcbConfig::CLIENT_ID, redirect_uri:, response_type: "code",
                                scope: HcbConfig::SCOPES, state:)
    "#{HcbConfig::HOST}/api/v4/oauth/authorize?#{query}"
  end

  def self.exchange_code(code:, redirect_uri:)
    token_request(grant_type: "authorization_code", code:, redirect_uri:)
  end

  def self.refresh_token(refresh_token)
    token_request(grant_type: "refresh_token", refresh_token:)
  rescue Error => e
    # A spent or revoked refresh token can't come back: drop it, so admins see
    # "connect HCB" instead of a stream of failures.
    if [400, 401].include?(e.status)
      HcbTokenStore.clear!
      raise NotConnected, "HCB refused the saved token (#{e.code || e.status}). Reconnect HCB."
    end
    raise
  end

  def self.token_request(**params)
    uri = URI("#{HcbConfig::HOST}/api/v4/oauth/token")
    req = Net::HTTP::Post.new(uri)
    req["Accept"] = "application/json"
    req.set_form_data(params.merge(client_id: HcbConfig::CLIENT_ID, client_secret: HcbConfig::CLIENT_SECRET))
    new.send(:handle, new.send(:http, uri) { _1.request(req) })
  end

  # --- Card grants ------------------------------------------------------------

  # amount_cents, status (active/canceled/expired), expires_on, purpose,
  # balance_cents, card_id, ...
  def card_grant(id) = get("/api/v4/card_grants/#{id!(id)}?expand=balance_cents")

  # Same, with the organization that issued it (id, slug, name).
  def card_grant_with_org(id) = get("/api/v4/card_grants/#{id!(id)}?expand=balance_cents,organization,user")

  # status (active, frozen, inactive, canceled, ...), last4, ...
  def card(id) = get("/api/v4/cards/#{id!(id)}")

  # Takes money off a card grant, back to the organization that issued it.
  def withdraw_card_grant(id, amount_cents:) = post("/api/v4/card_grants/#{id!(id)}/withdraw", amount_cents: cents!(amount_cents))

  # id, slug, name, ... of an organization (to check a slug before saving it).
  def organization(slug) = get("/api/v4/organizations/#{org!(slug)}")

  # Moves money from one HCB organization to another (needs transfers:write
  # and a manager on the source organization).
  def transfer(from:, to:, amount_cents:, name:)
    post("/api/v4/organizations/#{org!(from)}/transfers", to_organization_id: org!(to), amount_cents: cents!(amount_cents), name: name.to_s.first(100))
  end

  # Returns the remaining balance to the organization. Can't be undone.
  def cancel_card_grant(id) = post("/api/v4/card_grants/#{id!(id)}/cancel")

  def topup_card_grant(id, amount_cents:) = post("/api/v4/card_grants/#{id!(id)}/topup", amount_cents: cents!(amount_cents))

  def create_card_grant(amount_cents:, email:, purpose:, one_time_use: true, **options)
    allowed = options.slice(:merchant_lock, :category_lock, :keyword_lock, :instructions, :invite_message,
                            :pre_authorization_required, :expiration_at)
    post("/api/v4/organizations/#{HcbConfig::ORG}/card_grants",
         amount_cents: cents!(amount_cents), email:, purpose:, one_time_use:, **allowed)
  end

  private

  def get(path) = authed(Net::HTTP::Get, path)

  def post(path, body = {}) = authed(Net::HTTP::Post, path, body)

  # Sends with the stored token; on a 401, refreshes once and retries.
  def authed(verb, path, body = nil)
    token = HcbTokenStore.access_token
    attempt = lambda do |t|
      uri = URI("#{HcbConfig::HOST}#{path}")
      req = verb.new(uri)
      req["Accept"] = "application/json"
      req["Authorization"] = "Bearer #{t}"
      if body
        req["Content-Type"] = "application/json"
        req.body = body.to_json
      end
      http(uri) { _1.request(req) }
    end
    response = attempt.(token)
    response = attempt.(HcbTokenStore.access_token(stale: token)) if response.code == "401"
    handle(response)
  rescue HcbTokenStore::NotConnected => e
    raise NotConnected, e.message
  end

  def handle(response)
    body = begin
      JSON.parse(response.body.presence || "{}")
    rescue JSON::ParserError
      {}
    end
    return body if response.is_a?(Net::HTTPSuccess)

    code = body["error"] if body.is_a?(Hash)
    detail = Array(body["messages"]).join(", ").presence if body.is_a?(Hash)
    raise Error.new(["HCB #{response.code}", code, detail].compact.join(": "), status: response.code.to_i, code:)
  end

  def http(uri, &)
    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 15, &)
  rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
    raise Error, "HCB unreachable: #{e.class}"
  end

  def id!(id)
    id.to_s.match?(PUBLIC_ID) ? id : raise(ArgumentError, "not an HCB id: #{id.inspect}")
  end

  ORG = /\A[a-z0-9][a-z0-9_-]{0,80}\z/i

  def org!(slug)
    slug.to_s.match?(ORG) ? slug.to_s : raise(ArgumentError, "not an HCB organization: #{slug.inspect}")
  end

  def cents!(n)
    Integer(n).tap { raise ArgumentError, "amount must be positive" unless _1.positive? }
  end
end
