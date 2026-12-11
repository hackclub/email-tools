require "test_helper"
require "securerandom"
require "minitest/mock"

class SystemAlertsTest < ActiveSupport::TestCase
  # Records deliveries instead of sending email.
  class FakeNotifier
    attr_reader :sent
    attr_accessor :succeed, :configured

    def initialize
      @sent = []
      @succeed = true
      @configured = true
    end

    def configured? = configured

    def deliver(subject:, body:)
      @sent << { subject: subject, body: body }
      succeed
    end
  end

  class FakeDeadSet
    attr_accessor :jobs, :latest

    def initialize(jobs: [], latest: nil)
      @jobs = jobs
      @latest = latest
    end

    def latest_score = latest

    def since(score) = jobs.select { |j| j[:score] > score }
  end

  setup do
    @redis = REDIS_FOR_RATE_LIMITING
    @prefix = "test:alerts:#{SecureRandom.hex(6)}"
    @notifier = FakeNotifier.new
    @dead_set = FakeDeadSet.new(latest: 1_000.0)
    @t0 = Time.utc(2026, 12, 10, 12, 0, 0)
    @heartbeat_at = @t0.to_f
  end

  teardown do
    keys = @redis.keys("#{@prefix}:*")
    @redis.del(*keys) if keys.any?
  end

  def healthy_snapshot
    {
      "queues" => [ { "name" => "default", "size" => 3, "latency_seconds" => 1.2 } ],
      "workers" => { "processes" => 2, "busy_threads" => 1 },
      "retry_size" => 0,
      "dead_size" => 5,
      "dead_added_last_hour" => 0,
      "polling" => { "active_sources" => 100, "stale_sources" => 0, "failing_sources" => 0 },
      "dispatch" => {
        "envelopes_waiting" => 0,
        "oldest_waiting_seconds" => 4.0,
        "delivered_last_hour" => 400,
        "failed_last_hour" => 6,
        "permanent_failures_last_hour" => 6,
        "transient_failures_last_hour" => 0,
        "failure_ratio_last_hour" => SystemStatus.failure_ratio(400, 6)
      },
      "verdict" => "ok"
    }
  end

  # Top-level overrides use string keys, which Ruby passes as keywords when
  # written without braces, so collect them from **rest.
  def snapshot_with(overrides = {}, dispatch: {}, polling: {}, **rest)
    snap = healthy_snapshot.merge(overrides).merge(rest.transform_keys(&:to_s))
    snap["dispatch"] = snap["dispatch"].merge(dispatch)
    snap["polling"] = snap["polling"].merge(polling)
    snap
  end

  def run_at(time, snap = healthy_snapshot, heartbeat_at: time.to_f)
    SystemAlerts.new(
      redis: @redis, notifier: @notifier, now: time, prefix: @prefix,
      snapshot: snap, dead_set: @dead_set, heartbeat: -> { heartbeat_at }
    ).run
  end

  def evaluate(snap, now: @t0, heartbeat_at: now.to_f)
    SystemAlerts.new(
      redis: @redis, notifier: @notifier, now: now, prefix: @prefix,
      snapshot: snap, dead_set: @dead_set, heartbeat: -> { heartbeat_at }
    ).evaluate(snap)
  end

  def keys_of(alerts) = alerts.map(&:key)

  # --- alert classes ------------------------------------------------------

  test "a healthy system fires nothing and sends nothing" do
    result = run_at(@t0)
    assert_empty result[:firing]
    assert_empty @notifier.sent
  end

  test "the legacy dead set does not alert on the first run" do
    @dead_set.jobs = [ { class: "MassUnsubscribeJob", error_class: "ArgumentError", score: 900.0 } ]
    run_at(@t0)
    assert_empty @notifier.sent
    assert_equal "1000.0", @redis.get("#{@prefix}:dead_watermark")
  end

  test "non-ok verdict fires: degraded is a warning, down is critical" do
    degraded = evaluate(snapshot_with("verdict" => "degraded")).find { |a| a.key == "verdict" }
    assert_equal "warning", degraded.level
    down = evaluate(snapshot_with("verdict" => "down")).find { |a| a.key == "verdict" }
    assert_equal "critical", down.level
    unknown = evaluate({ "verdict" => "unknown", "snapshot_error" => "PG::ConnectionBad" }).find { |a| a.key == "verdict" }
    assert_equal "critical", unknown.level
    assert_match "PG::ConnectionBad", unknown.details.join
  end

  test "queue age fires on job latency or envelope wait" do
    slow_queue = snapshot_with("queues" => [ { "name" => "default", "size" => 50, "latency_seconds" => 400.0 } ])
    assert_includes keys_of(evaluate(slow_queue)), "queue_age"
    assert_equal "warning", evaluate(slow_queue).find { |a| a.key == "queue_age" }.level

    old_envelope = snapshot_with(dispatch: { "oldest_waiting_seconds" => 4_000.0 })
    assert_equal "critical", evaluate(old_envelope).find { |a| a.key == "queue_age" }.level
  end

  test "write failures fire on ratio, transient count, or a burst of permanent failures" do
    ratio = snapshot_with(dispatch: { "failure_ratio_last_hour" => 0.3 })
    assert_equal "warning", evaluate(ratio).find { |a| a.key == "write_failures" }.level

    transient = snapshot_with(dispatch: { "transient_failures_last_hour" => 300 })
    assert_equal "critical", evaluate(transient).find { |a| a.key == "write_failures" }.level

    permanent = snapshot_with(dispatch: { "permanent_failures_last_hour" => SystemAlerts::PERMANENT_FAILURES_WARNING_PER_HOUR })
    assert_includes keys_of(evaluate(permanent)), "write_failures"
  end

  test "a normal trickle of permanent failures does not fire" do
    snap = snapshot_with(dispatch: { "permanent_failures_last_hour" => 3, "failed_last_hour" => 3 })
    refute_includes keys_of(evaluate(snap)), "write_failures"
  end

  test "dispatcher heartbeat fires when the dispatcher has not run for 5 minutes" do
    fresh = evaluate(healthy_snapshot, heartbeat_at: @t0.to_f - 60)
    refute_includes keys_of(fresh), "dispatcher_heartbeat"

    stale = evaluate(healthy_snapshot, heartbeat_at: @t0.to_f - 301)
    alert = stale.find { |a| a.key == "dispatcher_heartbeat" }
    assert_equal "critical", alert.level
  end

  test "a missing heartbeat only fires after the stale window" do
    refute_includes keys_of(evaluate(healthy_snapshot, now: @t0, heartbeat_at: nil)), "dispatcher_heartbeat"
    later = @t0 + SystemAlerts::DISPATCHER_HEARTBEAT_STALE_SECONDS + 1
    assert_includes keys_of(evaluate(healthy_snapshot, now: later, heartbeat_at: nil)), "dispatcher_heartbeat"
  end

  test "stale sources fire; more than half stale is critical" do
    some = snapshot_with(polling: { "stale_sources" => 2 })
    assert_equal "warning", evaluate(some).find { |a| a.key == "stale_sources" }.level
    most = snapshot_with(polling: { "stale_sources" => 60 })
    assert_equal "critical", evaluate(most).find { |a| a.key == "stale_sources" }.level
  end

  test "retry set growth fires as an error spike" do
    refute_includes keys_of(evaluate(snapshot_with("retry_size" => 3))), "retries"
    assert_equal "warning", evaluate(snapshot_with("retry_size" => 30)).find { |a| a.key == "retries" }.level
    assert_equal "critical", evaluate(snapshot_with("retry_size" => 300)).find { |a| a.key == "retries" }.level
  end

  # --- dead jobs ------------------------------------------------------------

  test "each new dead job is reported once, with class and error class only" do
    run_at(@t0) # sets the watermark at 1000
    @dead_set.jobs = [
      { class: "MassUnsubscribeJob", error_class: "ArgumentError", score: 900.0 },
      { class: "SyncSourcePollWorker", error_class: "RuntimeError", score: 1_001.0 },
      { class: "SyncSourcePollWorker", error_class: "RuntimeError", score: 1_002.0 }
    ]

    run_at(@t0 + 60)
    assert_equal 1, @notifier.sent.size
    body = @notifier.sent.last[:body]
    assert_match "2 job(s) died", body
    assert_match "2 x SyncSourcePollWorker (RuntimeError)", body
    refute_match "MassUnsubscribeJob", body
    assert_equal "1002.0", @redis.get("#{@prefix}:dead_watermark")

    run_at(@t0 + 120)
    assert_equal 1, @notifier.sent.size, "the same dead jobs must not alert twice"
  end

  test "dead jobs are retried on the next run when delivery fails" do
    run_at(@t0)
    @dead_set.jobs = [ { class: "SyncSourcePollWorker", error_class: "RuntimeError", score: 1_001.0 } ]
    @notifier.succeed = false
    run_at(@t0 + 60)
    assert_equal "1000.0", @redis.get("#{@prefix}:dead_watermark")

    @notifier.succeed = true
    run_at(@t0 + 120)
    assert_equal 2, @notifier.sent.size
    assert_equal "1001.0", @redis.get("#{@prefix}:dead_watermark")
  end

  # --- deduplication --------------------------------------------------------

  test "a firing alert emails once, then reminds after the cooldown" do
    down = snapshot_with("verdict" => "degraded")
    run_at(@t0, down)
    assert_equal 1, @notifier.sent.size
    assert_match "[email-tools] WARNING: Status page verdict is not ok", @notifier.sent.last[:subject]

    run_at(@t0 + 60, down)
    run_at(@t0 + 3_600, down)
    assert_equal 1, @notifier.sent.size

    run_at(@t0 + SystemAlerts.remind_after + 60, down)
    assert_equal 2, @notifier.sent.size
    assert_match "STILL FIRING", @notifier.sent.last[:body]
  end

  test "an alert that gets worse emails again right away" do
    run_at(@t0, snapshot_with("verdict" => "degraded"))
    run_at(@t0 + 60, snapshot_with("verdict" => "down"))
    assert_equal 2, @notifier.sent.size
    assert_match "CRITICAL", @notifier.sent.last[:subject]
    assert_match "WORSE", @notifier.sent.last[:body]
  end

  test "resolved is sent only after the alert stays clear for the resolve window" do
    run_at(@t0, snapshot_with("verdict" => "degraded"))
    run_at(@t0 + 60)
    run_at(@t0 + 60 + SystemAlerts::RESOLVE_AFTER - 1)
    assert_equal 1, @notifier.sent.size

    run_at(@t0 + 60 + SystemAlerts::RESOLVE_AFTER + 1)
    assert_equal 2, @notifier.sent.size
    assert_match "RESOLVED", @notifier.sent.last[:subject]
    assert_empty @redis.hgetall("#{@prefix}:state:verdict")
  end

  test "flapping inside the resolve window sends no extra email" do
    degraded = snapshot_with("verdict" => "degraded")
    run_at(@t0, degraded)
    run_at(@t0 + 60)
    run_at(@t0 + 120, degraded)
    run_at(@t0 + 180)
    run_at(@t0 + 240, degraded)
    assert_equal 1, @notifier.sent.size
  end

  test "several alerts due in the same run go out as one email" do
    snap = snapshot_with({ "verdict" => "down", "retry_size" => 30 }, polling: { "stale_sources" => 5 })
    run_at(@t0, snap)
    assert_equal 1, @notifier.sent.size
    body = @notifier.sent.last[:body]
    %w[verdict stale_sources retries].each { |key| assert_match "(#{key})", body }
  end

  test "a failed delivery is retried on the next run" do
    @notifier.succeed = false
    run_at(@t0, snapshot_with("verdict" => "down"))
    @notifier.succeed = true
    run_at(@t0 + 60, snapshot_with("verdict" => "down"))
    assert_equal 2, @notifier.sent.size
    run_at(@t0 + 120, snapshot_with("verdict" => "down"))
    assert_equal 2, @notifier.sent.size
  end

  test "an alert that clears before anyone was told is forgotten silently" do
    @notifier.succeed = false
    run_at(@t0, snapshot_with("verdict" => "down"))
    @notifier.succeed = true
    run_at(@t0 + 60)
    run_at(@t0 + 60 + SystemAlerts::RESOLVE_AFTER + 1)
    assert_equal 1, @notifier.sent.size, "only the failed attempt; no orphan RESOLVED email"
  end

  test "no more than the hourly cap of emails go out" do
    SystemAlerts::MAX_EMAILS_PER_HOUR.times do |i|
      @redis.incr("#{@prefix}:sent_count:#{@t0.utc.strftime('%Y%m%d%H')}")
    end
    result = run_at(@t0, snapshot_with("verdict" => "down"))
    refute result[:sent]
    assert_empty @notifier.sent
  end

  test "unconfigured alerting sends nothing but still tracks firing state" do
    @notifier.configured = false
    run_at(@t0, snapshot_with("verdict" => "down"))
    assert_empty @notifier.sent
    assert_equal [ "verdict" ], SystemAlerts.public_summary(redis: @redis, prefix: @prefix)["firing"]
  end

  # --- privacy and output -------------------------------------------------

  test "alert emails carry only aggregate numbers" do
    snap = snapshot_with({ "verdict" => "down", "retry_size" => 30 },
                         dispatch: { "failure_ratio_last_hour" => 0.7 }, polling: { "stale_sources" => 3 })
    run_at(@t0, snap)
    text = @notifier.sent.map { |m| m[:subject] + m[:body] }.join
    refute_match(/@/, text.gsub("[email-tools]", ""))
    assert_match SystemAlerts.dashboard_url, text
    assert_match "Now: Sidekiq processes 2, oldest queued job 1s", text
  end

  test "public summary reports last check and firing classes" do
    run_at(@t0, snapshot_with("verdict" => "down"))
    summary = SystemAlerts.public_summary(redis: @redis, prefix: @prefix)
    assert_equal @t0.iso8601, summary["last_check_at"]
    assert_equal @t0.iso8601, summary["last_sent_at"]
    assert_equal [ "verdict" ], summary["firing"]
    assert_includes [ true, false ], summary["configured"]
  end

  test "test_fire sends one clearly marked TEST email per alert class" do
    results = SystemAlerts.test_fire!(notifier: @notifier, now: @t0)
    expected = SystemAlerts::ALERT_KEYS + [ "watchdog" ]
    assert_equal expected.sort, results.keys.sort
    assert results.values.all?
    assert_equal expected.size, @notifier.sent.size
    @notifier.sent.each do |mail|
      assert_match "[email-tools] TEST", mail[:subject]
      assert_match "THIS IS A TEST ALERT", mail[:body]
    end
  end

  # --- the real dead-set reader --------------------------------------------

  # Sidekiq's Redis connection can answer WITHSCORES flat (RESP2) or as pairs
  # (RESP3); the reader must handle both.
  class FakeConn
    def initialize(reply) = @reply = reply
    def call(*) = @reply
  end

  def with_dead_reply(reply, &block)
    conn = FakeConn.new(reply)
    Sidekiq.stub(:redis, ->(&blk) { blk.call(conn) }, &block)
  end

  test "dead set reader returns class, error class and score, never arguments" do
    job = { "class" => "MassUnsubscribeJob", "args" => [ "person@example.com", [] ],
            "error_class" => "ArgumentError", "error_message" => "person@example.com broke" }
    wrapped = { "class" => "Sidekiq::ActiveJob::Wrapper", "wrapped" => "SomeJob", "error_class" => "KeyError" }

    [
      [ JSON.generate(job), "1001.5", JSON.generate(wrapped), "1002" ],        # RESP2
      [ [ JSON.generate(job), 1001.5 ], [ JSON.generate(wrapped), 1002.0 ] ]   # RESP3
    ].each do |reply|
      jobs = with_dead_reply(reply) { SystemAlerts::DeadSetReader.new.since(1000.0) }
      assert_equal [
        { class: "MassUnsubscribeJob", error_class: "ArgumentError", score: 1001.5 },
        { class: "SomeJob", error_class: "KeyError", score: 1002.0 }
      ], jobs
      refute_match "example.com", jobs.inspect
    end
  end

  test "dead set reader finds the latest score, or nil when empty" do
    assert_equal 1002.0, with_dead_reply([ "{}", "1002" ]) { SystemAlerts::DeadSetReader.new.latest_score }
    assert_equal 1002.0, with_dead_reply([ [ "{}", 1002.0 ] ]) { SystemAlerts::DeadSetReader.new.latest_score }
    assert_nil with_dead_reply([]) { SystemAlerts::DeadSetReader.new.latest_score }
  end

  # docker-compose.production-coolify.yml passes unset optional settings as "".
  test "blank optional settings from compose fall back to defaults" do
    saved = ENV.to_h.slice("ALERT_DASHBOARD_URL", "ALERT_REMIND_AFTER_HOURS", "ALERT_WATCHDOG")
    ENV["ALERT_DASHBOARD_URL"] = ""
    ENV["ALERT_REMIND_AFTER_HOURS"] = ""
    ENV["ALERT_WATCHDOG"] = ""
    assert_equal "https://email-tools.hackclub.com/internal-dashboard", SystemAlerts.dashboard_url
    assert_equal SystemAlerts::DEFAULT_REMIND_AFTER_HOURS.hours, SystemAlerts.remind_after
    AlertNotifier.stub(:configured?, true) { assert AlertWatchdog.enabled? }

    ENV["ALERT_DASHBOARD_URL"] = "https://status.example.org/x"
    ENV["ALERT_REMIND_AFTER_HOURS"] = "3"
    ENV["ALERT_WATCHDOG"] = "0"
    assert_equal "https://status.example.org/x", SystemAlerts.dashboard_url
    assert_equal 3.hours, SystemAlerts.remind_after
    AlertNotifier.stub(:configured?, true) { refute AlertWatchdog.enabled? }
  ensure
    %w[ALERT_DASHBOARD_URL ALERT_REMIND_AFTER_HOURS ALERT_WATCHDOG].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
  end

  test "duration formats seconds, minutes and hours" do
    assert_equal "45s", SystemAlerts.duration(45)
    assert_equal "5m", SystemAlerts.duration(300)
    assert_equal "2.0h", SystemAlerts.duration(7_200)
  end
end
