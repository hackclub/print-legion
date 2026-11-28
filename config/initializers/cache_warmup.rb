# Fill the caches the busiest pages need as soon as the server starts, in the
# background, so the first visitors after a deploy don't wait on Airtable.
# Only for the web server (not console, migrations or tests).
Rails.application.config.after_initialize do
  next unless Rails.env.production? && defined?(Rails::Server) || ENV["WARM_CACHES"] == "1"
  next if Rails.env.test?

  Thread.new do
    sleep 2 # let the server finish booting
    Rails.application.executor.wrap do
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      PrinterDirectory.profiles
      PrinterDirectory.stats
      AdminDirectory.warm!
      YswsDirectory.all
      Rails.logger.info("Caches warmed in #{((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round}ms")
    end
  rescue StandardError => e
    Rails.logger.warn("Cache warm-up failed: #{e.class}: #{e.message}")
  end
end
