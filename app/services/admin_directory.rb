# Every printer and every issued grant, for the admin pages. Read in bulk
# (three or four Airtable pages each) and cached briefly; anything that writes
# calls forget! so the next page load is fresh.
class AdminDirectory
  P = AirtableConfig::PRINTERS
  G = AirtableConfig::GRANTS
  TTL = 2.minutes

  Printer = Struct.new(:id, :name, :slack_id, :email, :active, :hackatime, :total_grams, :total_prints,
                       :reimbursement_count, :label_printer_given, :stickers_given, :last_packing_grant, keyword_init: true) do
    # Shaped like PrinterAccount::Account for Eligibility.
    def eligibility_account = PrinterAccount::Account.new(hackatime:, slack_id:)
  end
  Grant = Struct.new(:id, :url, :hcb_id, :printer_id, :purpose, :amount, :issued, keyword_init: true)

  PRINTER_FIELDS = %i[display_name slack_id email active hackatime reimbursement_count
                      label_printer_given stickers_given last_packing_grant].freeze

  class << self
    # { record id => Printer }. Grams and print counts are worked out here from
    # approved, non-duplicate prints: Airtable's total_grams and total_prints
    # count every print linked to the printer, reviewed or not, and prizes
    # (money) are paid from these numbers.
    def printers
      Rails.cache.fetch("admin:printers:v2", expires_in: TTL) do
        rows, = client.list(P[:table], fields: P.values_at(*PRINTER_FIELDS), all_pages: true)
        totals = approved_totals
        rows.to_h { [_1["id"], printer_from(_1, totals)] }
      end
    end

    # One printer straight from Airtable (for anything about to be written).
    def printer!(id)
      raise ArgumentError, "bad record id" unless id.to_s.match?(/\Arec[A-Za-z0-9]{14}\z/)
      printer_from(client.find(P[:table], id), approved_totals(fresh: true))
    end

    # printer record id => [grams, prints], counting approved, non-duplicate prints.
    def approved_totals(fresh: false)
      Rails.cache.delete("admin:approved-totals:v1") if fresh
      Rails.cache.fetch("admin:approved-totals:v1", expires_in: TTL) do
        r = AirtableConfig::PRINTS
        rows, = client.list(r[:table], fields: r.values_at(:printer, :weight_grams, :approved, :duplicate),
                                       formula: "AND({approved?}, NOT({duplicate?}))", all_pages: true)
        rows.each_with_object({}) do |row, totals| # plain Hash: it goes in the cache
          f = row["fields"]
          next unless f[r[:approved]] && !f[r[:duplicate]] # the formula's check, again
          Array(f[r[:printer]]).each do |pid|
            t = (totals[pid] ||= [0.0, 0])
            t[0] += f[r[:weight_grams]].to_f
            t[1] += 1
          end
        end
      end
    end

    # Every Grants Issued row, newest first.
    def grants
      Rails.cache.fetch("admin:grants:v1", expires_in: TTL) do
        rows, = client.list(G[:table], fields: G.values_at(:card_url, :printer, :purpose, :amount, :issued), all_pages: true)
        rows.map do |r|
          f = r["fields"]
          url = f[G[:card_url]].to_s.strip
          Grant.new(id: r["id"], url:, hcb_id: HcbClient.grant_id_from_url(url),
                    printer_id: Array(f[G[:printer]]).first, purpose: f[G[:purpose]].presence,
                    amount: f[G[:amount]]&.to_f, issued: (Date.iso8601(f[G[:issued]].to_s) rescue nil))
        end.sort_by { [_1.issued || Date.new(1970), _1.id] }.reverse
      end
    end

    def grants_for(printer_id) = grants.select { _1.printer_id == printer_id }

    def grant_by_hcb_id(hcb_id) = hcb_id && grants.find { _1.hcb_id == hcb_id }

    # Printers whose name, Slack ID or email contains the query.
    def search(query, limit: 20)
      q = query.to_s.strip.downcase
      return [] if q.empty?
      printers.values.select { |p| [p.name, p.slack_id, p.email].compact.any? { _1.downcase.include?(q) } }
              .sort_by { |p| [p.slack_id.to_s.downcase == q || p.email.to_s.downcase == q ? 0 : 1, -p.total_prints] }
              .first(limit)
    end

    def forget!
      Rails.cache.delete("admin:printers:v2")
      Rails.cache.delete("admin:approved-totals:v1")
      Rails.cache.delete("admin:grants:v1")
    end

    private

    def client = AirtableClient.instance

    def printer_from(rec, totals)
      f = rec["fields"]
      num = ->(k) { (v = f[P[k]]).is_a?(Numeric) || v.to_s.match?(/\A-?\d+(\.\d+)?\z/) ? v.to_f : nil }
      Printer.new(
        id: rec["id"], name: f[P[:display_name]].to_s.strip.presence || "(no name)",
        slack_id: f[P[:slack_id]].to_s.strip.presence, email: f[P[:email]].to_s.strip.presence,
        active: !!f[P[:active]], hackatime: f[P[:hackatime]].to_s.strip.downcase.presence,
        total_grams: totals.dig(rec["id"], 0).to_f, total_prints: totals.dig(rec["id"], 1).to_i,
        reimbursement_count: num.(:reimbursement_count).to_i,
        label_printer_given: !!f[P[:label_printer_given]], stickers_given: !!f[P[:stickers_given]],
        last_packing_grant: num.(:last_packing_grant)&.to_i
      )
    end
  end
end
