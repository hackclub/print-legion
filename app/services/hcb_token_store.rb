require "fileutils"

# Keeps the HCB OAuth token (access + refresh) in one encrypted file.
#
# HCB access tokens last 2 hours and every refresh hands back a new refresh
# token, invalidating the old one. So refreshes are serialised: a mutex inside
# this process and a file lock across processes, and whoever gets the lock
# second re-reads the file instead of refreshing again with a spent token.
class HcbTokenStore
  NotConnected = Class.new(StandardError)
  REFRESH_MARGIN = 5.minutes.to_i
  LOCK = Mutex.new

  class << self
    def connected? = read.present?

    def connected_at
      (t = read&.dig("connected_at")) && Time.at(t)
    end

    # A usable access token. Pass the token that just got a 401 as `stale:` to
    # force a refresh (unless another thread already replaced it).
    def access_token(stale: nil)
      data = read or raise NotConnected, "HCB isn't connected"
      return data["access_token"] if usable?(data, stale)

      LOCK.synchronize do
        FileUtils.mkdir_p(path.dirname)
        File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          data = read or raise NotConnected, "HCB isn't connected"
          return data["access_token"] if usable?(data, stale)

          save(HcbClient.refresh_token(data["refresh_token"]), connected_at: data["connected_at"])["access_token"]
        end
      end
    end

    # Stores a token response from HCB's /oauth/token.
    def save(token, connected_at: nil)
      raise ArgumentError, "token response without tokens" if token["access_token"].blank? || token["refresh_token"].blank?

      data = {
        "access_token" => token["access_token"],
        "refresh_token" => token["refresh_token"],
        "expires_at" => Time.now.to_i + (token["expires_in"] || 7200).to_i,
        "scope" => token["scope"],
        "connected_at" => connected_at || Time.now.to_i
      }
      write(data)
      data
    end

    def clear!
      FileUtils.rm_f(path)
    end

    private

    def path = HcbConfig::TOKEN_PATH

    def usable?(data, stale)
      data["access_token"] != stale && data["expires_at"].to_i > Time.now.to_i + REFRESH_MARGIN
    end

    def read
      return nil unless File.exist?(path)
      JSON.parse(encryptor.decrypt_and_verify(File.binread(path)))
    rescue ActiveSupport::MessageEncryptor::InvalidMessage, ActiveSupport::MessageVerifier::InvalidSignature, JSON::ParserError
      Rails.logger.warn("HCB token file can't be read (was secret_key_base changed?). Reconnect HCB.")
      nil
    end

    # Written to a temp file and renamed, so a crash never leaves half a token.
    def write(data)
      FileUtils.mkdir_p(path.dirname)
      tmp = "#{path}.#{Process.pid}.#{Thread.current.object_id}.tmp"
      File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { _1.write(encryptor.encrypt_and_sign(data.to_json)) }
      File.rename(tmp, path)
    end

    def encryptor
      key = Rails.application.key_generator.generate_key("print legion hcb token", ActiveSupport::MessageEncryptor.key_len)
      ActiveSupport::MessageEncryptor.new(key)
    end
  end
end
