require "test_helper"

class StatusHelperTest < ActionView::TestCase
  def eta(overrides = {})
    {
      "state" => "estimating",
      "window_seconds" => 600,
      "finished_in_window" => 500,
      "created_in_window" => 10,
      "rate_per_minute" => 50.0,
      "backlog_growing" => false,
      "eta_seconds" => 1500,
      "estimated_finish_at" => "2026-12-11T12:25:00Z"
    }.merge(overrides)
  end

  test "duration under a minute" do
    assert_equal "under a minute", eta_duration_text(0)
    assert_equal "under a minute", eta_duration_text(59)
  end

  test "duration in minutes rounds up" do
    assert_equal "~1 min", eta_duration_text(60)
    assert_equal "~2 min", eta_duration_text(61)
    assert_equal "~59 min", eta_duration_text(59 * 60)
  end

  test "duration in hours and minutes" do
    assert_equal "~1 h", eta_duration_text(3600)
    assert_equal "~1 h 1 min", eta_duration_text(3601)
    assert_equal "~2 h 5 min", eta_duration_text(2 * 3600 + 5 * 60)
    assert_equal "~23 h 59 min", eta_duration_text(23 * 3600 + 59 * 60)
    assert_equal "~1 day", eta_duration_text(24 * 3600 - 1), "Rounds up past 23 h 59 min"
  end

  test "duration in days and hours" do
    assert_equal "~1 day", eta_duration_text(24 * 3600)
    assert_equal "~1 day 1 h", eta_duration_text(24 * 3600 + 60)
    assert_equal "~3 days 4 h", eta_duration_text(3 * 86_400 + 4 * 3600)
    assert_equal "~1,234 days", eta_duration_text(1_234 * 86_400)
  end

  test "caught up when nothing is waiting" do
    assert_equal "Caught up (nothing waiting)",
      delivery_eta_text(eta("state" => "caught_up", "eta_seconds" => nil, "rate_per_minute" => 0.0))
  end

  test "stalled when work waits but nothing finished" do
    assert_equal "Unknown: nothing finished in the last 10 min",
      delivery_eta_text(eta("state" => "stalled", "eta_seconds" => nil, "rate_per_minute" => 0.0))
  end

  test "estimate shows duration, pace and window" do
    assert_equal "~25 min (at 50/min, the pace of the last 10 min)", delivery_eta_text(eta)
  end

  test "estimate formats large and fractional rates" do
    assert_includes delivery_eta_text(eta("rate_per_minute" => 1234.4)), "at 1,234/min"
    assert_includes delivery_eta_text(eta("rate_per_minute" => 0.3)), "at 0.3/min"
  end

  test "estimate warns when the backlog is growing" do
    text = delivery_eta_text(eta("backlog_growing" => true))
    assert_includes text, "~25 min"
    assert_includes text, "New changes are arriving faster than that, so it will take longer."
  end

  test "missing or unknown eta renders a dash" do
    assert_equal "&ndash;", delivery_eta_text(nil)
    assert_equal "&ndash;", delivery_eta_text(eta("state" => "something_new"))
  end
end
