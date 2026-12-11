require "test_helper"
require "minitest/mock"

class SystemStatusTest < ActiveSupport::TestCase
  # A snapshot shaped like SystemStatus.compute output for a healthy system,
  # including the long-lived baseline of 5 dead jobs and a normal trickle of
  # permanent failures (invalid / blocked emails).
  def healthy_snapshot
    {
      "queues" => [ { "name" => "default", "size" => 3, "latency_seconds" => 1.2 } ],
      "workers" => { "processes" => 2, "busy_threads" => 1 },
      "retry_size" => 0,
      "dead_size" => 5,
      "dead_added_last_hour" => 0,
      "polling" => { "active_sources" => 100, "stale_sources" => 0 },
      "dispatch" => {
        "oldest_waiting_seconds" => 4.0,
        "delivered_last_hour" => 400,
        "failed_last_hour" => 6,
        "permanent_failures_last_hour" => 6,
        "transient_failures_last_hour" => 0,
        "retrying" => 0,
        "failure_ratio_last_hour" => SystemStatus.failure_ratio(400, 6)
      },
      "loops_rate_limited" => { "last_hour" => 0, "last_24h" => 0 }
    }
  end

  # Override dispatch metrics only
  def with(dispatch: {})
    snap = healthy_snapshot
    snap["dispatch"] = snap["dispatch"].merge(dispatch)
    snap
  end

  # Override top-level metrics (string keys can't be passed as Ruby keywords)
  def with_top(overrides)
    healthy_snapshot.merge(overrides)
  end

  # --- verdict_for: healthy baseline -----------------------------------

  test "healthy snapshot is ok" do
    assert_equal "ok", SystemStatus.verdict_for(healthy_snapshot)
  end

  test "baseline dead_size of 5 with no dead-set growth does not alert" do
    assert_equal "ok", SystemStatus.verdict_for(with_top("dead_size" => 5, "dead_added_last_hour" => 0))
  end

  test "large historical dead_size alone does not alert" do
    assert_equal "ok", SystemStatus.verdict_for(with_top("dead_size" => 5_000, "dead_added_last_hour" => 0))
  end

  test "a handful of daily permanent failures does not alert" do
    snap = with(dispatch: {
      "failed_last_hour" => 3,
      "permanent_failures_last_hour" => 3,
      "failure_ratio_last_hour" => SystemStatus.failure_ratio(40, 3)
    })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "failures on a tiny sample do not alert even at 100 percent" do
    ratio = SystemStatus.failure_ratio(0, 5)
    assert_nil ratio
    snap = with(dispatch: { "delivered_last_hour" => 0, "failed_last_hour" => 5,
                            "permanent_failures_last_hour" => 5, "failure_ratio_last_hour" => ratio })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "older snapshots without the new keys still evaluate" do
    snapshot = {
      "queues" => [],
      "workers" => { "processes" => 1 },
      "polling" => { "active_sources" => 0, "stale_sources" => 0 },
      "dispatch" => { "oldest_waiting_seconds" => 0.0 }
    }
    assert_equal "ok", SystemStatus.verdict_for(snapshot)
  end

  # --- dead-set growth ---------------------------------------------------

  test "dead-set growth just below degraded threshold is ok" do
    snap = with_top("dead_added_last_hour" => SystemStatus::DEAD_GROWTH_DEGRADED_PER_HOUR - 1)
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "dead-set growth at degraded threshold is degraded" do
    snap = with_top("dead_added_last_hour" => SystemStatus::DEAD_GROWTH_DEGRADED_PER_HOUR)
    assert_equal "degraded", SystemStatus.verdict_for(snap)
  end

  test "dead-set growth at down threshold is down" do
    snap = with_top("dead_added_last_hour" => SystemStatus::DEAD_GROWTH_DOWN_PER_HOUR)
    assert_equal "down", SystemStatus.verdict_for(snap)
  end

  # --- transient failures -------------------------------------------------

  test "transient failures below degraded threshold are ok" do
    snap = with(dispatch: { "transient_failures_last_hour" => SystemStatus::TRANSIENT_FAILURES_DEGRADED_PER_HOUR - 1 })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "transient failures at degraded threshold are degraded" do
    snap = with(dispatch: { "transient_failures_last_hour" => SystemStatus::TRANSIENT_FAILURES_DEGRADED_PER_HOUR })
    assert_equal "degraded", SystemStatus.verdict_for(snap)
  end

  test "transient failures at down threshold are down" do
    snap = with(dispatch: { "transient_failures_last_hour" => SystemStatus::TRANSIENT_FAILURES_DOWN_PER_HOUR })
    assert_equal "down", SystemStatus.verdict_for(snap)
  end

  test "permanent failures do not count as transient failures" do
    snap = with(dispatch: { "permanent_failures_last_hour" => 200, "transient_failures_last_hour" => 0,
                            "failed_last_hour" => 200, "delivered_last_hour" => 5_000,
                            "failure_ratio_last_hour" => SystemStatus.failure_ratio(5_000, 200) })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  # --- failure ratio -------------------------------------------------------

  test "failure_ratio is nil below the minimum sample and rounded above it" do
    assert_nil SystemStatus.failure_ratio(SystemStatus::FAILURE_RATIO_MIN_SAMPLE - 2, 1)
    assert_equal 0.5, SystemStatus.failure_ratio(50, 50)
    assert_equal 0.333, SystemStatus.failure_ratio(100, 50)
    assert_equal 0.0, SystemStatus.failure_ratio(100, 0)
  end

  test "failure ratio at the degraded threshold is still ok" do
    snap = with(dispatch: { "failure_ratio_last_hour" => SystemStatus::FAILURE_RATIO_DEGRADED })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "failure ratio above the degraded threshold is degraded" do
    snap = with(dispatch: { "delivered_last_hour" => 70, "failed_last_hour" => 30,
                            "failure_ratio_last_hour" => SystemStatus.failure_ratio(70, 30) })
    assert_equal "degraded", SystemStatus.verdict_for(snap)
  end

  test "failure ratio above the down threshold is down" do
    snap = with(dispatch: { "delivered_last_hour" => 20, "failed_last_hour" => 80,
                            "failure_ratio_last_hour" => SystemStatus.failure_ratio(20, 80) })
    assert_equal "down", SystemStatus.verdict_for(snap)
  end

  test "429 counts are informational and do not change the verdict" do
    snap = with_top("loops_rate_limited" => { "last_hour" => 1_000, "last_24h" => 10_000 })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  # --- dead_added_since ---------------------------------------------------

  test "dead_added_since counts dead-set entries scored after the cutoff" do
    since = Time.utc(2026, 12, 1, 4, 0, 0)
    calls = []
    fake_conn = Object.new
    fake_conn.define_singleton_method(:call) { |*args| calls << args; 7 }

    result = Sidekiq.stub :redis, ->(&blk) { blk.call(fake_conn) } do
      SystemStatus.dead_added_since(since)
    end

    assert_equal 7, result
    assert_equal [ [ "ZCOUNT", "dead", since.to_f.to_s, "+inf" ] ], calls
  end

  # --- compute: integration with Part 2 failure classification ---------------

  def create_envelope(status:, error: {}, attempt_count: 0, updated_at: Time.current, next_attempt_at: nil)
    env = LoopsOutboxEnvelope.create!(
      email_normalized: "status-#{SecureRandom.hex(4)}@example.com",
      payload: { "x" => { "value" => 1 } },
      provenance: { "source" => "system_status_test" },
      status: status,
      error: error,
      attempt_count: attempt_count,
      next_attempt_at: next_attempt_at
    )
    env.update_columns(updated_at: updated_at)
    env
  end

  test "compute separates permanent and transient failures and exposes 429 counts" do
    LoopsOutboxEnvelope.delete_all
    now = Time.current
    permanent_error = { "category" => "invalid_email", "transient" => false }
    transient_error = { "category" => "timeout", "transient" => true }

    3.times { create_envelope(status: "failed", error: permanent_error, attempt_count: 1) }
    create_envelope(status: "failed", error: transient_error.merge("exhausted" => true), attempt_count: 6)
    2.times { create_envelope(status: "queued", error: transient_error, attempt_count: 2, next_attempt_at: now + 5.minutes) }
    # In-flight sending envelope also counts as waiting
    create_envelope(status: "sending", error: {}, attempt_count: 0)
    # Recovered after a transient error: not a current failure
    create_envelope(status: "sent", error: transient_error, attempt_count: 1)
    # Old failures outside the 1h window
    create_envelope(status: "failed", error: permanent_error, updated_at: now - 2.hours)
    create_envelope(status: "queued", error: transient_error, attempt_count: 1, updated_at: now - 3.hours)

    snapshot = LoopsRateLimitMetrics.stub :last_hour, 4 do
      LoopsRateLimitMetrics.stub :last_24h, 42 do
        SystemStatus.stub :dead_added_since, 1 do
          SystemStatus.compute
        end
      end
    end

    dispatch = snapshot["dispatch"]
    assert_equal 4, dispatch["envelopes_waiting"]
    assert_equal 4, dispatch["failed_last_hour"]
    assert_equal 3, dispatch["permanent_failures_last_hour"]
    assert_equal 3, dispatch["transient_failures_last_hour"]
    assert_equal 3, dispatch["retrying"]
    assert_nil dispatch["failure_ratio_last_hour"], "Tiny sample must not produce a ratio"
    assert_equal 1, snapshot["dead_added_last_hour"]
    assert_equal({ "last_hour" => 4, "last_24h" => 42 }, snapshot["loops_rate_limited"])
    refute_includes JSON.generate(snapshot), "@example.com"
  ensure
    LoopsOutboxEnvelope.delete_all
  end

  test "compute reads 429 counts from the hourly Redis buckets" do
    now = Time.utc(2002, 3, 4, 12, 0, 0) # unique hour so parallel tests cannot collide
    keys = (0..25).map { |i| LoopsRateLimitMetrics.bucket_key(now - i.hours) }
    REDIS_FOR_RATE_LIMITING.del(*keys)

    travel_to now do
      2.times { LoopsRateLimitMetrics.record_429! }
      LoopsRateLimitMetrics.record_429!(now: now - 3.hours)

      snapshot = SystemStatus.stub :dead_added_since, 0 do
        SystemStatus.compute
      end

      assert_equal 2, snapshot.dig("loops_rate_limited", "last_hour")
      assert_equal 3, snapshot.dig("loops_rate_limited", "last_24h")
    end
  ensure
    REDIS_FOR_RATE_LIMITING.del(*keys) if keys
  end

  test "compute exposes the dispatcher heartbeat age and the alerting summary" do
    now = Time.current
    summary = { "configured" => true, "last_check_at" => nil, "last_sent_at" => nil, "firing" => [] }
    snapshot = LoopsDispatchWorker.stub :last_heartbeat_at, now.to_f - 12 do
      SystemAlerts.stub :public_summary, summary do
        SystemStatus.stub :dead_added_since, 0 do
          SystemStatus.compute
        end
      end
    end

    assert_in_delta 12, snapshot.dig("dispatch", "heartbeat_age_seconds"), 2
    assert_equal summary, snapshot["alerting"]
  end

  test "compute reports a missing heartbeat as nil" do
    snapshot = LoopsDispatchWorker.stub :last_heartbeat_at, nil do
      SystemStatus.stub :dead_added_since, 0 do
        SystemStatus.compute
      end
    end
    assert_nil snapshot.dig("dispatch", "heartbeat_age_seconds")
  end
end
