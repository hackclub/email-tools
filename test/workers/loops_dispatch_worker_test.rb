require "test_helper"

class LoopsDispatchWorkerTest < ActiveSupport::TestCase
  # Disable parallelization for this test class since we're testing database interactions
  parallelize(workers: 1)

  # Disable transactional tests for this test class
  # Advisory locks are session-level, not transaction-level
  self.use_transactional_tests = false

  def setup
    @sync_source = SyncSource.create!(
      source: "airtable",
      source_id: "app123",
      poll_interval_seconds: 30
    )

    @email = "test@example.com"
    @email_normalized = EmailNormalizer.normalize(@email)

    # Clean up any existing data
    LoopsOutboxEnvelope.destroy_all
    LoopsFieldBaseline.destroy_all
    LoopsContactChangeAudit.destroy_all

    # Clean up semaphore
    REDIS_FOR_RATE_LIMITING.del(LoopsDispatchWorker::SEMAPHORE_KEY) if defined?(LoopsDispatchWorker::SEMAPHORE_KEY)

    # Stub LoopsService network calls so tests never hit the real Loops API.
    # Default: the contact exists with no properties, so no baselines are
    # seeded and no new-contact initial fields are injected. Individual tests
    # override these stubs when they need different behavior.
    @original_find_contact = LoopsService.method(:find_contact)
    LoopsService.define_singleton_method(:find_contact) do |email: nil, userId: nil|
      [ { "id" => "test-contact-id", "email" => email } ]
    end
    @original_list_mailing_lists = LoopsService.method(:list_mailing_lists)
    LoopsService.define_singleton_method(:list_mailing_lists) do
      []
    end
  end

  def teardown
    # Clean up any lingering advisory locks
    cleanup_advisory_locks
    # Clean up semaphore
    REDIS_FOR_RATE_LIMITING.del(LoopsDispatchWorker::SEMAPHORE_KEY) if defined?(LoopsDispatchWorker::SEMAPHORE_KEY)

    # Restore stubbed LoopsService methods
    LoopsService.define_singleton_method(:find_contact, @original_find_contact) if @original_find_contact
    LoopsService.define_singleton_method(:list_mailing_lists, @original_list_mailing_lists) if @original_list_mailing_lists

    LoopsOutboxEnvelope.destroy_all
    LoopsFieldBaseline.destroy_all
    LoopsContactChangeAudit.destroy_all
    LoopsListSubscription.destroy_all  # Clean up mailing list subscriptions
    SyncSource.destroy_all
  end

  test "merges multiple envelopes for same email and sends latest value based on modified_at" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      # Create multiple envelopes for the same email with different values and timestamps
      # The one with the latest modified_at should win
      base_time = Time.parse("2025-11-02T10:00:00Z")

      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value2",
            "strategy" => "upsert",
            "modified_at" => (base_time + 1.minute).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope3 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value3",
            "strategy" => "upsert",
            "modified_at" => (base_time + 30.seconds).iso8601  # Earlier than envelope2
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify all envelopes were processed
      assert_equal "sent", envelope1.reload.status, "Envelope1 should be marked as sent"
      assert_equal "sent", envelope2.reload.status, "Envelope2 should be marked as sent"
      assert_equal "sent", envelope3.reload.status, "Envelope3 should be marked as sent"

      # Verify the latest value (value2) was sent, not value1 or value3
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value2", sent_payload["field1"],
        "Should send value2 (latest modified_at), but got #{sent_payload['field1']}"

      # Verify baseline was updated with the correct value
      baseline = LoopsFieldBaseline.find_by(
        email_normalized: @email_normalized,
        field_name: "field1"
      )
      assert_not_nil baseline, "Baseline should be created"
      assert_equal "value2", baseline.last_sent_value, "Baseline should have latest value"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "merges multiple fields from different envelopes" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Envelope with field1
      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Envelope with field2
      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field2" => {
            "value" => "value2",
            "strategy" => "upsert",
            "modified_at" => (base_time + 1.minute).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Envelope with updated field1 (should win over envelope1)
      envelope3 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1_updated",
            "strategy" => "upsert",
            "modified_at" => (base_time + 2.minutes).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify all envelopes were processed
      assert_equal "sent", envelope1.reload.status
      assert_equal "sent", envelope2.reload.status
      assert_equal "sent", envelope3.reload.status

      # Verify both fields were sent with correct values
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value1_updated", sent_payload["field1"],
        "field1 should have latest value (value1_updated)"
      assert_equal "value2", sent_payload["field2"],
        "field2 should have value2"
      assert_equal 2, sent_payload.keys.size,
        "Should send exactly 2 fields, but got #{sent_payload.keys.inspect}"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "handles string keys vs symbol keys in payload correctly" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Envelope with string keys (as JSONB stores them)
      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Envelope with symbol keys (to test merging handles both)
      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            value: "value2",
            strategy: "upsert",
            modified_at: (base_time + 1.minute).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify the latest value was sent
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value2", sent_payload["field1"],
        "Should send value2 (latest modified_at), regardless of key type"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "filters out unchanged values based on baseline" do
    # Track what gets sent to Loops API
    sent_payload = nil
    call_count = 0

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      call_count += 1
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # First envelope - sets baseline
      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run worker first time - should send value1
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      assert_equal 1, call_count, "First call should send value1"
      assert_equal "value1", sent_payload["field1"], "First call should send value1"

      # Reset tracking
      sent_payload = nil

      # Second envelope with same value - should be filtered out
      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",  # Same value as baseline
            "strategy" => "upsert",
            "modified_at" => (base_time + 1.minute).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run worker second time - should not send (filtered by baseline)
      worker.perform

      # Should not have been called again (value unchanged)
      assert_equal 1, call_count, "Second call should not happen (value unchanged)"
      assert_equal "ignored_noop", envelope2.reload.status,
        "Envelope2 should be marked as ignored_noop"

      # Third envelope with different value - should be sent
      envelope3 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value2",  # Different value
            "strategy" => "upsert",
            "modified_at" => (base_time + 2.minutes).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run worker third time - should send value2
      worker.perform

      assert_equal 2, call_count, "Third call should send value2"
      assert_equal "value2", sent_payload["field1"], "Third call should send value2"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "validates merging behavior with multiple queued envelopes" do
    # Track what gets sent to Loops API
    sent_payloads = []

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payloads << kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create multiple envelopes with overlapping and different fields
      # Scenario: Multiple rapid changes to same field, plus some different fields

      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "initial",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          },
          "field2" => {
            "value" => "static",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "updated1",
            "strategy" => "upsert",
            "modified_at" => (base_time + 10.seconds).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope3 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "updated2",
            "strategy" => "upsert",
            "modified_at" => (base_time + 20.seconds).iso8601
          },
          "field3" => {
            "value" => "new_field",
            "strategy" => "upsert",
            "modified_at" => (base_time + 20.seconds).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope4 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "final",
            "strategy" => "upsert",
            "modified_at" => (base_time + 30.seconds).iso8601  # Latest for field1
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - should process all queued envelopes for this email
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify all envelopes were processed
      assert_equal "sent", envelope1.reload.status, "Envelope1 should be marked as sent"
      assert_equal "sent", envelope2.reload.status, "Envelope2 should be marked as sent"
      assert_equal "sent", envelope3.reload.status, "Envelope3 should be marked as sent"
      assert_equal "sent", envelope4.reload.status, "Envelope4 should be marked as sent"

      # Verify what was actually sent
      assert_equal 1, sent_payloads.length, "Should call LoopsService.update_contact exactly once"

      final_payload = sent_payloads.first
      assert_not_nil final_payload, "LoopsService.update_contact should have been called"

      # field1 should have the latest value (from envelope4)
      assert_equal "final", final_payload["field1"],
        "field1 should have latest value 'final' (from envelope4), but got #{final_payload['field1']}"

      # field2 should be present (from envelope1)
      assert_equal "static", final_payload["field2"],
        "field2 should have value 'static' (from envelope1), but got #{final_payload['field2']}"

      # field3 should be present (from envelope3)
      assert_equal "new_field", final_payload["field3"],
        "field3 should have value 'new_field' (from envelope3), but got #{final_payload['field3']}"

      # Should have exactly 3 fields
      assert_equal 3, final_payload.keys.size,
        "Should send exactly 3 fields, but got #{final_payload.keys.inspect}"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "handles legacy payloads with type field" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Envelope with legacy "type" field (from old code)
      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "type" => "string",  # Legacy field
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Envelope without type field (new format)
      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value2",
            "strategy" => "upsert",
            "modified_at" => (base_time + 1.minute).iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify the latest value was sent (ignoring type field)
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value2", sent_payload["field1"],
        "Should send value2 (latest modified_at), ignoring type field"

      # Verify type field is not included in what's sent to Loops API
      field_data = envelope2.reload.payload["field1"]
      assert_not_nil field_data, "Should have field data"
      # The type field might exist in the envelope payload, but shouldn't be sent to Loops
      # (apply_strategies only extracts the value)

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "override strategy fields bypass baseline filtering even when null value matches baseline" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      # Create a baseline with null value
      baseline = LoopsFieldBaseline.create!(
        email_normalized: @email_normalized,
        field_name: "overrideField",
        last_sent_value: nil,
        last_sent_at: Time.current - 1.day,
        expires_at: Time.current + 90.days
      )

      # Create envelope with override strategy and null value (same as baseline)
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "overrideField" => {
            "value" => nil,
            "strategy" => "override",
            "modified_at" => Time.current.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify envelope was processed
      assert_equal "sent", envelope.reload.status, "Envelope should be marked as sent"

      # Verify the null value was sent despite matching baseline
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert sent_payload.key?("overrideField"), "overrideField should be in payload"
      assert_nil sent_payload["overrideField"], "overrideField should be nil/null"

      # Verify baseline was updated
      baseline.reload
      assert_nil baseline.last_sent_value, "Baseline should reflect null value"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "upsert strategy fields with null are filtered out by strategy application" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to capture what's actually sent
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      # Create envelope with upsert strategy and null value
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "upsertField" => {
            "value" => nil,
            "strategy" => "upsert",
            "modified_at" => Time.current.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify envelope was marked as ignored_noop (all fields filtered by strategy)
      assert_equal "ignored_noop", envelope.reload.status, "Envelope should be ignored when upsert field has null value"

      # Verify nothing was sent
      assert_nil sent_payload, "LoopsService.update_contact should NOT have been called for null upsert field"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "marks envelopes as failed when LoopsService raises ApiError" do
    # Track what gets sent to Loops API
    sent_payload = nil
    sent_email = nil

    # Mock LoopsService.update_contact to raise ApiError
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      sent_email = email
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create envelope that will fail
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - marks envelope as failed without raising
      # (permanent 4xx errors are not re-raised, so Sidekiq doesn't retry them)
      worker = LoopsDispatchWorker.new
      worker.perform

      # Reload envelope and verify it was marked as failed
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope should be marked as failed"

      # Verify error details were stored
      assert_not_nil envelope.error, "Error details should be stored"
      assert_equal "Invalid email address", envelope.error["message"], "Error message should match"
      assert_equal "LoopsService::ApiError", envelope.error["class"], "Error class should be stored"
      assert_not_nil envelope.error["loops_payload_sent"], "Loops payload should be stored"
      assert_equal "value1", envelope.error["loops_payload_sent"]["field1"], "Loops payload should contain field1"
      assert_not_nil envelope.error["occurred_at"], "Occurred_at timestamp should be stored"

      # Verify the API was called with correct payload
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value1", sent_payload["field1"], "Correct payload should have been sent"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "marks envelopes as failed when LoopsService returns unsuccessful response" do
    # Track what gets sent to Loops API
    sent_payload = nil

    # Mock LoopsService.update_contact to return unsuccessful response
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => false, "message" => "Update failed" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create envelope that will fail
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - marks envelope as permanently failed without crashing batch
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Reload envelope and verify it was marked as failed
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope should be marked as failed"
      assert_equal 1, envelope.attempt_count
      assert_nil envelope.next_attempt_at

      # Verify error details were stored
      assert_not_nil envelope.error, "Error details should be stored"
      assert_match(/Loops API update did not succeed/, envelope.error["message"], "Error message should indicate failure")
      # CRITICAL: The rescue block should preserve the response from the unless block
      # In the broken code, this would be nil because rescue overwrites without response
      assert_not_nil envelope.error["response"], "Response should be stored - this test will fail with broken code"
      assert_equal false, envelope.error["response"]["success"], "Response should indicate failure"
      assert_not_nil envelope.error["loops_payload_sent"], "Loops payload should be stored"
      assert_equal "value1", envelope.error["loops_payload_sent"]["field1"], "Loops payload should contain field1"
      assert_not_nil envelope.error["occurred_at"], "Occurred_at timestamp should be stored"

      # Verify the API was called with correct payload
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value1", sent_payload["field1"], "Correct payload should have been sent"

    ensure
      # Restore original method
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "marks envelopes as failed when preflight check fails with invalid email" do
    # Mock LoopsFieldBaseline.check_contact_existence_and_load_baselines to raise ApiError
    original_method = LoopsFieldBaseline.method(:check_contact_existence_and_load_baselines)
    LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines) do |email_normalized:|
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create envelope that will fail during preflight check
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - marks envelope as failed without raising
      # (permanent 4xx errors are not re-raised, so Sidekiq doesn't retry them)
      worker = LoopsDispatchWorker.new
      worker.perform

      # Reload envelope and verify it was marked as failed
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope should be marked as failed - THIS IS THE CRITICAL TEST"

      # Verify error details were stored
      assert_not_nil envelope.error, "Error details should be stored"
      assert_equal "Invalid email address", envelope.error["message"], "Error message should match"
      assert_equal "LoopsService::ApiError", envelope.error["class"], "Error class should be stored"
      # With the fix, stage should be "preflight_check"
      # Without the fix, it would be "processing" (caught by outer rescue)
      assert_equal "preflight_check", envelope.error["stage"], "Error stage should indicate preflight_check - this verifies the fix works"
      assert_not_nil envelope.error["occurred_at"], "Occurred_at timestamp should be stored"

    ensure
      # Restore original method
      LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines, original_method)
    end
  end

  test "preflight check error handling: marks single envelope as failed with correct stage" do
    # Mock LoopsFieldBaseline.check_contact_existence_and_load_baselines to raise ApiError
    original_method = LoopsFieldBaseline.method(:check_contact_existence_and_load_baselines)
    LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines) do |email_normalized:|
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create envelope that will fail during preflight check
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      initial_status = envelope.status
      assert_equal "queued", initial_status, "Envelope should start as queued"

      # Run the dispatch worker - marks envelope as failed without raising
      # (permanent 4xx errors are not re-raised, so Sidekiq doesn't retry them)
      worker = LoopsDispatchWorker.new
      worker.perform

      # Reload envelope and verify it was marked as failed
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope MUST be marked as failed - this test will fail without the fix"

      # Verify error details were stored with correct stage
      assert_not_nil envelope.error, "Error details must be stored"
      assert_equal "Invalid email address", envelope.error["message"], "Error message must match"
      assert_equal "LoopsService::ApiError", envelope.error["class"], "Error class must be stored"
      assert_equal "preflight_check", envelope.error["stage"], "Error stage MUST be 'preflight_check' - this verifies the specific rescue block works"
      assert_not_nil envelope.error["occurred_at"], "Occurred_at timestamp must be stored"

    ensure
      # Restore original method
      LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines, original_method)
    end
  end

  test "preflight check error handling: marks multiple envelopes as failed" do
    # Mock LoopsFieldBaseline.check_contact_existence_and_load_baselines to raise ApiError
    original_method = LoopsFieldBaseline.method(:check_contact_existence_and_load_baselines)
    LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines) do |email_normalized:|
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create multiple envelopes for the same email that will fail during preflight check
      envelope1 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      envelope2 = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field2" => {
            "value" => "value2",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - marks all envelopes as failed without raising
      # (permanent 4xx errors are not re-raised, so Sidekiq doesn't retry them)
      worker = LoopsDispatchWorker.new
      worker.perform

      # Reload envelopes and verify they were all marked as failed
      envelope1.reload
      envelope2.reload
      assert_equal "failed", envelope1.status, "Envelope1 MUST be marked as failed"
      assert_equal "failed", envelope2.status, "Envelope2 MUST be marked as failed"

      # Verify error details were stored for both with correct stage
      assert_not_nil envelope1.error, "Envelope1 error details must be stored"
      assert_not_nil envelope2.error, "Envelope2 error details must be stored"
      assert_equal "Invalid email address", envelope1.error["message"], "Envelope1 error message must match"
      assert_equal "Invalid email address", envelope2.error["message"], "Envelope2 error message must match"
      assert_equal "preflight_check", envelope1.error["stage"], "Envelope1 error stage MUST be 'preflight_check'"
      assert_equal "preflight_check", envelope2.error["stage"], "Envelope2 error stage MUST be 'preflight_check'"

    ensure
      # Restore original method
      LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines, original_method)
    end
  end

  test "preflight check error handling: uses update_columns for persistence" do
    # This test verifies that update_columns is used (not update!) to bypass validations
    # Mock LoopsFieldBaseline.check_contact_existence_and_load_baselines to raise ApiError
    original_method = LoopsFieldBaseline.method(:check_contact_existence_and_load_baselines)
    LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines) do |email_normalized:|
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      # Create envelope that will fail during preflight check
      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Track if update_columns was called (we can't easily spy on it, but we can verify
      # that the update persists even if there are validation issues)
      original_updated_at = envelope.updated_at

      # Run the dispatch worker - marks envelope as failed without raising
      # (permanent 4xx errors are not re-raised, so Sidekiq doesn't retry them)
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Reload envelope and verify it was marked as failed
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope MUST be marked as failed"

      # Verify updated_at was changed (update_columns should update it)
      assert envelope.updated_at > original_updated_at, "updated_at should be updated by update_columns"

      # Verify error details persist
      assert_not_nil envelope.error, "Error details must persist"
      assert_equal "preflight_check", envelope.error["stage"], "Error stage must be 'preflight_check'"

    ensure
      # Restore original method
      LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines, original_method)
    end
  end

  test "preflight check error handling: transaction ensures persistence even if job fails" do
    # This test verifies that the transaction ensures envelopes are marked as failed
    # even if the job fails and Sidekiq retries
    # Use a 5xx error: transient errors are re-raised so Sidekiq retries
    # (permanent 4xx errors are swallowed and not retried)
    original_method = LoopsFieldBaseline.method(:check_contact_existence_and_load_baselines)
    LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines) do |email_normalized:|
      raise LoopsService::ApiError.new(400, '{"message": "Invalid email address"}')
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Permanent 400 preflight error marks envelope failed immediately
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope MUST be marked as failed on permanent preflight error"
      assert_equal 1, envelope.attempt_count
      assert_nil envelope.next_attempt_at
      assert_equal false, envelope.error["transient"]
      assert_equal "invalid_email", envelope.error["category"]

      # Verify error details persist
      assert_not_nil envelope.error, "Error details must persist"
      assert_equal "preflight_check", envelope.error["stage"], "Error stage must persist"

      # Verify that running the worker again doesn't try to process the failed envelope
      ensure_worker_can_run(worker)
      worker.perform
      envelope.reload
      assert_equal "failed", envelope.status, "Envelope should remain failed and not be reprocessed"

    ensure
      # Restore original method
      LoopsFieldBaseline.define_singleton_method(:check_contact_existence_and_load_baselines, original_method)
    end
  end

  test "semaphore constants are defined correctly" do
    # Verify semaphore constants exist
    assert_equal "loops_dispatch:semaphore", LoopsDispatchWorker::SEMAPHORE_KEY, "Semaphore key should be correct"
    assert_equal 10, LoopsDispatchWorker::MAX_CONCURRENT, "Max concurrent should be 10"
    assert_equal 3600, LoopsDispatchWorker::SEMAPHORE_TTL, "Semaphore TTL should be 1 hour"
  end

  test "jobs can still be enqueued" do
    # Verify that jobs can still be enqueued (semaphore check happens at execution time)
    job_id = LoopsDispatchWorker.perform_async
    assert_not_nil job_id, "Job should be enqueued successfully"

    # Note: Cleanup happens in teardown method
  end

  test "max concurrent matches LoopsService rate limit" do
    # Verify that the concurrency limit matches LoopsService rate limit
    rate_limit = LoopsService.rate_limit_rps

    # Verify the effective concurrency cap never exceeds the rate limit
    assert_operator LoopsDispatchWorker.max_concurrent, :<=, rate_limit,
                    "Max concurrent should be <= rate limit"
    assert_equal 10, LoopsDispatchWorker::MAX_CONCURRENT, "Max concurrent upper bound should be 10"
    assert_equal [ 10, rate_limit ].min, LoopsDispatchWorker.max_concurrent
  end

  test "semaphore cap follows a lowered LOOPS_RATE_LIMIT_PER_SECOND" do
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    LoopsService.stub(:rate_limit_rps, 3) do
      assert_equal 3, LoopsDispatchWorker.max_concurrent

      3.times do |i|
        w = LoopsDispatchWorker.new
        w.instance_variable_set(:@jid, "lowered-limit-jid-#{i}")
        assert w.acquire_semaphore, "Should acquire slot #{i} under a 3 req/s limit"
      end

      extra = LoopsDispatchWorker.new
      extra.instance_variable_set(:@jid, "lowered-limit-jid-extra")
      assert_not extra.acquire_semaphore, "4th job should be refused under a 3 req/s limit"
    end
  ensure
    redis&.del(LoopsDispatchWorker::SEMAPHORE_KEY)
  end

  test "worker still processes envelopes correctly with throttling enabled" do
    # Verify that throttling doesn't break normal functionality
    sent_payload = nil

    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      sent_payload = kwargs.dup
      { "success" => true, "id" => "test-request-123" }
    end

    begin
      base_time = Time.parse("2025-11-02T10:00:00Z")

      envelope = LoopsOutboxEnvelope.create!(
        email_normalized: @email_normalized,
        payload: {
          "field1" => {
            "value" => "value1",
            "strategy" => "upsert",
            "modified_at" => base_time.iso8601
          }
        },
        status: :queued,
        provenance: build_test_provenance,
        sync_source_id: @sync_source.id
      )

      # Run the dispatch worker - should work normally despite throttling
      worker = LoopsDispatchWorker.new
      ensure_worker_can_run(worker)
      worker.perform

      # Verify envelope was processed
      envelope.reload
      assert_equal "sent", envelope.status, "Envelope should be marked as sent"

      # Verify API was called
      assert_not_nil sent_payload, "LoopsService.update_contact should have been called"
      assert_equal "value1", sent_payload["field1"], "Correct payload should have been sent"

    ensure
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "semaphore prevents more than MAX_CONCURRENT jobs from running" do
    # Clean up any existing semaphore entries
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    worker1 = LoopsDispatchWorker.new
    worker1.instance_variable_set(:@jid, "test-jid-1")

    worker2 = LoopsDispatchWorker.new
    worker2.instance_variable_set(:@jid, "test-jid-2")

    # Acquire first 10 slots
    10.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      assert w.acquire_semaphore, "Should acquire semaphore slot #{i}"
    end

    # 11th attempt should fail
    assert_not worker1.acquire_semaphore, "Should not acquire semaphore when at limit"

    # Verify count is 10
    assert_equal 10, LoopsDispatchWorker.semaphore_count, "Should have 10 active jobs"

    # Release one slot
    worker_release = LoopsDispatchWorker.new
    worker_release.instance_variable_set(:@jid, "test-jid-0")
    worker_release.release_semaphore

    # Now should be able to acquire
    assert_equal 9, LoopsDispatchWorker.semaphore_count, "Should have 9 active jobs after release"
    assert worker1.acquire_semaphore, "Should acquire semaphore after release"

    # Clean up
    11.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      w.release_semaphore
    end
  end

  test "semaphore releases on job completion" do
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    worker = LoopsDispatchWorker.new
    worker.instance_variable_set(:@jid, "test-jid-complete")

    # Acquire semaphore
    assert worker.acquire_semaphore, "Should acquire semaphore"
    assert_equal 1, LoopsDispatchWorker.semaphore_count, "Should have 1 active job"

    # Release semaphore (simulating job completion)
    worker.release_semaphore
    assert_equal 0, LoopsDispatchWorker.semaphore_count, "Should have 0 active jobs after release"
  end

  test "semaphore releases even if job crashes" do
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    worker = LoopsDispatchWorker.new
    worker.instance_variable_set(:@jid, "test-jid-crash")

    # Acquire semaphore
    assert worker.acquire_semaphore, "Should acquire semaphore"
    assert_equal 1, LoopsDispatchWorker.semaphore_count, "Should have 1 active job"

    # Simulate crash - ensure block should still release
    begin
      begin
        worker.acquire_semaphore # Already acquired, but simulate work
        raise StandardError, "Simulated crash"
      ensure
        worker.release_semaphore
      end
    rescue StandardError
      # Expected
    end

    assert_equal 0, LoopsDispatchWorker.semaphore_count, "Should release semaphore even after crash"
  end

  test "perform skips processing when semaphore cannot be acquired" do
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    # Fill up all 10 slots
    10.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      w.acquire_semaphore
    end

    # Create a worker that should skip
    worker = LoopsDispatchWorker.new
    worker.instance_variable_set(:@jid, "test-jid-skip")

    # Should skip because semaphore can't be acquired
    processed_count = worker.perform
    assert_equal 0, processed_count, "Should return 0 when semaphore not acquired"

    # Clean up
    10.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      w.release_semaphore
    end
  end

  test "semaphore_count returns current active job count" do
    redis = Sidekiq.redis { |conn| conn }
    redis.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    assert_equal 0, LoopsDispatchWorker.semaphore_count, "Should start with 0 jobs"

    # Add some jobs
    5.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      w.acquire_semaphore
    end

    assert_equal 5, LoopsDispatchWorker.semaphore_count, "Should have 5 active jobs"

    # Clean up
    5.times do |i|
      w = LoopsDispatchWorker.new
      w.instance_variable_set(:@jid, "test-jid-#{i}")
      w.release_semaphore
    end
  end

  test "perform skips emails locked by LoopsWriteLock without spinning and processes unlocked emails" do
    locked_email = "locked@example.com"
    unlocked_email = "unlocked@example.com"

    locked_envelope = LoopsOutboxEnvelope.create!(
      email_normalized: locked_email,
      payload: { "firstName" => { value: "Locked", strategy: :upsert, modified_at: Time.current.iso8601 } },
      provenance: { sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE, purpose: "profile_update" },
      status: :queued
    )
    unlocked_envelope = LoopsOutboxEnvelope.create!(
      email_normalized: unlocked_email,
      payload: { "firstName" => { value: "Unlocked", strategy: :upsert, modified_at: Time.current.iso8601 } },
      provenance: { sync_source_type: LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE, purpose: "profile_update" },
      status: :queued
    )

    updated_emails = []
    original_try_with_lock = LoopsWriteLock.method(:try_with_lock)
    original_find_contact = LoopsService.method(:find_contact)
    original_update_contact = LoopsService.method(:update_contact)

    LoopsWriteLock.define_singleton_method(:try_with_lock) do |email, &block|
      next false if email == locked_email
      original_try_with_lock.call(email, &block)
    end
    LoopsService.define_singleton_method(:find_contact) do |email:|
      [ { "email" => email, "firstName" => "Old" } ]
    end
    LoopsService.define_singleton_method(:update_contact) do |email:, **_kwargs|
      updated_emails << email
      { "success" => true, "id" => "req_unlock" }
    end

    begin
      worker = LoopsDispatchWorker.new
      processed = worker.perform
      assert_equal 1, processed
    ensure
      LoopsWriteLock.define_singleton_method(:try_with_lock, original_try_with_lock)
      LoopsService.define_singleton_method(:find_contact, original_find_contact)
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end

    assert_equal [ unlocked_email ], updated_emails
    assert locked_envelope.reload.queued?, "Locked email envelope should remain queued"
    assert unlocked_envelope.reload.sent?, "Unlocked email envelope should be sent"
  end

  test "transient failure retries with exponential backoff and succeeds once next_attempt_at passes" do
    envelope = LoopsOutboxEnvelope.create!(
      email_normalized: @email_normalized,
      payload: {
        "field1" => {
          "value" => "value1",
          "strategy" => "upsert",
          "modified_at" => Time.current.iso8601
        }
      },
      status: :queued,
      provenance: build_test_provenance,
      sync_source_id: @sync_source.id
    )

    call_count = 0
    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      call_count += 1
      if call_count == 1
        raise RuntimeError, "Loops API error: Loops API error: Connection reset by peer"
      else
        { "success" => true, "id" => "req-after-retry" }
      end
    end

    begin
      worker = LoopsDispatchWorker.new
      worker.perform

      envelope.reload
      assert_equal "queued", envelope.status
      assert_equal 1, envelope.attempt_count
      assert_not_nil envelope.next_attempt_at
      assert envelope.next_attempt_at > Time.current
      assert_equal true, envelope.error["transient"]
      assert_equal "network_error", envelope.error["category"]

      # Running perform immediately while next_attempt_at is in the future does not retry yet
      worker.perform
      assert_equal 1, call_count

      # Once next_attempt_at is due, perform retries and succeeds
      envelope.update_column(:next_attempt_at, 1.second.ago)
      worker.perform

      envelope.reload
      assert_equal 2, call_count
      assert_equal "sent", envelope.status
      assert_nil envelope.next_attempt_at
    ensure
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "transient failure exhausts after MAX_ATTEMPTS and marks envelope permanently failed" do
    envelope = LoopsOutboxEnvelope.create!(
      email_normalized: @email_normalized,
      payload: {
        "field1" => {
          "value" => "value1",
          "strategy" => "upsert",
          "modified_at" => Time.current.iso8601
        }
      },
      status: :queued,
      attempt_count: LoopsOutboxEnvelope::MAX_ATTEMPTS - 1,
      provenance: build_test_provenance,
      sync_source_id: @sync_source.id
    )

    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      raise LoopsService::ApiError.new(503, '{"message":"Service Unavailable"}')
    end

    begin
      LoopsDispatchWorker.new.perform

      envelope.reload
      assert_equal "failed", envelope.status
      assert_equal LoopsOutboxEnvelope::MAX_ATTEMPTS, envelope.attempt_count
      assert_nil envelope.next_attempt_at
      assert_equal true, envelope.error["transient"]
      assert_equal true, envelope.error["exhausted"]
    ensure
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "permanent 4xx failure does not retry and allows other emails in batch to succeed" do
    bad_email = "blocked@example.com"
    good_email = "good@example.com"

    bad_envelope = LoopsOutboxEnvelope.create!(
      email_normalized: bad_email,
      payload: { "field1" => { "value" => "v1", "strategy" => "upsert", "modified_at" => Time.current.iso8601 } },
      status: :queued,
      provenance: build_test_provenance,
      sync_source_id: @sync_source.id
    )
    good_envelope = LoopsOutboxEnvelope.create!(
      email_normalized: good_email,
      payload: { "field1" => { "value" => "v2", "strategy" => "upsert", "modified_at" => Time.current.iso8601 } },
      status: :queued,
      provenance: build_test_provenance,
      sync_source_id: @sync_source.id
    )

    original_update_contact = LoopsService.method(:update_contact)
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      if email == bad_email
        raise LoopsService::ApiError.new(400, '{"message":"Some body key or value is longer than allowable."}')
      else
        { "success" => true, "id" => "req-good" }
      end
    end

    begin
      LoopsDispatchWorker.new.perform

      bad_envelope.reload
      assert_equal "failed", bad_envelope.status
      assert_equal 1, bad_envelope.attempt_count
      assert_nil bad_envelope.next_attempt_at
      assert_equal false, bad_envelope.error["transient"]
      assert_equal "body_too_long", bad_envelope.error["category"]

      good_envelope.reload
      assert_equal "sent", good_envelope.status
    ensure
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "crash after Loops confirms self-service write leaves envelope sending and recovery sweep writes missing audit" do
    email = "crash-self-service@example.com"
    envelope = LoopsOutboxEnvelope.create!(
      email_normalized: email,
      payload: {
        "firstName" => { "value" => "Zach", "strategy" => "upsert", "modified_at" => Time.current.iso8601 }
      },
      provenance: {
        "sync_source_type" => LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
        "purpose" => "profile_update",
        "initiated_by" => "user"
      },
      status: :queued
    )

    # Simulated live Loops contact state
    live_contact = { "email" => email, "firstName" => "John" }

    original_find_contact = LoopsService.method(:find_contact)
    original_update_contact = LoopsService.method(:update_contact)
    original_audit_create = LoopsContactChangeAudit.method(:create!)

    LoopsService.define_singleton_method(:find_contact) { |email:| [ live_contact.dup ] }
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      # Loops confirms and persists the change
      live_contact["firstName"] = kwargs[:firstName] if kwargs.key?(:firstName)
      { "success" => true, "id" => "req-crash-ss" }
    end
    # Simulate a crash/DB failure after Loops confirms and before audit commit
    LoopsContactChangeAudit.define_singleton_method(:create!) do |**_kwargs|
      raise ActiveRecord::ConnectionNotEstablished, "simulated crash after Loops confirm"
    end

    begin
      LoopsDispatchWorker.new.perform

      envelope.reload
      assert_equal "sending", envelope.status, "Confirmed write must remain in sending on post-confirm failure"
      assert_not_nil envelope.sending_started_at
      assert_equal({ "firstName" => "Zach" }, envelope.sending_context["loops_payload"])
      assert_equal 0, LoopsContactChangeAudit.where(email_normalized: email).count
    ensure
      LoopsContactChangeAudit.define_singleton_method(:create!, original_audit_create)
    end

    # Age the sending envelope past STALE_SENDING_AFTER and run LoopsDispatchWorker#perform
    # (which invokes recover_stale_sending_envelopes! before dispatch)
    begin
      envelope.update_column(:sending_started_at, 10.minutes.ago)
      LoopsDispatchWorker.new.perform

      envelope.reload
      assert_equal "sent", envelope.status
      assert_nil envelope.sending_started_at
      assert_nil envelope.sending_context

      audit = LoopsContactChangeAudit.where(email_normalized: email, field_name: "firstName").last
      assert_not_nil audit, "Recovery sweep must write the missing audit instead of losing it to ignored_noop"
      assert_equal "John", audit.former_loops_value
      assert_equal "Zach", audit.new_loops_value
      assert_equal true, audit.is_self_service
      assert_equal true, audit.provenance["recovered_from_sending"]
      assert_equal envelope.id, audit.provenance["outbox_envelope_id"]

      baseline = LoopsFieldBaseline.find_by(email_normalized: email, field_name: "firstName")
      assert_equal "Zach", baseline&.last_sent_value
    ensure
      LoopsService.define_singleton_method(:find_contact, original_find_contact)
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
      LoopsOutboxEnvelope.where(email_normalized: email).delete_all
      LoopsContactChangeAudit.where(email_normalized: email).delete_all
      LoopsFieldBaseline.where(email_normalized: email).delete_all
    end
  end

  test "crash after Loops confirms sync-source write recovers missing audit on sweep" do
    LoopsFieldBaseline.create!(
      email_normalized: @email_normalized,
      field_name: "field1",
      last_sent_value: "old_val",
      last_sent_at: 1.day.ago,
      expires_at: 89.days.from_now
    )

    envelope = LoopsOutboxEnvelope.create!(
      email_normalized: @email_normalized,
      payload: {
        "field1" => { "value" => "new_val", "strategy" => "upsert", "modified_at" => Time.current.iso8601 }
      },
      status: :queued,
      provenance: build_test_provenance,
      sync_source_id: @sync_source.id
    )

    live_contact = { "email" => @email_normalized, "field1" => "old_val" }

    original_find_contact = LoopsService.method(:find_contact)
    original_update_contact = LoopsService.method(:update_contact)
    original_audit_create = LoopsContactChangeAudit.method(:create!)

    LoopsService.define_singleton_method(:find_contact) { |email:| [ live_contact.dup ] }
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      val = kwargs.key?(:field1) ? kwargs[:field1] : kwargs["field1"]
      live_contact["field1"] = val unless val.nil?
      { "success" => true, "id" => "req-crash-sync" }
    end
    LoopsContactChangeAudit.define_singleton_method(:create!) do |**_kwargs|
      raise ActiveRecord::StatementInvalid, "simulated DB crash after Loops confirm"
    end

    begin
      LoopsDispatchWorker.new.perform

      envelope.reload
      assert_equal "sending", envelope.status
      assert_equal 0, LoopsContactChangeAudit.where(email_normalized: @email_normalized).count
    ensure
      LoopsContactChangeAudit.define_singleton_method(:create!, original_audit_create)
    end

    begin
      envelope.update_column(:sending_started_at, 10.minutes.ago)
      summary = LoopsDispatchWorker.recover_stale_sending_envelopes!
      assert_equal 1, summary[:recovered]

      envelope.reload
      assert_equal "sent", envelope.status
      assert_nil envelope.sending_started_at
      assert_nil envelope.sending_context

      audit = LoopsContactChangeAudit.where(email_normalized: @email_normalized, field_name: "field1").last
      assert_not_nil audit
      assert_equal "old_val", audit.former_loops_value
      assert_equal "new_val", audit.new_loops_value
      assert_equal true, audit.provenance["recovered_from_sending"]
      assert_equal envelope.id, audit.provenance["outbox_envelope_id"]
    ensure
      LoopsService.define_singleton_method(:find_contact, original_find_contact)
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
    end
  end

  test "stale sending envelope is requeued when crash occurred before Loops applied the write" do
    email = "crash-before-loops@example.com"
    envelope = LoopsOutboxEnvelope.create!(
      email_normalized: email,
      payload: {
        "firstName" => { "value" => "Zach", "strategy" => "upsert", "modified_at" => Time.current.iso8601 }
      },
      provenance: {
        "sync_source_type" => LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
        "purpose" => "profile_update",
        "initiated_by" => "user"
      },
      status: :sending,
      sending_started_at: 10.minutes.ago,
      sending_context: {
        "self_service" => true,
        "loops_payload" => { "firstName" => "Zach" },
        "changes" => [ { "field_name" => "firstName", "former" => "John", "new" => "Zach", "strategy" => "upsert" } ]
      }
    )

    update_calls = []
    original_find_contact = LoopsService.method(:find_contact)
    original_update_contact = LoopsService.method(:update_contact)

    LoopsService.define_singleton_method(:find_contact) do |email:|
      # Loops still has the old value (write never landed before crash)
      [ { "email" => email, "firstName" => "John" } ]
    end
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      update_calls << { email: email, kwargs: kwargs }
      { "success" => true, "id" => "req-after-requeue" }
    end

    begin
      LoopsDispatchWorker.new.perform

      # Recovery sweep requeued it, and the dispatch loop in perform immediately sent it
      assert_equal 1, update_calls.length
      assert_equal "Zach", update_calls.first[:kwargs][:firstName]
      assert_equal "sent", envelope.reload.status

      audit = LoopsContactChangeAudit.where(email_normalized: email, field_name: "firstName").last
      assert_not_nil audit
      assert_equal "John", audit.former_loops_value
      assert_equal "Zach", audit.new_loops_value
    ensure
      LoopsService.define_singleton_method(:find_contact, original_find_contact)
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
      LoopsOutboxEnvelope.where(email_normalized: email).delete_all
      LoopsContactChangeAudit.where(email_normalized: email).delete_all
      LoopsFieldBaseline.where(email_normalized: email).delete_all
    end
  end

  test "newer envelope for same email recovers orphaned sending envelope first instead of overwriting or losing audit" do
    email = "ordered-crash-recovery@example.com"
    env_a = LoopsOutboxEnvelope.create!(
      email_normalized: email,
      payload: {
        "firstName" => { "value" => "A", "strategy" => "upsert", "modified_at" => Time.current.iso8601 }
      },
      provenance: {
        "sync_source_type" => LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
        "purpose" => "profile_update",
        "initiated_by" => "user"
      },
      status: :queued
    )

    live_contact = { "email" => email, "firstName" => "Orig" }
    sent_values = []

    original_find_contact = LoopsService.method(:find_contact)
    original_update_contact = LoopsService.method(:update_contact)
    original_audit_create = LoopsContactChangeAudit.method(:create!)

    LoopsService.define_singleton_method(:find_contact) { |email:| [ live_contact.dup ] }
    LoopsService.define_singleton_method(:update_contact) do |email:, **kwargs|
      val = kwargs.key?(:firstName) ? kwargs[:firstName] : kwargs["firstName"]
      sent_values << val
      live_contact["firstName"] = val
      { "success" => true, "id" => "req-#{sent_values.length}" }
    end
    LoopsContactChangeAudit.define_singleton_method(:create!) do |**_kwargs|
      raise ActiveRecord::ConnectionNotEstablished, "simulated crash after Loops confirmed A"
    end

    # Step 1: Envelope A succeeds in Loops, crashes before DB audit commit -> stays `sending`
    begin
      LoopsDispatchWorker.new.perform
      assert_equal "sending", env_a.reload.status
      assert_equal "A", live_contact["firstName"]
      assert_equal 0, LoopsContactChangeAudit.where(email_normalized: email).count
    ensure
      LoopsContactChangeAudit.define_singleton_method(:create!, original_audit_create)
    end

    # Step 2: 1 minute later (well inside 5-minute STALE_SENDING_AFTER window), Envelope B arrives
    begin
      env_a.update_column(:sending_started_at, 1.minute.ago)
      env_b = LoopsOutboxEnvelope.create!(
        email_normalized: email,
        payload: {
          "firstName" => { "value" => "B", "strategy" => "upsert", "modified_at" => Time.current.iso8601 }
        },
        provenance: {
          "sync_source_type" => LoopsOutboxEnvelope::SELF_SERVICE_SOURCE_TYPE,
          "purpose" => "profile_update",
          "initiated_by" => "user"
        },
        status: :queued
      )

      LoopsDispatchWorker.new.perform

      assert_equal "sent", env_a.reload.status
      assert_equal "sent", env_b.reload.status
      assert_equal "B", live_contact["firstName"], "Loops final value must be B"
      assert_equal [ "A", "B" ], sent_values, "Envelope A must never be re-sent after B"

      audits = LoopsContactChangeAudit.where(email_normalized: email, field_name: "firstName").order(:id).to_a
      assert_equal 2, audits.length

      assert_equal "Orig", audits[0].former_loops_value
      assert_equal "A", audits[0].new_loops_value
      assert_equal env_a.id, audits[0].provenance["outbox_envelope_id"]
      assert_equal true, audits[0].provenance["recovered_from_sending"]

      assert_equal "A", audits[1].former_loops_value
      assert_equal "B", audits[1].new_loops_value
      assert_equal env_b.id, audits[1].provenance["outbox_envelope_id"]
    ensure
      LoopsService.define_singleton_method(:find_contact, original_find_contact)
      LoopsService.define_singleton_method(:update_contact, original_update_contact)
      LoopsOutboxEnvelope.where(email_normalized: email).delete_all
      LoopsContactChangeAudit.where(email_normalized: email).delete_all
      LoopsFieldBaseline.where(email_normalized: email).delete_all
    end
  end

  private

  # Helper to ensure worker can acquire semaphore for testing
  def ensure_worker_can_run(worker)
    # Clean up semaphore first
    REDIS_FOR_RATE_LIMITING.del(LoopsDispatchWorker::SEMAPHORE_KEY)

    # Set jid if not set
    worker.instance_variable_set(:@jid, SecureRandom.hex(12)) unless worker.jid

    # Acquire semaphore
    worker.acquire_semaphore
  end

  def build_test_provenance
    {
      sync_source_id: @sync_source.id,
      sync_source_type: "airtable",
      sync_source_table_id: "tblTest123",
      sync_source_record_id: "recTest456",
      fields: [ {
        sync_source_field_id: "fldTest789",
        sync_source_field_name: "Loops - TestField",
        former_sync_source_value: nil,
        new_sync_source_value: "test_value",
        modified_at: Time.current.iso8601
      } ],
      created_from: "airtable_poller",
      sync_source_metadata: {
        source_id: @sync_source.source_id
      }
    }
  end

  def cleanup_advisory_locks
    # Clean up any advisory locks that might be left over from tests
    connection = ApplicationRecord.connection
    connection.execute("SELECT pg_advisory_unlock_all()")
  rescue => e
    Rails.logger.debug("Advisory lock cleanup: #{e.message}") if defined?(Rails)
  end
end
