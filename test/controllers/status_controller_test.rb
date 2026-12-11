require "test_helper"

class StatusControllerTest < ActionDispatch::IntegrationTest
  def setup
    REDIS_FOR_RATE_LIMITING.del(SystemStatus::CACHE_KEY)
  end

  def teardown
    REDIS_FOR_RATE_LIMITING.del(SystemStatus::CACHE_KEY)
  end

  test "internal dashboard renders without any authentication" do
    get internal_dashboard_path

    assert_response :success
    assert_includes @response.body, "System Status"
    assert_includes @response.body, "Airtable polling"
    assert_includes @response.body, "Loops delivery"
  end

  test "internal dashboard exposes json with aggregate metrics" do
    get internal_dashboard_path(format: :json)

    assert_response :success
    body = JSON.parse(@response.body)
    assert_includes %w[ok degraded down unknown], body["verdict"]
    assert body.key?("queues")
    assert body.key?("polling")
    assert body.key?("dispatch")
  end

  test "snapshot contains only aggregate values, never emails" do
    LoopsOutboxEnvelope.create!(
      email_normalized: "someone-private@example.com",
      payload: { "fields" => {} },
      provenance: { "source" => "test" },
      status: "queued",
      sync_source: SyncSource.create!(source: "airtable", source_id: "appStatusTest", poll_interval_seconds: 30)
    )
    REDIS_FOR_RATE_LIMITING.del(SystemStatus::CACHE_KEY)

    get internal_dashboard_path(format: :json)

    assert_response :success
    refute_includes @response.body, "someone-private@example.com",
      "Status payload must never contain email addresses"
  ensure
    LoopsOutboxEnvelope.where(email_normalized: "someone-private@example.com").destroy_all
    SyncSource.where(source_id: "appStatusTest").destroy_all
  end

  def snapshot_with_eta(eta)
    {
      "verdict" => "ok",
      "generated_at" => "2026-12-11T12:00:00Z",
      "queues" => [],
      "polling" => { "active_sources" => 1, "polled_within_2m" => 1, "stale_sources" => 0, "failing_sources" => 0 },
      "dispatch" => { "envelopes_waiting" => 1_500, "oldest_waiting_seconds" => 30.0, "eta" => eta },
      "workers" => { "processes" => 1, "busy_threads" => 0 },
      "alerting" => {}
    }
  end

  test "internal dashboard shows the estimated time to finish in Loops delivery" do
    eta = SystemStatus.delivery_eta(waiting: 1_500, finished_in_window: 600, created_in_window: 100,
                                    now: Time.utc(2026, 12, 11, 12, 0, 0))

    SystemStatus.stub :snapshot, snapshot_with_eta(eta) do
      get internal_dashboard_path

      assert_response :success
      assert_select "#delivery-eta", text: "~25 min (at 60/min, the pace of the last 10 min)"

      get internal_dashboard_path(format: :json)

      assert_response :success
      json_eta = JSON.parse(@response.body).dig("dispatch", "eta")
      assert_equal "estimating", json_eta["state"]
      assert_equal 1_500, json_eta["eta_seconds"]
      assert_equal "2026-12-11T12:25:00Z", json_eta["estimated_finish_at"]
    end
  end

  test "internal dashboard says caught up when nothing is waiting" do
    eta = SystemStatus.delivery_eta(waiting: 0, finished_in_window: 10, created_in_window: 10, now: Time.current)

    SystemStatus.stub :snapshot, snapshot_with_eta(eta) do
      get internal_dashboard_path
    end

    assert_response :success
    assert_select "#delivery-eta", text: "Caught up (nothing waiting)"
  end

  test "internal dashboard says unknown when delivery has stalled" do
    eta = SystemStatus.delivery_eta(waiting: 40, finished_in_window: 0, created_in_window: 0, now: Time.current)

    SystemStatus.stub :snapshot, snapshot_with_eta(eta) do
      get internal_dashboard_path
    end

    assert_response :success
    assert_select "#delivery-eta", text: "Unknown: nothing finished in the last 10 min"
  end

  test "internal dashboard renders a dash for a cached snapshot without an eta" do
    SystemStatus.stub :snapshot, snapshot_with_eta(nil) do
      get internal_dashboard_path
    end

    assert_response :success
    assert_select "#delivery-eta", text: "–"
  end

  test "internal dashboard shows a real estimate end to end" do
    get internal_dashboard_path

    assert_response :success
    assert_select "#delivery-eta"
  end

  test "verdict degrades when queue latency is high" do
    snapshot = {
      "queues" => [ { "name" => "polling", "size" => 10_000, "latency_seconds" => 600.0 } ],
      "workers" => { "processes" => 2 },
      "polling" => { "active_sources" => 100, "stale_sources" => 0 },
      "dispatch" => { "oldest_waiting_seconds" => 0.0 }
    }
    assert_equal "degraded", SystemStatus.verdict_for(snapshot)
  end

  test "verdict is down when no worker processes are alive" do
    snapshot = {
      "queues" => [],
      "workers" => { "processes" => 0 },
      "polling" => { "active_sources" => 100, "stale_sources" => 0 },
      "dispatch" => { "oldest_waiting_seconds" => 0.0 }
    }
    assert_equal "down", SystemStatus.verdict_for(snapshot)
  end
end
