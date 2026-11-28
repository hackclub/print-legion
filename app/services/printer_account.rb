# The signed-in printer's own record: lookup at sign-in, the dashboard and
# stats views, and the few fields they may change.
#
# Every method here takes the record ID the controller got from the session
# (set at sign-in from Hack Club Auth). Nothing in a request's params can
# choose which record is read or written.
class PrinterAccount
  P = AirtableConfig::PRINTERS
  R = AirtableConfig::PRINTS

  Account = Struct.new(:id, :name, :avatar, :bio, :website, :email, :country, :active, :slack_id, :hackatime,
                       :total_grams, :print_ids, :grant_ids, :shipping_request_ids, keyword_init: true)
  Invalid = Class.new(StandardError) # message is safe to show the printer
  # More than one printer row has this Slack ID: signing in to either would be
  # a guess, so nobody signs in until staff merge them.
  Duplicate = Class.new(StandardError)

  NAME_MAX = 40
  BIO_MAX = 500
  WEBSITE_MAX = 200
  AVATAR_MAX_BYTES = 5 * 1024 * 1024 # Airtable's upload limit
  AVATAR_TYPES = {
    "image/png" => ["png", "\x89PNG\r\n\x1A\n".b],
    "image/jpeg" => ["jpg", "\xFF\xD8\xFF".b],
    "image/gif" => ["gif", "GIF8".b],
    "image/webp" => ["webp", nil] # RIFF....WEBP, checked below
  }.freeze
  SLACK_ID = /\A[UW][A-Z0-9]{6,20}\z/
  EMAIL_MAX = 254

  class << self
    def client = AirtableClient.instance

    # ---- sign-in -------------------------------------------------------------

    # Hack Club Auth identity -> printer record ID (or nil), by Slack ID only.
    # Emails are editable by printers, so they're never used to sign anyone in.
    def record_id_for(identity)
      by_slack(identity.slack_id)
    end

    # ---- reading ---------------------------------------------------------------

    # The printer's own record, cached for 30 seconds (every dashboard page
    # needs it). Their own saves clear it (forget), so changes show at once.
    def load(id)
      Rails.cache.fetch("account:v1:#{id}", expires_in: 30.seconds) { load_fresh(id) }
    end

    def forget(id) = Rails.cache.delete("account:v1:#{id}")

    def load_fresh(id)
      fields = P.values_at(:display_name, :profile_picture, :bio, :website, :email, :country, :active, :slack_id, :hackatime,
                           :total_grams, :prints, :grants, :shipping_requests)
      rec = client.find(P[:table], id, fields:)
      f = rec["fields"]
      avatar = Array(f[P[:profile_picture]]).last
      Account.new(
        id: rec["id"],
        name: f[P[:display_name]].to_s.strip.presence || "printer",
        avatar: avatar&.dig("thumbnails", "large", "url") || avatar&.dig("url"),
        bio: f[P[:bio]].to_s.strip,
        website: f[P[:website]].to_s.strip,
        email: f[P[:email]].presence,
        country: f[P[:country]].presence,
        active: !!f[P[:active]],
        slack_id: f[P[:slack_id]].to_s.strip.presence,
        hackatime: f[P[:hackatime]].to_s.strip.downcase.presence,
        total_grams: f[P[:total_grams]].to_f,
        # Only plain IDs reach the formula below (letters and digits, nothing to escape).
        print_ids: Array(f[P[:prints]]).grep(/\Arec[A-Za-z0-9]{1,30}\z/),
        grant_ids: Array(f[P[:grants]]).grep(/\Arec[A-Za-z0-9]{1,30}\z/),
        shipping_request_ids: Array(f[P[:shipping_requests]]).grep(/\Arec[A-Za-z0-9]{1,30}\z/)
      )
    end

    # The printer's prints, newest first, fetched 40 IDs at a time in parallel.
    # Cached for a minute, keyed on the print links, so a new print shows at once.
    def prints(account)
      key = "account-prints:v1:#{account.id}:#{PrintReview.version}:#{Digest::SHA256.hexdigest(account.print_ids.sort.join(","))[0, 16]}"
      Rails.cache.fetch(key, expires_in: 1.minute) { fetch_prints(account) }
    end

    def fetch_prints(account)
      fields = R.values_at(:created, :program, :print_image, :sent_to_country, :weight_grams, :tracking,
                           :shipping_cost, :approved, :duplicate, :shipping_grant, :message_url, :printer, :recipient)
      jobs = account.print_ids.each_slice(40).map do |ids|
        formula = "OR(#{ids.map { "RECORD_ID()='#{_1}'" }.join(",")})"
        -> { client.list(R[:table], fields:, formula:, all_pages: true).first }
      end
      records = jobs.any? ? client.parallel(*jobs).flatten : []
      # Belt and braces: only rows that really link back to this printer.
      records.select { Array(_1.dig("fields", R[:printer])).include?(account.id) }.map do |rec|
        f = rec["fields"]
        image = Array(f[R[:print_image]]).find { |a| a["thumbnails"].present? || a["type"].to_s.start_with?("image/") }
        {
          id: rec["id"],
          created: (Time.zone.parse(f[R[:created]].to_s) rescue nil),
          event: f[R[:program]].presence,
          country: PrinterDirectory.normalize_country(f[R[:sent_to_country]]),
          grams: f[R[:weight_grams]].to_f,
          tracking: f[R[:tracking]].to_s.strip.presence,
          shipping: f[R[:shipping_cost]].to_f,
          approved: !!f[R[:approved]],
          duplicate: !!f[R[:duplicate]],
          grant_url: safe_url(f[R[:shipping_grant]]),
          message_url: safe_url(f[R[:message_url]]),
          recipient: f[R[:recipient]].to_s[/\b[UW][A-Z0-9]{6,20}\b/],
          image: image && (image.dig("thumbnails", "large", "url") || image["url"])
        }
      end.sort_by { -(_1[:created]&.to_i || 0) }
    end

    # ---- writing (all scoped to the session's record) ----------------------------

    # Name, bio and active flag in one write. nil means "not sent, leave it".
    # Returns the labels of what actually changed (nothing changed: no write).
    def update_details(id, name: nil, bio: nil, website: nil, country: nil, active: nil)
      wanted = {}
      wanted[:bio] = clean_bio(bio) unless bio.nil?
      wanted[:active] = active unless active.nil?
      return [] if wanted.empty? && [name, website, country].all?(&:nil?)

      current = client.find(P[:table], id)["fields"]
      now = { display_name: current[P[:display_name]].to_s.strip, bio: current[P[:bio]].to_s.strip,
              website: current[P[:website]].to_s.strip, country: current[P[:country]].to_s.strip, active: !!current[P[:active]] }
      # Name and country are checked only when they change, so an old value
      # that wouldn't pass today doesn't block saving the rest.
      wanted[:display_name] = clean_name(name) unless name.nil? || name.to_s.squish == now[:display_name]
      wanted[:country] = clean_country(country) unless country.nil? || country.to_s.strip == now[:country]
      # Checked only when it changed, so an old value that isn't a link (some
      # rows hold "Upcoming" or a city) doesn't block saving the rest.
      wanted[:website] = clean_website(website) unless website.nil? || website.to_s.strip == now[:website]
      changes = wanted.reject { |k, v| now[k] == v }
      return [] if changes.empty?

      client.update(P[:table], id, changes.to_h { |k, v| [P[k], v] })
      forget(id)
      expire_public_profiles(id)
      PrinterDirectory.stats_changed! if changes.key?(:active) # rank list follows active printers
      changes.keys.map { { display_name: "name", bio: "bio", website: "website", country: "country", active: "active status" }[_1] }
    end

    # Joins someone to Print Legion: a new printer row with their Slack ID and
    # email from Hack Club Auth, plus what they told us. Returns the record id.
    # Raises Invalid (safe to show) or Duplicate.
    def sign_up!(slack_id:, email:, name:, country:, bio:, website:, active:, avatar_url: nil)
      raise Invalid, "Your Hack Club account has no Slack ID." unless slack_id.to_s.match?(SLACK_ID)
      raise Invalid, "You're already a printer. Sign in again." if by_slack(slack_id)
      email = email.to_s.strip.downcase
      raise Invalid, "Your Hack Club account has no email address." unless email.match?(URI::MailTo::EMAIL_REGEXP)
      raise Invalid, "That email is already on another printer's record. Ask in #printing-legion." if by_email(email)

      fields = {
        P[:slack_id] => slack_id, P[:email] => email, P[:display_name] => clean_name(name),
        P[:country] => clean_country(country), P[:bio] => clean_bio(bio), P[:active] => !!active
      }
      fields[P[:website]] = clean_website(website) if website.to_s.strip.present?
      fields[P[:profile_picture]] = [{ url: avatar_url }] if avatar_url.to_s.start_with?("https://")
      rec = client.create(P[:table], fields)
      expire_public_profiles(rec["id"])
      PrinterDirectory.stats_changed!
      rec["id"]
    end

    # Countries on the printers table's Country field (10 min cache).
    def countries
      Rails.cache.fetch("schema:printers:countries:v1", expires_in: 10.minutes) do
        field = client.table_schema(P[:table])["fields"].find { _1["id"] == P[:country] }
        Array(field&.dig("options", "choices")).filter_map { _1["name"] }
      end
    end

    def clean_name(raw)
      name = raw.to_s.unicode_normalize(:nfc).gsub(/[[:cntrl:]]/, "").squish
      raise Invalid, "Your name can't be empty." if name.empty?
      raise Invalid, "Keep your name to #{NAME_MAX} characters." if name.length > NAME_MAX
      raise Invalid, "Names can't contain < or >." if name.match?(/[<>]/)
      name
    end

    def clean_bio(raw)
      bio = raw.to_s.unicode_normalize(:nfc).gsub("\r\n", "\n")
               .gsub(/[[:cntrl:]&&[^\n]]/, "")   # keep line breaks, drop other control characters
               .gsub(/[ \t]+$/, "").gsub(/\n{3,}/, "\n\n").strip
      raise Invalid, "Keep your bio to #{BIO_MAX} characters." if bio.length > BIO_MAX
      bio
    end

    def clean_country(raw)
      country = raw.to_s.strip
      choice = countries.find { _1.casecmp?(country) }
      raise Invalid, "Pick your country from the list." unless choice
      choice
    end

    # "example.com" -> "https://example.com". Blank clears it. Only plain
    # http(s) links to a real-looking host; no logins in the link.
    def clean_website(raw)
      url = raw.to_s.unicode_normalize(:nfc).gsub(/[[:cntrl:]]/, "").strip
      return "" if url.empty?
      raise Invalid, "Keep your website to #{WEBSITE_MAX} characters." if url.length > WEBSITE_MAX

      url = "https://#{url}" unless url.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
      uri = begin
        URI.parse(url)
      rescue URI::InvalidURIError
        nil
      end
      unless uri.is_a?(URI::HTTP) && uri.host.to_s.match?(/\A[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}\z/i) && uri.userinfo.nil?
        raise Invalid, "That website doesn't look like a link. Try something like example.com."
      end
      url
    end

    # Replaces the profile picture with an uploaded file (ActionDispatch upload).
    def update_avatar(id, upload)
      raise Invalid, "Pick a picture to upload." unless upload.respond_to?(:read)
      raise Invalid, "That picture is over 5 MB." if upload.size > AVATAR_MAX_BYTES
      data = upload.read
      type, ext = sniff_image(data)
      raise Invalid, "Use a PNG, JPG, GIF or WebP picture." unless type

      before = Array(client.find(P[:table], id).dig("fields", P[:profile_picture])).map { _1["id"] }
      client.upload_attachment(id, P[:profile_picture], content_type: type, filename: "avatar-#{Time.now.to_i}.#{ext}", data:)
      # Read it back by field ID rather than trusting the upload response's keys.
      after = Array(client.find(P[:table], id).dig("fields", P[:profile_picture]))
      fresh = after.reject { before.include?(_1["id"]) }.last
      raise Invalid, "Airtable didn't take the picture. Try again?" unless fresh
      # Keep only the new picture.
      client.update(P[:table], id, { P[:profile_picture] => [{ "id" => fresh["id"] }] })
      forget(id)
      expire_public_profiles(id)
    end

    # The printer's email, which is also their HCB email (grants go there).
    # Two printers can't share one, so grants can't be pointed at someone else's
    # address by mistake.
    def update_email(id, raw)
      email = raw.to_s.strip.downcase
      unless email.length <= EMAIL_MAX && email.match?(URI::MailTo::EMAIL_REGEXP)
        raise Invalid, "That doesn't look like an email address."
      end
      owner = by_email(email)
      return [email, email] if owner == id # already theirs
      raise Invalid, "Another printer already uses that email." if owner

      old = client.find(P[:table], id).dig("fields", P[:email]).to_s.strip.presence
      client.update(P[:table], id, { P[:email] => email })
      forget(id)
      [old, email]
    end

    private

    def by_slack(slack_id)
      return unless slack_id.to_s.match?(SLACK_ID)
      match(%({#{P[:slack_id_name]}}='#{slack_id}'), P[:slack_id], unique: true) { _1 == slack_id }
    end

    def by_email(email)
      email = email.to_s.strip.downcase
      return unless email.length <= EMAIL_MAX && email.match?(URI::MailTo::EMAIL_REGEXP)
      match(%(LOWER({#{P[:email_name]}})='#{formula_string(email)}'), P[:email]) { _1.to_s.strip.downcase == email }
    end

    # The formula narrows it down; the block re-checks each row in Ruby. Active
    # rows win if a person somehow has more than one.
    def match(formula, field, unique: false)
      records, = client.list(P[:table], fields: [field, P[:active]], formula:, page_size: 10)
      hits = records.select { yield _1.dig("fields", field) }
      raise Duplicate, "#{hits.size} printer rows match #{field}" if unique && hits.size > 1
      (hits.find { _1.dig("fields", P[:active]) } || hits.first)&.dig("id")
    end

    def formula_string(s) = s.gsub("\\", "\\\\\\\\").gsub("'", "\\\\'")

    def sniff_image(data)
      AVATAR_TYPES.each do |type, (ext, magic)|
        ok = magic ? data.start_with?(magic) : (data.byteslice(0, 4) == "RIFF".b && data.byteslice(8, 4) == "WEBP".b)
        return [type, ext] if ok
      end
      nil
    end

    def safe_url(raw)
      url = raw.to_s.strip
      url.match?(%r{\Ahttps://[^\s]+\z}) ? url : nil
    end

    # The public printers list caches profiles for hours; show this printer's
    # changes now.
    def expire_public_profiles(id) = PrinterDirectory.refresh_profile(id)
  end
end
