# Every printer and every issued grant, for the admin pages. Read in bulk
# (three or four Airtable pages each) and cached stale-while-revalidate: pages
# show the last copy at once while a fresh one loads in the background.
# Anything that writes calls forget!, which starts that refresh straight away.
# Anything about to pay money reads one printer fresh instead (printer!).
class AdminDirectory
  P = AirtableConfig::PRINTERS
  G = AirtableConfig::GRANTS
  FRESH = 2.minutes
  KEEP = 6.hours
  PRINTERS_KEY = "admin:printers:v3"
  TOTALS_KEY = "admin:approved-totals:v2"
  GRANTS_KEY = "admin:grants:v2"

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
      SwrCache.fetch(PRINTERS_KEY, fresh_for: FRESH, keep_for: KEEP) { fetch_printers }
    end

    # One printer straight from Airtable, with totals from their own prints
    # (for anything about to pay or be written: never a cached copy).
    def printer!(id)
      raise ArgumentError, "bad record id" unless id.to_s.match?(/\Arec[A-Za-z0-9]{14}\z/)
      rec = client.find(P[:table], id)
      printer_from(rec, { rec["id"] => totals_for(rec["id"], Array(rec.dig("fields", P[:prints]))) })
    end

    # printer record id => [grams, prints], counting approved, non-duplicate prints.
    def approved_totals
      SwrCache.fetch(TOTALS_KEY, fresh_for: FRESH, keep_for: KEEP) { fetch_totals }
    end

    # Every Grants Issued row, newest first.
    def grants
      SwrCache.fetch(GRANTS_KEY, fresh_for: FRESH, keep_for: KEEP) { fetch_grants }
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

    # Something was written: reload everything in the background now (pages
    # keep showing the old copy for the second or two that takes).
    def forget!
      SwrCache.refresh(GRANTS_KEY, fresh_for: FRESH, keep_for: KEEP) { fetch_grants }
      SwrCache.refresh(PRINTERS_KEY, fresh_for: FRESH, keep_for: KEEP) do
        SwrCache.store(TOTALS_KEY, fetch_totals, FRESH, KEEP)
        fetch_printers
      end
    end

    # Waits for that reload (tests, and the boot warm-up).
    def warm!
      SwrCache.store(TOTALS_KEY, fetch_totals, FRESH, KEEP)
      SwrCache.store(PRINTERS_KEY, fetch_printers, FRESH, KEEP)
      SwrCache.store(GRANTS_KEY, fetch_grants, FRESH, KEEP)
    end

    private

    def client = AirtableClient.instance

    def fetch_printers
      rows, = client.list(P[:table], fields: P.values_at(*PRINTER_FIELDS), all_pages: true)
      totals = approved_totals
      rows.to_h { [_1["id"], printer_from(_1, totals)] }
    end

    APPROVED = "AND({approved?}, NOT({duplicate?}))"

    def fetch_totals
      r = AirtableConfig::PRINTS
      rows, = client.list(r[:table], fields: r.values_at(:printer, :weight_grams, :approved, :duplicate),
                                     formula: APPROVED, all_pages: true)
      sum_prints(rows)
    end

    # The same sums for one printer, reading only the prints linked to them.
    def totals_for(id, print_ids)
      r = AirtableConfig::PRINTS
      jobs = print_ids.grep(/\Arec[A-Za-z0-9]{1,30}\z/).each_slice(40).map do |ids|
        formula = "AND(#{APPROVED}, OR(#{ids.map { "RECORD_ID()='#{_1}'" }.join(",")}))"
        -> { client.list(r[:table], fields: r.values_at(:printer, :weight_grams, :approved, :duplicate), formula:, all_pages: true).first }
      end
      rows = jobs.any? ? client.parallel(*jobs).flatten : []
      sum_prints(rows)[id] || [0.0, 0]
    end

    def sum_prints(rows)
      r = AirtableConfig::PRINTS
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

    def fetch_grants
      rows, = client.list(G[:table], fields: G.values_at(:card_url, :printer, :purpose, :amount, :issued), all_pages: true)
      rows.map do |r|
        f = r["fields"]
        url = f[G[:card_url]].to_s.strip
        Grant.new(id: r["id"], url:, hcb_id: HcbClient.grant_id_from_url(url),
                  printer_id: Array(f[G[:printer]]).first, purpose: f[G[:purpose]].presence,
                  amount: f[G[:amount]]&.to_f, issued: (Date.iso8601(f[G[:issued]].to_s) rescue nil))
      end.sort_by { [_1.issued || Date.new(1970), _1.id] }.reverse
    end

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
