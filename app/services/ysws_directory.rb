# YSWS rows ("YSWS" table): which are active on the sent-print form, which
# HCB organization pays for their prints, and who organizes them.
class YswsDirectory
  Y = AirtableConfig::YSWS
  TTL = 2.minutes
  NAME_MAX = 60
  SLACK_ID = /\A[UW][A-Z0-9]{6,20}\z/
  Invalid = Class.new(StandardError) # message is safe to show admins

  Ysws = Struct.new(:id, :name, :active, :hcb_org, :organizers, :notes, keyword_init: true)

  class << self
    # Every YSWS row, by name.
    def all
      Rails.cache.fetch("ysws:all:v1", expires_in: TTL) do
        rows, = client.list(Y[:table], fields: Y.values_at(:name, :active, :hcb_org, :organizers, :notes), all_pages: true)
        rows.map { from(_1) }.reject { _1.name.blank? }.sort_by { _1.name.downcase }
      end
    end

    def find_by_name(name) = all.find { _1.name.casecmp?(name.to_s.strip) }

    def find!(id)
      raise ArgumentError, "bad record id" unless id.to_s.match?(/\Arec[A-Za-z0-9]{14}\z/)
      from(client.find(Y[:table], id))
    end

    def active_names = all.select(&:active).map(&:name)

    # Every YSWS anyone could pick: rows here, plus options already on prints.
    def every_name
      options = begin
        Rails.cache.fetch("ysws:print-options:v1", expires_in: 10.minutes) do
          field = client.table_schema(AirtableConfig::PRINTS[:table])["fields"].find { _1["id"] == AirtableConfig::PRINTS[:program] }
          Array(field&.dig("options", "choices")).filter_map { _1["name"] }
        end
      rescue AirtableClient::Error
        []
      end
      (all.map(&:name) + options).uniq { _1.downcase }.sort_by(&:downcase)
    end

    def create!(name:, active: false, hcb_org: nil, organizers: nil, notes: nil)
      name = clean_name(name)
      raise Invalid, "#{name} already exists." if find_by_name(name)
      fields = { Y[:name] => name, Y[:active] => !!active, Y[:hcb_org] => clean_org(hcb_org),
                 Y[:organizers] => clean_organizers(organizers).join("\n"), Y[:notes] => notes.to_s.strip.first(2000) }
      rec = client.create(Y[:table], fields)
      forget!
      from(rec)
    end

    # Only the given attributes change. Returns the names of what changed.
    def update!(id, **attrs)
      current = find!(id)
      fields = {}
      fields[Y[:active]] = !!attrs[:active] if attrs.key?(:active) && !!attrs[:active] != current.active
      if attrs.key?(:hcb_org) && (org = clean_org(attrs[:hcb_org])) != current.hcb_org.to_s
        fields[Y[:hcb_org]] = org
      end
      if attrs.key?(:organizers) && (ids = clean_organizers(attrs[:organizers])) != current.organizers
        fields[Y[:organizers]] = ids.join("\n")
      end
      if attrs.key?(:notes) && (notes = attrs[:notes].to_s.strip.first(2000)) != current.notes.to_s
        fields[Y[:notes]] = notes
      end
      return [] if fields.empty?
      client.update(Y[:table], id, fields)
      forget!
      { Y[:active] => "active", Y[:hcb_org] => "HCB organization", Y[:organizers] => "organizers", Y[:notes] => "notes" }.values_at(*fields.keys)
    end

    # The row for this name, making an inactive one if there isn't one.
    def ensure!(name) = find_by_name(name) || create!(name:)

    def forget!
      Rails.cache.delete("ysws:all:v1")
      Rails.cache.delete("ysws:print-options:v1")
      Rails.cache.delete("schema:prints:choices:v2") # the sent-print form's list
    end

    def clean_name(name)
      name = name.to_s.unicode_normalize(:nfc).gsub(/[[:cntrl:],]/, "").squish
      raise Invalid, "Give the YSWS a name." if name.empty?
      raise Invalid, "Keep YSWS names to #{NAME_MAX} characters." if name.length > NAME_MAX
      name
    end

    # "hcb.hackclub.com/blueprint" or "blueprint" -> "blueprint"
    def clean_org(raw)
      org = raw.to_s.strip.sub(%r{\Ahttps?://}i, "").sub(%r{\Ahcb\.hackclub\.com/}i, "").delete_suffix("/").downcase
      return "" if org.empty?
      raise Invalid, "\"#{raw.to_s.strip.first(80)}\" isn't an HCB organization slug (the part after hcb.hackclub.com/)." unless org.match?(HcbClient::ORG)
      org
    end

    # Slack IDs from "U123, <@U456>\nU789" (anything else is an error).
    def clean_organizers(raw)
      tokens = raw.to_s.split(/[\s,]+/).map { _1.delete_prefix("<@").delete_suffix(">").delete_prefix("@").upcase }.reject(&:empty?)
      bad = tokens.reject { _1.match?(SLACK_ID) }
      raise Invalid, "#{bad.first(3).join(", ")} #{bad.size == 1 ? "isn't a Slack ID" : "aren't Slack IDs"} (they start with U)." if bad.any?
      tokens.uniq.first(20)
    end

    private

    def client = AirtableClient.instance

    def from(rec)
      f = rec["fields"]
      Ysws.new(id: rec["id"], name: f[Y[:name]].to_s.strip, active: !!f[Y[:active]], hcb_org: f[Y[:hcb_org]].to_s.strip.presence,
               organizers: f[Y[:organizers]].to_s.split(/[\s,]+/).map(&:strip).grep(SLACK_ID).uniq, notes: f[Y[:notes]].to_s.strip.presence)
    end
  end
end
