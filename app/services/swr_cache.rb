# Stale-while-revalidate cache. Visitors get the cached value straight away;
# once it's older than fresh_for, the first visitor to see that also starts a
# background refresh, so nobody waits on Airtable unless there's nothing
# cached at all (or keep_for has run out).
#
#   SwrCache.fetch("live:stats:v2", fresh_for: 15.seconds, keep_for: 1.day) { fetch_stats }
#
# fresh_for and keep_for can be lambdas of the value (e.g. profiles, whose
# picture links expire). Runs one refresh per key at a time, per process.
module SwrCache
  Entry = Struct.new(:value, :fresh_until, :expires_at)
  LOCK = Mutex.new
  REFRESHING = {}

  module_function

  def fetch(key, fresh_for:, keep_for:, &load)
    entry = read(key)
    return store(key, load.call, fresh_for, keep_for) unless entry
    refresh_later(key, fresh_for, keep_for, load) if entry.fresh_until <= now
    entry.value
  end

  # Keep serving the value, but refresh it on the next read.
  def stale!(key)
    entry = read(key) or return
    entry.fresh_until = 0
    write(key, entry)
  end

  # Change the cached value in place (e.g. one printer's profile), keeping
  # its freshness. Does nothing if nothing is cached.
  def update(key)
    entry = read(key) or return
    entry.value = yield(entry.value)
    write(key, entry)
  end

  # Reload now, in the background (after a write), keeping the old value
  # until the new one is in. Loads even if nothing is cached yet.
  def refresh(key, fresh_for:, keep_for:, &load)
    refresh_later(key, fresh_for, keep_for, load)
  end

  def store(key, value, fresh_for, keep_for)
    fresh = fresh_for.respond_to?(:call) ? fresh_for.call(value) : fresh_for
    keep = keep_for.respond_to?(:call) ? keep_for.call(value) : keep_for
    write(key, Entry.new(value, now + fresh.to_f, now + [keep.to_f, fresh.to_f].max))
    value
  end

  # One refresh per key at a time. Asking while one runs (say, right after a
  # write) queues one more run, so the write is never missed.
  def refresh_later(key, fresh_for, keep_for, load)
    LOCK.synchronize do
      if REFRESHING[key]
        REFRESHING[key] = :again
        return
      end
      REFRESHING[key] = true
    end
    Thread.new do
      loop do
        begin
          Rails.application.executor.wrap { store(key, load.call, fresh_for, keep_for) }
        rescue StandardError => e
          Rails.logger.warn("Background refresh of #{key} failed: #{e.class}: #{e.message}")
        end
        again = LOCK.synchronize { REFRESHING[key] == :again ? (REFRESHING[key] = true) : REFRESHING.delete(key) && false }
        break unless again
      end
    end
  end

  def read(key)
    entry = Rails.cache.read(key)
    entry.is_a?(Entry) && entry.expires_at > now ? entry : nil
  end

  def write(key, entry) = Rails.cache.write(key, entry, expires_in: [entry.expires_at - now, 1].max)

  def now = Time.now.to_f
end
