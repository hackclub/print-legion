require "net/http"
require "json"

# Posts messages to Slack as the bot (SLACK_BOT_TOKEN, needs chat:write and
# the bot added to the channel).
module SlackNotifier
  module_function

  # [ok, error, ts] — never raises. ts is the message's id, for replying in
  # its thread (pass it as thread_ts).
  def post(channel, text, blocks: nil, thread_ts: nil)
    token = ENV["SLACK_BOT_TOKEN"].presence or return [false, "no SLACK_BOT_TOKEN", nil]
    uri = URI("https://slack.com/api/chat.postMessage")
    req = Net::HTTP::Post.new(uri, "Authorization" => "Bearer #{token}", "Content-Type" => "application/json; charset=utf-8")
    req.body = { channel:, text:, blocks:, thread_ts:, unfurl_links: false, unfurl_media: false }.compact.to_json
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) { _1.request(req) }
    body = JSON.parse(res.body) rescue {}
    body["ok"] ? [true, nil, body["ts"]] : [false, body["error"] || "HTTP #{res.code}", nil]
  rescue StandardError => e
    [false, e.class.name, nil]
  end
end
