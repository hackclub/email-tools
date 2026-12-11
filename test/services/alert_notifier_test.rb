require "test_helper"
require "minitest/mock"

class AlertNotifierTest < ActiveSupport::TestCase
  ENV_KEYS = %w[ALERT_EMAIL_TO ALERT_EMAIL_CC LOOPS_ALERT_TRANSACTIONAL_ID].freeze

  setup do
    @saved = ENV_KEYS.to_h { |k| [ k, ENV[k] ] }
    ENV["ALERT_EMAIL_TO"] = "ops-one@example.com, ops-two@example.com"
    ENV["LOOPS_ALERT_TRANSACTIONAL_ID"] = "test_alert_transactional_id"
    ENV.delete("ALERT_EMAIL_CC")
  end

  teardown do
    @saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  test "configured needs recipients and a transactional id" do
    assert AlertNotifier.configured?
    ENV["ALERT_EMAIL_TO"] = " , "
    refute AlertNotifier.configured?
    ENV["ALERT_EMAIL_TO"] = "ops@example.com"
    ENV["LOOPS_ALERT_TRANSACTIONAL_ID"] = ""
    refute AlertNotifier.configured?
  end

  test "sends subject and body to every recipient through Loops" do
    calls = []
    stub = ->(email:, transactional_id:, data_variables:) {
      calls << { email: email, transactional_id: transactional_id, data: data_variables }
      { "success" => true }
    }
    LoopsService.stub(:send_transactional_email, stub) do
      assert AlertNotifier.deliver(subject: "s", body: "b")
    end
    assert_equal %w[ops-one@example.com ops-two@example.com], calls.map { |c| c[:email] }
    assert_equal [ "test_alert_transactional_id" ], calls.map { |c| c[:transactional_id] }.uniq
    assert_equal({ subject: "s", body: "b" }, calls.first[:data])
  end

  test "adds cc only when ALERT_EMAIL_CC is set" do
    sent = []
    LoopsService.stub(:send_transactional_email, ->(data_variables:, **) { sent << data_variables; { "success" => true } }) do
      ENV["ALERT_EMAIL_CC"] = "  "
      AlertNotifier.deliver(subject: "s", body: "b")
      ENV["ALERT_EMAIL_CC"] = "cc@example.com"
      AlertNotifier.deliver(subject: "s", body: "b")
    end
    refute sent.first.key?(:cc)
    assert_equal "cc@example.com", sent.last[:cc]
  end

  test "succeeds when at least one recipient is accepted" do
    responses = [ { "success" => false }, { "success" => true } ]
    LoopsService.stub(:send_transactional_email, ->(**) { responses.shift }) do
      assert AlertNotifier.deliver(subject: "s", body: "b")
    end
  end

  test "returns false and never raises when Loops errors" do
    LoopsService.stub(:send_transactional_email, ->(**) { raise LoopsService::RateLimitError }) do
      refute AlertNotifier.deliver(subject: "s", body: "b")
    end
  end

  test "returns false without sending when not configured" do
    ENV.delete("ALERT_EMAIL_TO")
    called = false
    LoopsService.stub(:send_transactional_email, ->(**) { called = true }) do
      refute AlertNotifier.deliver(subject: "s", body: "b")
    end
    refute called
  end

  test "falls back to a direct request when Redis (the rate limiter) is down" do
    direct = []
    LoopsService.stub(:send_transactional_email, ->(**) { raise Redis::CannotConnectError }) do
      AlertNotifier.stub(:send_without_rate_limiter, ->(to, data) { direct << to; { "success" => true } }) do
        assert AlertNotifier.deliver(subject: "s", body: "b")
      end
    end
    assert_equal %w[ops-one@example.com ops-two@example.com], direct
  end

  test "truncates very long bodies" do
    sent = nil
    LoopsService.stub(:send_transactional_email, ->(data_variables:, **) { sent = data_variables; { "success" => true } }) do
      AlertNotifier.deliver(subject: "s", body: "x" * 20_000)
    end
    assert_equal AlertNotifier::MAX_BODY_CHARS, sent[:body].length
  end
end
