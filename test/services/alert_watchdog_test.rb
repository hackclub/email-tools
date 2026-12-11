require "test_helper"

class AlertWatchdogTest < ActiveSupport::TestCase
  # Minimal Redis stand-in so the watchdog can be tested against a broken
  # Redis without touching the shared test Redis keys.
  class FakeRedis
    attr_accessor :values, :broken

    def initialize
      @values = {}
      @broken = false
    end

    def get(key)
      raise Redis::CannotConnectError if broken
      values[key]
    end

    def set(key, value, nx: false, ex: nil)
      raise Redis::CannotConnectError if broken
      return false if nx && values.key?(key)
      values[key] = value
      true
    end
  end

  class FakeNotifier
    attr_reader :sent

    def initialize = @sent = []
    def configured? = true

    def deliver(subject:, body:)
      @sent << { subject: subject, body: body }
      true
    end
  end

  setup do
    @redis = FakeRedis.new
    @notifier = FakeNotifier.new
    @start = Time.utc(2026, 12, 10, 12, 0, 0)
    @watchdog = AlertWatchdog.new(redis: @redis, notifier: @notifier, started_at: @start)
    @after_grace = @start + AlertWatchdog::STARTUP_GRACE + 1
  end

  def last_run!(at)
    @redis.values["alerts:last_run_at"] = at.to_f.to_s
  end

  def release_send_lock!
    @redis.values.delete(AlertWatchdog::SEND_LOCK_KEY)
  end

  test "stays quiet during the startup grace period" do
    assert_nil @watchdog.check(now: @start + 60)
    assert_empty @notifier.sent
  end

  test "stays quiet while the alert check keeps running" do
    last_run!(@after_grace - 60)
    assert_nil @watchdog.check(now: @after_grace)
    assert_empty @notifier.sent
  end

  test "alerts once when the alert check stops, reminds later, and resolves" do
    last_run!(@after_grace - 15.minutes)
    assert_match "No alert check has run", @watchdog.check(now: @after_grace)
    assert_equal 1, @notifier.sent.size
    assert_match "[email-tools] CRITICAL", @notifier.sent.last[:subject]

    @watchdog.check(now: @after_grace + 60)
    assert_equal 1, @notifier.sent.size

    release_send_lock!
    @watchdog.check(now: @after_grace + SystemAlerts.remind_after + 60)
    assert_equal 2, @notifier.sent.size

    last_run!(@after_grace + SystemAlerts.remind_after + 100)
    @watchdog.check(now: @after_grace + SystemAlerts.remind_after + 120)
    assert_equal 3, @notifier.sent.size
    assert_match "RESOLVED", @notifier.sent.last[:subject]
  end

  test "alerts when no alert check has ever run" do
    assert_match "No alert check has ever run", @watchdog.check(now: @after_grace)
    assert_equal 1, @notifier.sent.size
  end

  test "alerts when Redis is unreachable" do
    @redis.broken = true
    assert_match "Redis is unreachable", @watchdog.check(now: @after_grace)
    assert_equal 1, @notifier.sent.size
  end

  test "another web process holding the send lock means this one does not send" do
    @redis.values[AlertWatchdog::SEND_LOCK_KEY] = "1"
    @watchdog.check(now: @after_grace)
    assert_empty @notifier.sent
    assert_equal @after_grace, @watchdog.last_sent_at
  end
end
