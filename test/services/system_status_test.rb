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

  # --- delivery_eta: estimated time to finish the Loops backlog -------------

  test "delivery_eta is caught up when nothing is waiting" do
    now = Time.utc(2026, 12, 11, 12, 0, 0)
    eta = SystemStatus.delivery_eta(waiting: 0, finished_in_window: 300, created_in_window: 300, now: now)

    assert_equal "caught_up", eta["state"]
    assert_nil eta["eta_seconds"]
    assert_nil eta["estimated_finish_at"]
    assert_equal 30.0, eta["rate_per_minute"]
    assert_equal false, eta["backlog_growing"], "Nothing waiting can never be a growing backlog"
  end

  test "delivery_eta is caught up even when nothing has finished" do
    eta = SystemStatus.delivery_eta(waiting: 0, finished_in_window: 0, created_in_window: 0, now: Time.current)
    assert_equal "caught_up", eta["state"]
  end

  test "delivery_eta is stalled when work waits but nothing finished in the window" do
    eta = SystemStatus.delivery_eta(waiting: 1_000, finished_in_window: 0, created_in_window: 5, now: Time.current)

    assert_equal "stalled", eta["state"]
    assert_nil eta["eta_seconds"]
    assert_nil eta["estimated_finish_at"]
    assert_equal 0.0, eta["rate_per_minute"]
    assert_equal true, eta["backlog_growing"]
  end

  test "delivery_eta divides what is waiting by the pace of the window" do
    now = Time.utc(2026, 12, 11, 12, 0, 0)
    # 600 finished in 600s = 1/s; 1,500 waiting = 1,500s
    eta = SystemStatus.delivery_eta(waiting: 1_500, finished_in_window: 600, created_in_window: 100, now: now)

    assert_equal "estimating", eta["state"]
    assert_equal 1_500, eta["eta_seconds"]
    assert_equal "2026-12-11T12:25:00Z", eta["estimated_finish_at"]
    assert_equal 60.0, eta["rate_per_minute"]
    assert_equal 600, eta["window_seconds"]
    assert_equal 600, eta["finished_in_window"]
    assert_equal 100, eta["created_in_window"]
    assert_equal false, eta["backlog_growing"]
  end

  test "delivery_eta rounds partial seconds up" do
    # 7 finished in 600s; 1 waiting = 85.71s -> 86s
    eta = SystemStatus.delivery_eta(waiting: 1, finished_in_window: 7, created_in_window: 0, now: Time.current)
    assert_equal 86, eta["eta_seconds"]
  end

  test "delivery_eta flags a backlog that grows faster than it drains" do
    eta = SystemStatus.delivery_eta(waiting: 5_000, finished_in_window: 300, created_in_window: 900, now: Time.current)

    assert_equal "estimating", eta["state"]
    assert_equal 10_000, eta["eta_seconds"]
    assert_equal true, eta["backlog_growing"]
  end

  test "delivery_eta honours a custom window" do
    eta = SystemStatus.delivery_eta(waiting: 120, finished_in_window: 60, created_in_window: 0,
                                    now: Time.current, window_seconds: 60)
    assert_equal 60.0, eta["rate_per_minute"]
    assert_equal 120, eta["eta_seconds"]
  end

  test "delivery_eta does not change the verdict" do
    snap = with(dispatch: { "eta" => SystemStatus.delivery_eta(waiting: 9_999, finished_in_window: 0,
                                                               created_in_window: 0, now: Time.current) })
    assert_equal "ok", SystemStatus.verdict_for(snap)
  end

  test "compute estimates time to finish from envelopes finished in the last 10 minutes" do
    LoopsOutboxEnvelope.delete_all
    now = Time.current

    # Finished inside the 10-minute window: 4 delivered + 1 failed = 5 in 600s
    create_envelope(status: "sent", updated_at: now - 1.minute)
    create_envelope(status: "sent", updated_at: now - 9.minutes)
    create_envelope(status: "partially_sent", updated_at: now - 2.minutes)
    create_envelope(status: "ignored_noop", updated_at: now - 3.minutes)
    create_envelope(status: "failed", error: { "transient" => false }, updated_at: now - 4.minutes)
    # Finished in the last hour but outside the window: not part of the pace
    create_envelope(status: "sent", updated_at: now - 30.minutes)
    create_envelope(status: "failed", error: { "transient" => false }, updated_at: now - 45.minutes)
    # Waiting: 3 queued + 1 sending
    3.times { create_envelope(status: "queued") }
    create_envelope(status: "sending")

    snapshot = SystemStatus.stub :dead_added_since, 0 do
      SystemStatus.compute
    end

    eta = snapshot.dig("dispatch", "eta")
    assert_equal 4, snapshot.dig("dispatch", "envelopes_waiting")
    assert_equal 5, snapshot.dig("dispatch", "delivered_last_hour")
    assert_equal "estimating", eta["state"]
    assert_equal 5, eta["finished_in_window"]
    assert_equal 0.5, eta["rate_per_minute"]
    # 4 waiting / (5 / 600s) = 480s
    assert_equal 480, eta["eta_seconds"]
    # All 11 envelopes were created just now, inside the window
    assert_equal 11, eta["created_in_window"]
    assert_equal true, eta["backlog_growing"]
    assert_in_delta (now + 480.seconds).to_i, Time.iso8601(eta["estimated_finish_at"]).to_i, 5
  ensure
    LoopsOutboxEnvelope.delete_all
  end

  test "compute reports caught up when no envelopes are waiting" do
    LoopsOutboxEnvelope.delete_all
    create_envelope(status: "sent", updated_at: Time.current - 1.minute)

    snapshot = SystemStatus.stub :dead_added_since, 0 do
      SystemStatus.compute
    end

    assert_equal "caught_up", snapshot.dig("dispatch", "eta", "state")
  ensure
    LoopsOutboxEnvelope.delete_all
  end

  test "compute reports stalled when envelopes wait and none finished recently" do
    LoopsOutboxEnvelope.delete_all
    2.times { create_envelope(status: "queued") }
    create_envelope(status: "sent", updated_at: Time.current - 20.minutes)

    snapshot = SystemStatus.stub :dead_added_since, 0 do
      SystemStatus.compute
    end

    assert_equal "stalled", snapshot.dig("dispatch", "eta", "state")
    assert_nil snapshot.dig("dispatch", "eta", "eta_seconds")
  ensure
    LoopsOutboxEnvelope.delete_all
  end
end
