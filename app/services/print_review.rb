# Prints for admins to review: everything shown on the prints tab, and the
# edits allowed before approval (YSWS, weight, shipping cost).
class PrintReview
  R = AirtableConfig::PRINTS
  PER_KG_CENTS = 50_00 # matches the Cost formula on prints: $50/kg + shipping
  # The review queue only holds prints sent after 11 Aug 2026; older ones that
  # were never approved still show under "all prints".
  REVIEW_SINCE = Time.utc(2026, 8, 12)
  Invalid = Class.new(StandardError) # message is safe to show admins

  Print = Struct.new(:id, :created, :printer_id, :recipient, :ysws, :weight, :shipping, :country, :images, :proof,
                     :stls, :recipient_grant, :shipping_grant, :message_url, :github_url, :tracking, :notes,
                     :anything_else, :files_location, :approved, :fulfilled, :duplicate, keyword_init: true) do
    def print_cents = (weight.to_f / 1000 * PER_KG_CENTS).round
    def shipping_cents = (shipping.to_f * 100).round
    def cost_cents = print_cents + shipping_cents
    def status = approved ? (fulfilled ? "paid" : "approved") : "pending"
    def reviewable? = !approved && created.present? && created >= REVIEW_SINCE
  end

  FIELDS = %i[created printer recipient program weight_grams shipping_cost sent_to_country print_image shipping_proof stl_file
              recipient_grant shipping_grant message_url github_url tracking notes anything_else files_location approved
              fulfilled duplicate].freeze

  class << self
    # status: "pending" (not approved), "approved", or "all". ysws: a name or nil.
    def list(status: "pending", ysws: nil)
      parts = []
      parts << "NOT({approved?})" << "IS_AFTER({Created}, '#{(REVIEW_SINCE - 1).iso8601}')" if status == "pending"
      parts << "{approved?}" if status == "approved"
      parts << %({what program is this print for?}='#{ysws.gsub("'", "\\\\'")}') if ysws.present?
      formula = parts.empty? ? nil : (parts.size == 1 ? parts.first : "AND(#{parts.join(",")})")
      rows, = client.list(R[:table], fields: R.values_at(*FIELDS), formula:, all_pages: true)
      prints = rows.map { from(_1) }
      prints = prints.select(&:reviewable?) if status == "pending"
      prints = prints.select(&:approved) if status == "approved"
      prints = prints.select { _1.ysws.to_s.casecmp?(ysws) } if ysws.present?
      status == "pending" ? prints.sort_by { _1.created || Time.at(0) } : prints.sort_by { _1.created || Time.at(0) }.reverse
    end

    def find(id)
      raise ArgumentError, "bad record id" unless id.to_s.match?(/\Arec[A-Za-z0-9]{14}\z/)
      from(client.find(R[:table], id))
    end

    # Changes YSWS, weight or shipping on a print that isn't approved yet. A
    # YSWS that doesn't exist yet is added (inactive) to the YSWS table and as
    # an option on prints. Returns { field => [old, new] }.
    def edit!(id, ysws:, weight:, shipping:)
      print = find(id)
      raise Invalid, "This print is already approved, so it can't be changed here." if print.approved

      name = YswsDirectory.clean_name(ysws)
      known = YswsDirectory.every_name.find { _1.casecmp?(name) }
      name = known || name
      w = number(weight, "Weight", max: 50_000, positive: true)
      s = number(shipping, "Shipping cost", max: 500)

      changes = {}
      changes[:ysws] = [print.ysws, name] unless print.ysws.to_s == name
      changes[:weight] = [print.weight, w] unless print.weight.to_f == w
      changes[:shipping] = [print.shipping, s] unless print.shipping.to_f == s
      return changes if changes.empty?

      YswsDirectory.ensure!(name) unless known && YswsDirectory.find_by_name(name)
      fields = { ysws: R[:program], weight: R[:weight_grams], shipping: R[:shipping_cost] }
      client.update(R[:table], id, changes.to_h { |k, (_, v)| [fields[k], v] }, typecast: true)
      YswsDirectory.forget!
      counts_changed! if changes.key?(:ysws)
      changes
    end

    # Card id => [[print id, recipient Slack ID, printer record], …] across every
    # print, to spot one card used for different recipients.
    # Only a warning on the review page, so a few minutes old is fine.
    def card_usage
      SwrCache.fetch("prints:card-usage:v2", fresh_for: 2.minutes, keep_for: 6.hours) do
        rows, = client.list(R[:table], fields: R.values_at(:recipient_grant, :recipient, :printer), all_pages: true)
        rows.each_with_object({}) do |r, usage| # plain Hash: it goes in the cache
          f = r["fields"]
          (id = HcbClient.grant_id_from_url(f[R[:recipient_grant]].to_s.strip)) or next
          (usage[id] ||= []) << [r["id"], f[R[:recipient]].to_s.strip.upcase.presence, Array(f[R[:printer]]).first]
        end
      end
    end

    # YSWS name (lowercase) => { total:, pending: } for the YSWS tab. Reads
    # three small fields instead of whole prints.
    def ysws_counts
      SwrCache.fetch(COUNTS_KEY, fresh_for: 2.minutes, keep_for: 6.hours) do
        rows, = client.list(R[:table], fields: R.values_at(:program, :approved, :created), all_pages: true)
        rows.each_with_object({}) do |r, counts| # plain Hash: it goes in the cache
          f = r["fields"]
          c = (counts[f[R[:program]].to_s.strip.downcase] ||= { total: 0, pending: 0 })
          c[:total] += 1
          created = (Time.zone.parse(f[R[:created]].to_s) rescue nil) || (Time.zone.parse(r["createdTime"].to_s) rescue nil)
          c[:pending] += 1 if !f[R[:approved]] && created && created >= REVIEW_SINCE
        end
      end
    end

    COUNTS_KEY = "prints:ysws-counts:v1"

    # Bumped whenever a print is approved or edited, so printers' cached
    # print lists (PrinterAccount.prints) show it straight away.
    def version = Rails.cache.fetch("prints:version") { 0 }

    def counts_changed!
      SwrCache.stale!(COUNTS_KEY)
      Rails.cache.write("prints:version", Time.now.to_f)
    end

    def mark!(id, approved:, fulfilled:)
      client.update(R[:table], id, { R[:approved] => approved, R[:fulfilled] => fulfilled })
      counts_changed!
      AdminDirectory.forget! # printers' approved totals (prizes)
    end

    private

    def client = AirtableClient.instance

    def number(raw, label, max:, positive: false)
      s = raw.to_s.strip.delete_prefix("$")
      raise Invalid, "#{label} must be a number like 12.5." unless s.match?(/\A\d{1,6}(\.\d{1,2})?\z/)
      v = s.to_f
      raise Invalid, "#{label} must be more than 0." if positive && !v.positive?
      raise Invalid, "#{label} can't be more than #{max}." if v > max
      v
    end

    def from(rec)
      f = rec["fields"]
      att = ->(k) { Array(f[R[k]]).filter_map { |a| a.is_a?(Hash) && a["url"] && { url: a["url"], thumb: a.dig("thumbnails", "large", "url") || a["url"], name: a["filename"].to_s, type: a["type"].to_s } } }
      url = ->(k) { (v = f[R[k]].to_s.strip).match?(%r{\Ahttps://\S+\z}) ? v : nil }
      Print.new(
        id: rec["id"], created: (Time.zone.parse(f[R[:created]].to_s) rescue nil) || (Time.zone.parse(rec["createdTime"].to_s) rescue nil),
        printer_id: Array(f[R[:printer]]).first, recipient: f[R[:recipient]].to_s.strip.upcase.presence,
        ysws: f[R[:program]].to_s.strip.presence, weight: f[R[:weight_grams]]&.to_f, shipping: f[R[:shipping_cost]]&.to_f,
        country: f[R[:sent_to_country]].to_s.strip.presence, images: att.(:print_image), proof: att.(:shipping_proof), stls: att.(:stl_file),
        recipient_grant: url.(:recipient_grant), shipping_grant: url.(:shipping_grant), message_url: url.(:message_url),
        github_url: url.(:github_url), tracking: f[R[:tracking]].to_s.strip.presence, notes: f[R[:notes]].to_s.strip.presence,
        anything_else: f[R[:anything_else]].to_s.strip.presence, files_location: url.(:files_location),
        approved: !!f[R[:approved]], fulfilled: !!f[R[:fulfilled]], duplicate: !!f[R[:duplicate]]
      )
    end
  end
end
