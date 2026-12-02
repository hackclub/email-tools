require "test_helper"

class LoopsBaselineReconcilerWorkerTest < ActiveSupport::TestCase
  parallelize(workers: 1)
  self.use_transactional_tests = false

  def setup
    cleanup
    @worker = LoopsBaselineReconcilerWorker.new
  end

  def teardown
    cleanup
  end

  def cleanup
    ActiveRecord::Base.connection.execute("SELECT pg_advisory_unlock_all()")
    LoopsOutboxEnvelope.delete_all
    LoopsFieldBaseline.delete_all
    LoopsListSubscription.delete_all
  end

  def create_baseline(email, field_name, value, last_reconciled_at: nil)
    LoopsFieldBaseline.create!(
      email_normalized: email,
      field_name: field_name,
      last_sent_value: value,
      last_sent_at: 2.days.ago,
      expires_at: 88.days.from_now,
      last_reconciled_at: last_reconciled_at
    )
  end

  def with_stub(object, method_name, replacement)
    original = object.method(method_name)
    object.define_singleton_method(method_name) do |*args, **kwargs, &block|
      replacement.call(*args, **kwargs, &block)
    end
    yield
  ensure
    object.define_singleton_method(method_name, original)
  end

  test "select_candidates prioritizes subscribed=true first, then unknown, then subscribed=false, oldest first" do
    # Unsubscribed, never reconciled
    create_baseline("unsub@example.com", "subscribed", false, last_reconciled_at: nil)
    # Unknown subscription status, never reconciled
    create_baseline("unknown@example.com", "firstName", "Pat", last_reconciled_at: nil)
    # Subscribed, reconciled 3 days ago
    create_baseline("sub-old@example.com", "subscribed", true, last_reconciled_at: 3.days.ago)
    # Subscribed, never reconciled (highest priority: subscribed=true + NULLS FIRST)
    create_baseline("sub-never@example.com", "subscribed", true, last_reconciled_at: nil)
    # Subscribed, reconciled 2 hours ago (within 24h min_interval -> excluded)
    create_baseline("sub-recent@example.com", "subscribed", true, last_reconciled_at: 2.hours.ago)
    # Subscribed, never reconciled, but has a queued outbox envelope -> excluded
    create_baseline("sub-queued@example.com", "subscribed", true, last_reconciled_at: nil)
    LoopsOutboxEnvelope.create!(
      email_normalized: "sub-queued@example.com",
      payload: { "firstName" => { "value" => "New", "strategy" => "upsert" } },
      provenance: { "sync_source_type" => "self_service" },
      status: :queued
    )
    # Subscribed, never reconciled, but has a sending outbox envelope -> excluded
    create_baseline("sub-sending@example.com", "subscribed", true, last_reconciled_at: nil)
    LoopsOutboxEnvelope.create!(
      email_normalized: "sub-sending@example.com",
      payload: { "firstName" => { "value" => "InFlight", "strategy" => "upsert" } },
      provenance: { "sync_source_type" => "self_service" },
      status: :sending,
      sending_started_at: Time.current
    )

    candidates = @worker.select_candidates(limit: 10, min_interval: 24.hours)
    assert_equal %w[sub-never@example.com sub-old@example.com unknown@example.com unsub@example.com], candidates

    # Respects batch_size limit
    limited = @worker.select_candidates(limit: 2, min_interval: 24.hours)
    assert_equal %w[sub-never@example.com sub-old@example.com], limited
  end

  test "reconciles drifted, added, and cleared writable fields while respecting reserved/system fields" do
    email = "drift@example.com"
    create_baseline(email, "subscribed", true)
    create_baseline(email, "firstName", "OldName")
    create_baseline(email, "staleField", "GoneInLoops")
    create_baseline(email, "unchangedField", "Same")

    live_contact = {
      "id" => "loops_123",
      "email" => email,
      "userId" => "u_123",
      "subscribed" => false,
      "unsubscribed" => true,
      "firstName" => "NewName",
      "lastName" => "AddedInLoops",
      "unchangedField" => "Same",
      "mailingLists" => { "list_abc" => true, "list_off" => false }
    }

    find_calls = []
    with_stub(LoopsService, :find_contact, ->(email:) { find_calls << email; [ live_contact ] }) do
      summary = @worker.perform(5, 24)

      assert_equal 1, summary[:checked]
      assert_equal 1, summary[:drifted_contacts]
      # subscribed (true->false), firstName (OldName->NewName), lastName (created), staleField (cleared to nil)
      assert_equal 4, summary[:drifted_fields]
      assert_equal 0, summary[:errors]
    end

    assert_equal [ email ], find_calls

    baselines = LoopsFieldBaseline.where(email_normalized: email).index_by(&:field_name)
    assert_equal false, baselines["subscribed"].last_sent_value
    assert_equal "NewName", baselines["firstName"].last_sent_value
    assert_equal "AddedInLoops", baselines["lastName"].last_sent_value
    assert_nil baselines["staleField"].last_sent_value
    assert_equal "Same", baselines["unchangedField"].last_sent_value

    # Reserved/system fields must never be created as writable baselines
    %w[id email userId unsubscribed mailingLists].each do |reserved|
      assert_nil baselines[reserved], "Expected reserved/system field #{reserved} not to be stored as baseline"
    end

    # All baselines have last_reconciled_at stamped
    assert baselines.values.all? { |b| b.last_reconciled_at.present? }

    # Live mailing list subscription seeded
    assert LoopsListSubscription.exists?(email_normalized: email, list_id: "list_abc")
    assert_not LoopsListSubscription.exists?(email_normalized: email, list_id: "list_off")
  end

  test "skips contacts currently locked by LoopsWriteLock" do
    locked_email = "locked@example.com"
    free_email = "free@example.com"
    create_baseline(locked_email, "subscribed", true)
    create_baseline(free_email, "subscribed", true)

    original_try_with_lock = LoopsWriteLock.method(:try_with_lock)
    checked = []

    with_stub(LoopsWriteLock, :try_with_lock, ->(email, &block) {
      next false if email == locked_email
      original_try_with_lock.call(email, &block)
    }) do
      with_stub(LoopsService, :find_contact, ->(email:) { checked << email; [ { "email" => email, "subscribed" => true } ] }) do
        summary = @worker.perform(10, 24)

        assert_equal 1, summary[:checked]
        assert_equal 1, summary[:skipped_locked]
        assert_equal [ free_email ], checked
      end
    end

    # Locked contact keeps last_reconciled_at nil so it is picked up next run
    assert_nil LoopsFieldBaseline.find_by(email_normalized: locked_email, field_name: "subscribed").last_reconciled_at
    assert_not_nil LoopsFieldBaseline.find_by(email_normalized: free_email, field_name: "subscribed").last_reconciled_at
  end

  test "handles missing contact in Loops gracefully and stamps last_reconciled_at" do
    email = "deleted@example.com"
    create_baseline(email, "subscribed", true)

    with_stub(LoopsService, :find_contact, ->(email:) { [] }) do
      summary = @worker.perform(5, 24)

      assert_equal 1, summary[:checked]
      assert_equal 1, summary[:missing_contacts]
      assert_equal 0, summary[:drifted_contacts]
    end

    assert_not_nil LoopsFieldBaseline.find_by(email_normalized: email, field_name: "subscribed").last_reconciled_at
  end

  test "stops batch early on LoopsService::RateLimitError" do
    create_baseline("a@example.com", "subscribed", true)
    create_baseline("b@example.com", "subscribed", true)
    create_baseline("c@example.com", "subscribed", true)

    calls = 0
    with_stub(LoopsService, :find_contact, ->(email:) {
      calls += 1
      raise LoopsService::RateLimitError, "Rate limit exceeded" if calls == 2
      [ { "email" => email, "subscribed" => true } ]
    }) do
      summary = @worker.perform(5, 24)

      assert_equal 1, summary[:checked]
      assert_equal true, summary[:rate_limited]
      assert_equal 2, calls, "Should stop immediately upon RateLimitError and not call third contact"
    end
  end

  test "isolates per-contact errors and continues reconciling remaining contacts" do
    create_baseline("a@example.com", "subscribed", true)
    create_baseline("b@example.com", "subscribed", true)

    with_stub(LoopsService, :find_contact, ->(email:) {
      raise LoopsService::ApiError.new(500, '{"message":"boom"}') if email == "a@example.com"
      [ { "email" => email, "subscribed" => true } ]
    }) do
      summary = @worker.perform(5, 24)

      assert_equal 1, summary[:checked]
      assert_equal 1, summary[:errors]
      assert_nil LoopsFieldBaseline.find_by(email_normalized: "a@example.com").last_reconciled_at
      assert_not_nil LoopsFieldBaseline.find_by(email_normalized: "b@example.com").last_reconciled_at
    end
  end
end
