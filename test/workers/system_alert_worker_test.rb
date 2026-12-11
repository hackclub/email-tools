require "test_helper"
require "minitest/mock"

class SystemAlertWorkerTest < ActiveSupport::TestCase
  setup do
    REDIS_FOR_RATE_LIMITING.del(SystemAlertWorker::LOCK_KEY)
  end

  teardown do
    REDIS_FOR_RATE_LIMITING.del(SystemAlertWorker::LOCK_KEY)
  end

  test "runs one alert check per lock window" do
    runs = 0
    SystemAlerts.stub(:run, -> { runs += 1 }) do
      SystemAlertWorker.new.perform
      SystemAlertWorker.new.perform
    end
    assert_equal 1, runs
  end

  test "is scheduled every minute on the scheduler queue" do
    schedule = YAML.load_file(Rails.root.join("config", "sidekiq.yml"))[:schedule]
    entry = schedule.fetch("system_alerts")
    assert_equal "SystemAlertWorker", entry["class"]
    assert_equal "scheduler", entry["queue"]
    assert_equal [ "1m" ], entry["every"]
    assert_equal "scheduler", SystemAlertWorker.get_sidekiq_options["queue"].to_s
  end

  test "the dispatcher records a heartbeat each run" do
    # A private store: the real key is shared with dispatcher tests running in parallel.
    redis = Class.new do
      def initialize = @h = {}
      def set(key, value) = @h[key] = value
      def get(key) = @h[key]
    end.new
    at =Time.utc(2026, 12, 10, 12, 0, 0)
    LoopsDispatchWorker.record_heartbeat!(redis: redis, now: at)
    assert_in_delta at.to_f, LoopsDispatchWorker.last_heartbeat_at(redis: redis), 0.001
  end
end
