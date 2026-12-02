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

  def create_contact(email, klass, last_reconciled_at: nil, created_at: nil)
    value = { subscribed: true, unsubscribed: false }[klass]
    field, val = value.nil? ? [ "firstName", "Pat" ] : [ "subscribed", value ]
    baseline = create_baseline(email, field, val, last_reconciled_at: last_reconciled_at)
    baseline.update_columns(created_at: created_at) if created_at
    baseline
  end

  def live_contact_for(email)
    case email
    when /\Asub/ then { "email" => email, "subscribed" => true }
    when /\Aunsub/ then { "email" => email, "subscribed" => false }
    else { "email" => email }
    end
  end

  test "class_quotas give every class a slot and leave the rest to the oldest lane" do
    assert_equal({ subscribed: 15, unknown: 5, unsubscribed: 2 }, LoopsBaselineReconcilerWorker.class_quotas(50))
    assert_equal 28, LoopsBaselineReconcilerWorker.oldest_lane_size(50)

    assert_equal({ subscribed: 3, unknown: 1, unsubscribed: 1 }, LoopsBaselineReconcilerWorker.class_quotas(10))
    assert_equal 5, LoopsBaselineReconcilerWorker.oldest_lane_size(10)

    # Too small for one slot per class: everything goes to the oldest lane
    assert_equal({ subscribed: 0, unknown: 0, unsubscribed: 0 }, LoopsBaselineReconcilerWorker.class_quotas(2))
    assert_equal 2, LoopsBaselineReconcilerWorker.oldest_lane_size(2)
  end

  test "default schedule reconciles a 200k-contact population within the stated window" do
    # 28 oldest-lane slots x 288 runs/day = 8,064 contacts/day
    assert_in_delta 24.8, LoopsBaselineReconcilerWorker.full_cycle_days(200_000), 0.1
    assert_operator LoopsBaselineReconcilerWorker.full_cycle_days(200_000), :<=, LoopsBaselineReconcilerWorker::RECONCILE_WINDOW_DAYS
    assert_equal Float::INFINITY, LoopsBaselineReconcilerWorker.full_cycle_days(10, limit: 0)

    config = YAML.load_file(Rails.root.join("config/sidekiq.yml"), permitted_classes: [ Symbol ])
    schedule = (config[:schedule] || config[":schedule"])&.fetch("loops_baseline_reconciler", nil)
    assert_equal [ "#{LoopsBaselineReconcilerWorker::SCHEDULE_INTERVAL_MINUTES}m" ], schedule&.fetch("every"),
      "SCHEDULE_INTERVAL_MINUTES must match config/sidekiq.yml"
  end

  test "select_candidates excludes recent and in-flight contacts and orders by staleness" do
    create_contact("sub-old@example.com", :subscribed, last_reconciled_at: 3.days.ago)
    # Never reconciled but just created: staleness counts from created_at, so it queues behind sub-old
    create_contact("sub-new@example.com", :subscribed)
    create_contact("sub-recent@example.com", :subscribed, last_reconciled_at: 2.hours.ago)
    create_contact("sub-queued@example.com", :subscribed)
    LoopsOutboxEnvelope.create!(
      email_normalized: "sub-queued@example.com",
      payload: { "firstName" => { "value" => "New", "strategy" => "upsert" } },
      provenance: { "sync_source_type" => "self_service" },
      status: :queued
    )
    create_contact("sub-sending@example.com", :subscribed)
    LoopsOutboxEnvelope.create!(
      email_normalized: "sub-sending@example.com",
      payload: { "firstName" => { "value" => "InFlight", "strategy" => "upsert" } },
      provenance: { "sync_source_type" => "self_service" },
      status: :sending,
      sending_started_at: Time.current
    )
    create_contact("unknown@example.com", :unknown, created_at: 10.days.ago)
    create_contact("unsub@example.com", :unsubscribed, created_at: 5.days.ago)

    with_class = @worker.select_candidates_with_class(limit: 10, min_interval: 24.hours)
    assert_equal [
      [ "unknown@example.com", :unknown ],
      [ "unsub@example.com", :unsubscribed ],
      [ "sub-old@example.com", :subscribed ],
      [ "sub-new@example.com", :subscribed ]
    ], with_class
    assert_equal with_class.map(&:first), @worker.select_candidates(limit: 10, min_interval: 24.hours)

    # Batch too small for class quotas: oldest lane only
    assert_equal %w[unknown@example.com unsub@example.com], @worker.select_candidates(limit: 2, min_interval: 24.hours)
  end

  test "subscribed backlog cannot starve other classes" do
    # A large, stale subscribed backlog that the old ordering always served first
    12.times { |i| create_contact("sub#{i}@example.com", :subscribed, created_at: 60.days.ago) }
    3.times { |i| create_contact("unknown#{i}@example.com", :unknown, created_at: 1.day.ago - i.minutes) }
    2.times { |i| create_contact("unsub#{i}@example.com", :unsubscribed, created_at: 1.day.ago - i.minutes) }

    classes = @worker.select_candidates_with_class(limit: 10, min_interval: 24.hours).map(&:last)
    assert_equal 10, classes.size
    assert_equal 1, classes.count(:unknown)
    assert_equal 1, classes.count(:unsubscribed)
    assert_equal 8, classes.count(:subscribed)
  end

  test "every class advances last_reconciled_at each run and every contact is reconciled within the bound" do
    30.times { |i| create_contact("sub#{i}@example.com", :subscribed, created_at: 40.days.ago + i.minutes) }
    30.times { |i| create_contact("unknown#{i}@example.com", :unknown, created_at: 20.days.ago + i.minutes) }
    6.times { |i| create_contact("unsub#{i}@example.com", :unsubscribed, created_at: 10.days.ago + i.minutes) }
    total = 66
    limit = 10
    max_runs = (total.to_f / LoopsBaselineReconcilerWorker.oldest_lane_size(limit)).ceil
    patterns = { subscribed: "sub%", unknown: "unknown%", unsubscribed: "unsub%" }

    runs = 0
    with_stub(LoopsService, :find_contact, ->(email:) { [ live_contact_for(email) ] }) do
      while LoopsFieldBaseline.where(last_reconciled_at: nil).exists? && runs < max_runs
        runs += 1
        pending_classes = patterns.select do |_klass, pattern|
          LoopsFieldBaseline.where("email_normalized LIKE ?", pattern).where(last_reconciled_at: nil).exists?
        end.keys

        summary = travel(runs * LoopsBaselineReconcilerWorker::SCHEDULE_INTERVAL_MINUTES.minutes) { @worker.perform(limit, 24) }

        pending_classes.each do |klass|
          assert_operator summary[:checked_by_class][klass], :>, 0, "run #{runs}: class #{klass} did not advance"
        end
      end
    end

    assert_equal 0, LoopsFieldBaseline.where(last_reconciled_at: nil).count, "all contacts reconciled within #{max_runs} runs"
    assert_operator runs, :<=, max_runs
    # Classes are stable (unknown contacts have no `subscribed` in Loops)
    assert_equal 30, LoopsFieldBaseline.where(field_name: "subscribed", last_sent_value: true).count
  end

  test "window_report summarizes classes and the projected cycle" do
    create_contact("sub@example.com", :subscribed, last_reconciled_at: 2.days.ago)
    create_contact("unknown@example.com", :unknown)
    create_contact("unsub@example.com", :unsubscribed)

    report = LoopsBaselineReconcilerWorker.window_report
    assert_equal 3, report[:total_contacts]
    assert_equal 1, report[:classes][:subscribed][:contacts]
    assert_equal 1, report[:classes][:subscribed][:reconciled]
    assert_equal 0, report[:classes][:unknown][:reconciled]
    assert_equal 1, report[:classes][:unsubscribed][:contacts]
    assert_equal 28, report[:oldest_lane_size]
    assert report[:within_window]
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

    # Live mailing lists recorded, including the one the contact left in Loops
    assert LoopsListSubscription.exists?(email_normalized: email, list_id: "list_abc")
    assert LoopsListSubscription.exists?(email_normalized: email, list_id: "list_off")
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
