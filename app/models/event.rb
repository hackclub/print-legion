# The audit log (what printers did: sign-ins, requests, submissions) and the
# admin log (grants sent, cancelled or topped up, prizes, HCB connections).
# Kept for 3 months.
class Event < ApplicationRecord
  KEEP_FOR = 3.months
  CATEGORIES = %w[audit admin].freeze

  # action => label shown in the logs
  ACTIONS = {
    "sign_in" => "sign-in",
    "sign_out" => "sign-out",
    "signed_up" => "joined",
    "grant_requested" => "grant request",
    "print_submitted" => "print submitted",
    "grant_cancelled" => "grant cancelled",
    "grant_sent" => "grant sent",
    "prize_sent" => "prize sent",
    "prize_marked" => "prize marked given",
    "grant_request_rejected" => "grant request rejected",
    "grant_topped_up" => "grant topped up",
    "hcb_connected" => "HCB connected",
    "print_approved" => "print approved",
    "print_marked_paid" => "print marked paid",
    "print_edited" => "print edited",
    "ysws_created" => "YSWS added",
    "ysws_updated" => "YSWS changed",
    "hcb_checked" => "checked on HCB",
    "email_changed" => "email changed"
  }.freeze

  validates :category, inclusion: { in: CATEGORIES }
  validates :action, inclusion: { in: ACTIONS.keys }

  scope :newest, -> { order(created_at: :desc, id: :desc) }
  scope :needs_retry, -> { where(result: %w[airtable_failed hcb_failed]) }
  STUCK_AFTER = 5.minutes
  # Started moving money and never finished (the process died, or HCB never
  # answered): only an admin looking at HCB can say what happened.
  scope :stuck, -> { where(category: "admin", result: "sending").where("coalesce(updated_at, created_at) < ?", STUCK_AFTER.ago) }

  def stuck? = result == "sending" && (updated_at || created_at) < STUCK_AFTER.ago

  # Needs an admin to check HCB and say whether the last money call went through.
  def needs_check? = result == "needs_check" || stuck?

  # For the admin log tab's count: anything an admin has to act on.
  # printer record id => when their email last changed, for the past week.
  def self.recent_email_changes
    where(action: "email_changed", created_at: 7.days.ago..).group(:printer_id).maximum(:created_at)
  end

  def self.attention_count = needs_retry.count + where(result: "needs_check").count + stuck.count

  # Takes a failed entry for one retry. Only one request can win; the others
  # get false. Two clicks on "retry" can't move money twice.
  def self.claim_retry(id)
    needs_retry.where(id:, category: "admin").update_all(result: "sending", updated_at: Time.current) == 1
  end

  def details_hash = (JSON.parse(details.to_s) rescue {})

  def label = ACTIONS.fetch(action, action)

  class << self
    # Never raises: a log write failing must not break the thing being logged.
    def record(category, action, details: nil, **attrs)
      prune_now_and_then
      create!(category:, action:, details: details&.to_json, created_at: Time.current, **attrs)
    rescue ActiveRecord::RecordNotUnique
      raise # callers use dedupe_key to stop double sends
    rescue StandardError => e
      Rails.logger.error("Event log write failed (#{category}/#{action}): #{e.class}: #{e.message}")
      nil
    end

    def audit(action, **) = record("audit", action, **)
    def admin(action, **) = record("admin", action, **)

    private

    # Deletes anything older than 3 months, at most once an hour.
    def prune_now_and_then
      return unless Rails.cache.write("events:pruned", true, unless_exist: true, expires_in: 1.hour)
      where(created_at: ...KEEP_FOR.ago).delete_all
    end
  end
end
