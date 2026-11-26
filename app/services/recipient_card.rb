# The recipient's card grant on a print, as HCB sees it now: who issued it,
# what's left, and whether approving can take the cost from it.
class RecipientCard
  Info = Struct.new(:id, :status, :amount_cents, :balance_cents, :expires_on, :org_slug, :org_name, :holder, keyword_init: true) do
    def usable? = status == "active"
    def percent_left = amount_cents.to_i.positive? ? (balance_cents.to_f / amount_cents * 100).clamp(0, 100).round : 0
    def covers?(cents) = usable? && balance_cents.to_i >= cents
    def from?(org) = org.present? && [org_slug].compact.any? { _1.casecmp?(org) }
  end

  THREADS = 4
  TTL = 60.seconds

  class << self
    # url => Info for the given card links. Cards HCB can't show are left out.
    # Raises HcbClient::NotConnected.
    def for_urls(urls)
      ids = urls.compact.uniq.filter_map { |u| (id = HcbClient.grant_id_from_url(u)) && [u, id] }.to_h
      return {} if ids.empty?
      threads = ids.values.each_slice((ids.size / THREADS.to_f).ceil).map do |chunk|
        Thread.new { Rails.application.executor.wrap { chunk.to_h { [_1, fetch(_1)] } } }
      end
      found = ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }.reduce({}, :merge)
      ids.filter_map { |url, id| (info = found[id]) && [url, info] }.to_h
    end

    def fetch(id)
      Rails.cache.fetch("hcb:recipient-card:v2:#{id}", expires_in: TTL) do
        g = HcbClient.instance.card_grant_with_org(id)
        org = g["organization"] || {}
        Info.new(id:, status: g["status"].to_s, amount_cents: g["amount_cents"]&.to_i, balance_cents: g["balance_cents"]&.to_i,
                 expires_on: (Date.iso8601(g["expires_on"].to_s) rescue nil), org_slug: org["slug"].presence, org_name: org["name"].presence,
                 holder: g.dig("user", "name").to_s.strip.presence) # who HCB issued the card to
      end
    rescue HcbClient::NotConnected
      raise
    rescue HcbClient::Error, ArgumentError => e
      Rails.logger.warn("Recipient card #{id}: #{e.message}")
      nil
    end

    def forget(id) = Rails.cache.delete("hcb:recipient-card:v2:#{id}")
  end
end
