require "test_helper"

class LoopsOutboxEnvelopeTest < ActiveSupport::TestCase
  def setup
    @email = "retry-model@example.com"
    LoopsOutboxEnvelope.where(email_normalized: @email).delete_all
  end

  def teardown
    LoopsOutboxEnvelope.where(email_normalized: @email).delete_all
  end

  def create_envelope(**attrs)
    LoopsOutboxEnvelope.create!({
      email_normalized: @email,
      payload: { "firstName" => { "value" => "Jane", "strategy" => "upsert" } },
      provenance: { "sync_source_type" => "self_service", "purpose" => "profile_update" },
      status: :queued
    }.merge(attrs))
  end

  test "backoff_for_attempt grows exponentially and caps at MAX_BACKOFF_SECONDS" do
    assert_equal 30.seconds, LoopsOutboxEnvelope.backoff_for_attempt(1)
    assert_equal 60.seconds, LoopsOutboxEnvelope.backoff_for_attempt(2)
    assert_equal 120.seconds, LoopsOutboxEnvelope.backoff_for_attempt(3)
    assert_equal 240.seconds, LoopsOutboxEnvelope.backoff_for_attempt(4)
    assert_equal 480.seconds, LoopsOutboxEnvelope.backoff_for_attempt(5)
    assert_equal 1800.seconds, LoopsOutboxEnvelope.backoff_for_attempt(10)
  end

  test "ready_to_dispatch and retry_pending respect next_attempt_at" do
    now = Time.current
    immediate = create_envelope(next_attempt_at: nil)
    due = create_envelope(next_attempt_at: now - 1.second)
    future = create_envelope(next_attempt_at: now + 5.minutes)
    failed = create_envelope(status: :failed, next_attempt_at: nil)

    ready_ids = LoopsOutboxEnvelope.for_email(@email).ready_to_dispatch(now).pluck(:id)
    pending_ids = LoopsOutboxEnvelope.for_email(@email).retry_pending(now).pluck(:id)

    assert_equal [ immediate.id, due.id ].sort, ready_ids.sort
    assert_equal [ future.id ], pending_ids
    assert_not_includes ready_ids, failed.id
  end

  test "for_purpose filters by provenance purpose" do
    profile = create_envelope
    subscriptions = create_envelope(provenance: { "sync_source_type" => "self_service", "purpose" => "subscription_management" })

    assert_equal [ profile.id ], LoopsOutboxEnvelope.for_email(@email).for_purpose("profile_update").pluck(:id)
    assert_equal [ subscriptions.id ], LoopsOutboxEnvelope.for_email(@email).for_purpose("subscription_management").pluck(:id)
  end

  test "record_failure! retries transient errors with backoff until MAX_ATTEMPTS then marks failed" do
    envelope = create_envelope
    now = Time.utc(2026, 12, 1, 12, 0, 0)
    transient_error = LoopsService::ApiError.new(503, '{"message":"Service Unavailable"}')

    (1...(LoopsOutboxEnvelope::MAX_ATTEMPTS)).each do |attempt|
      will_retry = envelope.record_failure!(error: transient_error, stage: "update_contact", now: now)
      envelope.reload

      assert_equal true, will_retry
      assert_equal "queued", envelope.status
      assert_equal attempt, envelope.attempt_count
      assert_equal now + LoopsOutboxEnvelope.backoff_for_attempt(attempt), envelope.next_attempt_at
      assert_equal true, envelope.error["transient"]
      assert_equal "server_error", envelope.error["category"]
      assert_nil envelope.error["exhausted"]
    end

    # Final attempt exhausts retries
    will_retry = envelope.record_failure!(error: transient_error, stage: "update_contact", now: now)
    envelope.reload

    assert_equal false, will_retry
    assert_equal "failed", envelope.status
    assert_equal LoopsOutboxEnvelope::MAX_ATTEMPTS, envelope.attempt_count
    assert_nil envelope.next_attempt_at
    assert_equal true, envelope.error["transient"]
    assert_equal true, envelope.error["exhausted"]
  end

  test "record_failure! immediately fails permanent errors without scheduling retry" do
    envelope = create_envelope
    perm_error = LoopsService::ApiError.new(400, '{"message":"Email is blocked"}')

    will_retry = envelope.record_failure!(error: perm_error, stage: "update_contact")
    envelope.reload

    assert_equal false, will_retry
    assert_equal "failed", envelope.status
    assert_equal 1, envelope.attempt_count
    assert_nil envelope.next_attempt_at
    assert_equal false, envelope.error["transient"]
    assert_equal "email_blocked", envelope.error["category"]
    assert_equal 400, envelope.error["status_code"]
  end

  test "record_failure! preserves existing validation_warnings in error hash" do
    envelope = create_envelope(error: { "validation_warnings" => { "invalid_list_ids" => [ "bad_list" ] } })
    envelope.record_failure!(error: LoopsService::ApiError.new(400, '{"message":"Email is blocked"}'), stage: "self_service")
    envelope.reload

    assert_equal [ "bad_list" ], envelope.error.dig("validation_warnings", "invalid_list_ids")
    assert_equal "email_blocked", envelope.error["category"]
  end

  test "stale_sending scope selects only sending envelopes older than cutoff" do
    now = Time.current
    fresh_sending = create_envelope(status: :sending, sending_started_at: now - 1.minute)
    stale_sending = create_envelope(status: :sending, sending_started_at: now - 10.minutes)
    queued_old = create_envelope(status: :queued)
    queued_old.update_column(:updated_at, now - 10.minutes)

    stale_ids = LoopsOutboxEnvelope.for_email(@email).stale_sending(now - 5.minutes).pluck(:id)

    assert_equal [ stale_sending.id ], stale_ids
    assert_not_includes stale_ids, fresh_sending.id
    assert_not_includes stale_ids, queued_old.id
  end

  test "record_failure! clears sending_started_at and sending_context" do
    envelope = create_envelope(
      status: :sending,
      sending_started_at: Time.current,
      sending_context: { "loops_payload" => { "firstName" => "Jane" } }
    )

    envelope.record_failure!(error: LoopsService::ApiError.new(503, '{"message":"Service Unavailable"}'), stage: "update_contact")
    envelope.reload

    assert_equal "queued", envelope.status
    assert_nil envelope.sending_started_at
    assert_nil envelope.sending_context
  end
end
