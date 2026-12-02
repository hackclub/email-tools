class LoopsOutboxEnvelope < ApplicationRecord
  belongs_to :sync_source, optional: true

  # PostgreSQL enum - no integer mapping needed, PostgreSQL handles it
  enum :status, {
    queued: "queued",
    sending: "sending",
    sent: "sent",
    ignored_noop: "ignored_noop",
    failed: "failed",
    partially_sent: "partially_sent"
  }

  MAX_ATTEMPTS = 6
  BASE_BACKOFF_SECONDS = 30
  MAX_BACKOFF_SECONDS = 1800 # 30 minutes
  STALE_SENDING_AFTER = 5.minutes

  validates :email_normalized, :payload, :provenance, presence: true
  validates :status, presence: true
  validates :attempt_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  scope :queued, -> { where(status: :queued) }
  scope :sending, -> { where(status: :sending) }
  # Queued or mid-send: changes Loops has not yet confirmed
  scope :in_flight, -> { where(status: [ :queued, :sending ]) }
  scope :stale_sending, ->(cutoff = STALE_SENDING_AFTER.ago) {
    sending.where("COALESCE(sending_started_at, updated_at) < ?", cutoff)
  }
  scope :sent, -> { where(status: :sent) }
  scope :failed, -> { where(status: :failed) }
  scope :for_email, ->(email) { where(email_normalized: email) }
  scope :ready_to_dispatch, ->(now = Time.current) {
    queued.where("next_attempt_at IS NULL OR next_attempt_at <= ?", now)
  }
  scope :retry_pending, ->(now = Time.current) {
    queued.where("next_attempt_at > ?", now)
  }

  SELF_SERVICE_SOURCE_TYPE = "self_service".freeze

  scope :self_service, -> { where("provenance->>'sync_source_type' = ?", SELF_SERVICE_SOURCE_TYPE) }
  scope :for_purpose, ->(purpose) { where("provenance->>'purpose' = ?", purpose) }

  # Exponential backoff for 1-based attempt_count: 30s, 60s, 120s, 240s, 480s (capped at 30m)
  def self.backoff_for_attempt(attempt_count)
    exponent = [ attempt_count.to_i - 1, 0 ].max
    [ BASE_BACKOFF_SECONDS * (2**exponent), MAX_BACKOFF_SECONDS ].min.seconds
  end

  # Queued by a person on a self-service page (e.g. /subscriptions, /profile/edit)
  # rather than by a sync source. The dispatcher sends these as explicit user intent.
  def self_service?
    provenance.is_a?(Hash) && provenance["sync_source_type"] == SELF_SERVICE_SOURCE_TYPE
  end

  # Records a dispatch failure, classifying it as transient vs permanent.
  # - Transient failures below MAX_ATTEMPTS stay `queued` with exponential backoff (`next_attempt_at`).
  # - Permanent failures or exhausted transient failures are marked `failed` with `next_attempt_at = nil`.
  # Returns true if the envelope was scheduled for retry, false if permanently failed.
  def record_failure!(error:, stage:, loops_payload_sent: nil, response: nil, now: Time.current)
    classification = LoopsFailureClassifier.classify(error)
    new_attempt_count = attempt_count.to_i + 1
    will_retry = classification[:transient] && new_attempt_count < MAX_ATTEMPTS
    new_status = will_retry ? :queued : :failed
    new_next_attempt_at = will_retry ? now + self.class.backoff_for_attempt(new_attempt_count) : nil

    existing_error = self.error.is_a?(Hash) ? self.error.dup : {}
    error_hash = existing_error.merge(
      "message" => error.message,
      "class" => error.class.name,
      "stage" => stage.to_s,
      "category" => classification[:category],
      "transient" => classification[:transient],
      "attempt_count" => new_attempt_count,
      "occurred_at" => now.iso8601
    )
    error_hash["status_code"] = error.status_code if error.respond_to?(:status_code) && error.status_code.present?
    error_hash["loops_payload_sent"] = loops_payload_sent unless loops_payload_sent.nil?
    error_hash["response"] = response unless response.nil?
    error_hash["backtrace"] = error.backtrace.first(10) if error.respond_to?(:backtrace) && error.backtrace.present?

    if will_retry
      error_hash["next_attempt_at"] = new_next_attempt_at.iso8601
      error_hash.delete("exhausted")
    else
      error_hash.delete("next_attempt_at")
      error_hash["exhausted"] = true if classification[:transient]
    end

    update_columns(
      status: new_status,
      attempt_count: new_attempt_count,
      next_attempt_at: new_next_attempt_at,
      sending_started_at: nil,
      sending_context: nil,
      error: error_hash,
      updated_at: now
    )

    will_retry
  end
end
