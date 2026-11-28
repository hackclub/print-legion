require "net/http"

# Logs every outbound HTTP call (Airtable, HCB, Slack, Hack Club Auth) with
# how long it took, and a one-line total per request, so a slow page shows
# where its time went:
#
#   Airtable GET /v0/appX/tblY 200 (412ms)
#   External: 3 calls, 1180ms (Airtable 2: 820ms, HCB 1: 360ms)
#
# Only the method, host and path are logged: no query strings, bodies or headers.
module ExternalTiming
  SERVICES = {
    "api.airtable.com" => "Airtable", "content.airtable.com" => "Airtable",
    "slack.com" => "Slack", "auth.hackclub.com" => "Hack Club Auth"
  }.freeze

  def self.service(host)
    SERVICES[host] || (host == URI(HcbConfig::HOST).host ? "HCB" : host)
  rescue StandardError
    host
  end

  # Per-request totals, on the thread serving the request.
  def self.calls = (Thread.current[:external_calls] ||= [])
  def self.reset! = Thread.current[:external_calls] = []

  module Instrument
    def request(req, body = nil, &)
      return super unless started? # Net::HTTP re-enters request when it starts the connection
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      response = super
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
      name = ExternalTiming.service(address)
      ExternalTiming.calls << [name, ms]
      Rails.logger.info("  #{name} #{req.method} #{req.path.to_s.split("?").first.first(80)} #{response&.code} (#{ms}ms)")
      response
    end
  end
end

Net::HTTP.prepend(ExternalTiming::Instrument)

ActiveSupport.on_load(:action_controller_base) do
  around_action do |_, action|
    ExternalTiming.reset!
    action.call
  ensure
    calls = ExternalTiming.calls
    if calls.any?
      by = calls.group_by(&:first).map { |n, cs| "#{n} #{cs.size}: #{cs.sum(&:last)}ms" }.join(", ")
      Rails.logger.info("External: #{calls.size} #{"call".pluralize(calls.size)}, #{calls.sum(&:last)}ms (#{by})")
    end
  end
end
