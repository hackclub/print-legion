# Shipping grant requests ("Shipping Grants" table), made from the grants tab
# with one click. The request is always for the signed-in printer: their
# record link, Slack ID and email come from their own row.
class ShippingGrantRequest
  S = AirtableConfig::SHIPPING_REQUESTS
  AlreadyPending = Class.new(StandardError)

  class << self
    # The printer's open (unsent, not rejected) request, if any: { id:, created: } or nil.
    def pending_for(account) = status_for(account)[:pending]

    # { pending: request or nil, rejected: their latest request if it was
    # turned down (and nothing newer is open), with :reason }.
    def status_for(account)
      return {} if account.shipping_request_ids.empty?
      client = AirtableClient.instance
      ids = account.shipping_request_ids.last(40) # newest links are last
      formula = "OR(#{ids.map { "RECORD_ID()='#{_1}'" }.join(",")})"
      rows, = client.list(S[:table], fields: S.values_at(:printer, :sent, :rejected, :reject_reason, :created), formula:, all_pages: true)
      rows = rows.select { Array(_1.dig("fields", S[:printer])).include?(account.id) }.sort_by { _1.dig("fields", S[:created]).to_s }
      info = ->(row) { { id: row["id"], created: (Time.zone.parse(row.dig("fields", S[:created]).to_s) rescue nil) } }
      open = rows.reverse.find { !_1.dig("fields", S[:sent]) && !_1.dig("fields", S[:rejected]) }
      latest = rows.last
      rejected = latest if !open && latest&.dig("fields", S[:rejected])
      { pending: open && info.(open),
        rejected: rejected && info.(rejected).merge(reason: rejected.dig("fields", S[:reject_reason]).to_s.strip.presence) }
    end

    def create!(account)
      raise AlreadyPending if pending_for(account)
      AirtableClient.instance.create(S[:table], {
        S[:printer] => [account.id],
        S[:slack_id] => account.slack_id,
        S[:hcb_email] => account.email
      }.compact)
    end
  end
end
