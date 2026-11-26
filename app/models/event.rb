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
    "grant_requested" => "grant request",
    "print_submitted" => "print submitted",
    "grant_cancelled" => "grant cancelled",
    "grant_sent" => "grant sent",
    "prize_sent" => "prize sent",
    "prize_marked" => "prize marked given",
    "grant_topped_up" => "grant topped up",
    "hcb_connected" => "HCB connected",
    "print_approved" => "print approved",
    "print_marked_paid" => "print marked paid",
    "print_edited" => "print edited",
    "ysws_created" => "YSWS added",
    "ysws_updated" => "YSWS changed"
  }.freeze

  validates :category, inclusion: { in: CATEGORIES }
  validates :action, inclusion: { in: ACTIONS.keys }

  scope :newest, -> { order(created_at: :desc, id: :desc) }
  scope :needs_retry, -> { where(result: %w[airtable_failed hcb_failed]) }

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
