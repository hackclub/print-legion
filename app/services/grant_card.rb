# Live details of a grant card from HCB, for the grants tab: status, money
# left, expiry, HCB purpose and the card's last 4 digits. Cached briefly, since
# the tab shows every grant a printer has had.
class GrantCard
  Info = Struct.new(:id, :status, :amount_cents, :balance_cents, :expires_on, :purpose, :last4, keyword_init: true) do
    def cancelable? = status.in?(%w[active frozen not_activated])

    # Share of the grant still unspent, 0..100.
    def percent_left
      return 0 unless amount_cents.to_i.positive? && balance_cents
      (balance_cents.to_f / amount_cents * 100).clamp(0, 100).round
    end
  end

  THREADS = 4

  class << self
    # url => Info for every grant URL that points at an HCB grant. Grants HCB
    # couldn't answer for are left out. Raises HcbClient::NotConnected.
    def for_urls(urls)
      ids = urls.filter_map { |u| (id = HcbClient.grant_id_from_url(u)) && [u, id] }.to_h
      found = ids.values.each_slice((ids.size / THREADS.to_f).ceil.clamp(1, 1000)).map do |chunk|
        Thread.new { Rails.application.executor.wrap { chunk.to_h { [_1, fetch(_1)] } } }
      end
      infos = ActiveSupport::Dependencies.interlock.permit_concurrent_loads { found.map(&:value) }.reduce({}, :merge)
      ids.filter_map { |url, id| (info = infos[id]) && [url, info] }.to_h
    end

    def fetch(id)
      Rails.cache.fetch(cache_key(id), expires_in: HcbConfig::CACHE_SECONDS) { load(id) }
    rescue HcbClient::NotConnected
      raise
    rescue HcbClient::Error, ArgumentError => e # ArgumentError: an id HCB sent that we don't recognise
      Rails.logger.warn("HCB grant #{id}: #{e.message}")
      nil
    end

    def forget(id) = Rails.cache.delete(cache_key(id))

    def from_api(grant, card = nil)
      Info.new(
        id: grant["id"],
        status: status_for(grant, card),
        amount_cents: grant["amount_cents"]&.to_i,
        balance_cents: grant["balance_cents"]&.to_i,
        expires_on: (Date.iso8601(grant["expires_on"].to_s) rescue nil),
        purpose: grant["purpose"].to_s.strip.presence,
        last4: card&.dig("last4").to_s[/\A\d{4}\z/]
      )
    end

    private

    def cache_key(id) = "hcb:grant:v1:#{id}"

    def load(id)
      client = HcbClient.instance
      grant = client.card_grant(id)
      card = begin
        grant["card_id"].present? ? client.card(grant["card_id"]) : nil
      rescue HcbClient::NotConnected
        raise
      rescue HcbClient::Error, ArgumentError => e # the grant alone is still worth showing
        Rails.logger.warn("HCB card #{grant["card_id"]}: #{e.message}")
        nil
      end
      from_api(grant, card)
    end

    # HCB's grant status is active, canceled or expired. An active grant takes
    # its card's state: frozen, or not activated when there's no card yet (the
    # invite hasn't been accepted) or the card was never turned on.
    def status_for(grant, card)
      case grant["status"]
      when "canceled" then "cancelled"
      when "expired" then "expired"
      else
        if grant["card_id"].blank? then "not_activated"
        elsif card.nil? then "active"
        elsif card["status"] == "frozen" then "frozen"
        elsif card["status"] == "inactive" then "not_activated" # never turned on
        elsif card["status"].to_s.start_with?("cancel") then "cancelled"
        else "active"
        end
      end
    end
  end
end
