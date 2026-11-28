# Shipping grant requests ("Shipping Grants" table) that haven't been sent.
class ShippingQueue
  S = AirtableConfig::SHIPPING_REQUESTS
  C = AirtableConfig::WEBSITE_CONFIG
  DEFAULT_CENTS = 10_00

  Request = Struct.new(:id, :created, :printer_id, :slack_id, :hcb_email, :anything_else, :notes, :sent, :rejected,
                       :reject_reason, keyword_init: true) do
    def open? = !sent && !rejected
  end
  REASON_MAX = 500

  class << self
    # Oldest first.
    def pending
      rows, = client.list(S[:table], fields: fields, formula: "AND(NOT({Sent?}), NOT({rejected}))", all_pages: true)
      rows.map { from(_1) }.select(&:open?).sort_by { _1.created || Time.at(0) }
    end

    def find(id)
      raise ArgumentError, "bad record id" unless id.to_s.match?(/\Arec[A-Za-z0-9]{14}\z/)
      from(client.find(S[:table], id))
    end

    def mark_sent_step(request) = { "op" => "update", "table" => S[:table], "id" => request.id, "fields" => { S[:sent] => true } }

    def reject_step(request, reason)
      { "op" => "update", "table" => S[:table], "id" => request.id,
        "fields" => { S[:rejected] => true, S[:reject_reason] => reason.presence } }
    end

    # The reason as typed, tidied; raises ArgumentError if too long.
    def clean_reason(raw)
      reason = raw.to_s.gsub(/\r\n?/, "\n").strip
      raise ArgumentError, "Keep the reason under #{REASON_MAX} characters." if reason.length > REASON_MAX
      reason
    end

    # "shipping_grant_amount" in [Config] Website Data (dollars), else $10.
    def default_cents
      Rails.cache.fetch("admin:shipping-default:v1", expires_in: 10.minutes) do
        rows, = client.list(C[:table], fields: [C[:key], C[:data]], formula: %({#{C[:key_name]}}='shipping_grant_amount'), page_size: 5)
        raw = rows.find { _1.dig("fields", C[:key]).to_s.strip == "shipping_grant_amount" }&.dig("fields", C[:data]).to_s.strip
        raw.match?(/\A\d{1,3}(\.\d{1,2})?\z/) && raw.to_f.positive? ? (raw.to_f * 100).round : DEFAULT_CENTS
      end
    rescue AirtableClient::Error
      DEFAULT_CENTS
    end

    private

    def client = AirtableClient.instance

    def fields = S.values_at(:slack_id, :printer, :hcb_email, :anything_else, :notes, :sent, :rejected, :reject_reason, :created)

    def from(rec)
      f = rec["fields"]
      Request.new(
        id: rec["id"], created: (Time.zone.parse(f[S[:created]].to_s) rescue nil) || (Time.zone.parse(rec["createdTime"].to_s) rescue nil),
        printer_id: Array(f[S[:printer]]).first, slack_id: f[S[:slack_id]].to_s.strip.presence,
        hcb_email: f[S[:hcb_email]].to_s.strip.presence, anything_else: f[S[:anything_else]].to_s.strip.presence,
        notes: f[S[:notes]].to_s.strip.presence, sent: !!f[S[:sent]], rejected: !!f[S[:rejected]],
        reject_reason: f[S[:reject_reason]].to_s.strip.presence
      )
    end
  end
end
