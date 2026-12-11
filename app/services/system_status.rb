require "sidekiq/api"

# Aggregated, privacy-safe health snapshot for the public status page.
# Everything here is counts and durations — never emails, source names,
# record data, or anything else identifying.
class SystemStatus
  CACHE_KEY = "cache:system_status"
  CACHE_TTL_SECONDS = 15

  # How stale a source's last successful poll may be before it counts
  # against system health (well above the 30s poll interval).
  SOURCE_STALE_AFTER_SECONDS = 600

  QUEUE_LATENCY_DEGRADED_SECONDS = 300
  QUEUE_LATENCY_DOWN_SECONDS = 1800
  ENVELOPE_WAIT_DEGRADED_SECONDS = 900
  ENVELOPE_WAIT_DOWN_SECONDS = 3600

  # Sidekiq dead-set growth (jobs that died in the last hour). The absolute
  # dead_size is NOT used: it carries a long-lived baseline (e.g. 5 old jobs)
  # that says nothing about current health.
  DEAD_GROWTH_DEGRADED_PER_HOUR = 3
  DEAD_GROWTH_DOWN_PER_HOUR = 25

  # Envelopes that hit a transient Loops failure (timeout, 5xx, 429, network)
  # in the last hour and have not since been delivered.
  TRANSIENT_FAILURES_DEGRADED_PER_HOUR = 25
  TRANSIENT_FAILURES_DOWN_PER_HOUR = 250

  # failed / (delivered + failed) over the last hour. Permanent errors
  # (invalid or blocked emails, body too long) happen every day, so a few
  # failures must never alert on their own: the ratio only counts once there
  # is a meaningful sample, and the thresholds sit well above the daily noise.
  FAILURE_RATIO_MIN_SAMPLE = 50
  FAILURE_RATIO_DEGRADED = 0.25
  FAILURE_RATIO_DOWN = 0.6

  # The estimated time to finish the Loops backlog uses the pace of the last
  # 10 minutes, not the last hour: the dispatcher's speed changes quickly
  # (rate limits, retries, deploys) and an hourly average lags behind it.
  ETA_WINDOW_SECONDS = 600

  def self.snapshot
    cached = REDIS_FOR_RATE_LIMITING.get(CACHE_KEY)
    if cached
      parsed = JSON.parse(cached) rescue nil
      return parsed if parsed
    end

    fresh = compute
    REDIS_FOR_RATE_LIMITING.set(CACHE_KEY, JSON.generate(fresh), ex: CACHE_TTL_SECONDS)
    fresh
  rescue => e
    Rails.logger.error("SystemStatus: failed to build snapshot: #{e.class}")
    { "verdict" => "unknown", "generated_at" => Time.current.utc.iso8601 }
  end

  def self.compute
    now = Time.current

    queues = Sidekiq::Queue.all.map do |q|
      { "name" => q.name, "size" => q.size, "latency_seconds" => q.latency.round(1) }
    end
    stats = Sidekiq::Stats.new
    processes = Sidekiq::ProcessSet.new.size

    active_sources = SyncSource.where(deleted_at: nil)
    total_sources = active_sources.count
    polled_2m = active_sources.where("last_successful_poll_at > ?", now - 2.minutes).count
    stale_sources = active_sources.where(
      "last_successful_poll_at IS NULL OR last_successful_poll_at < ?", now - SOURCE_STALE_AFTER_SECONDS.seconds
    ).count
    failing_sources = active_sources.where("consecutive_failures >= 3").count

    queued_envelopes = LoopsOutboxEnvelope.in_flight
    oldest_queued_at = queued_envelopes.minimum(:created_at)
    oldest_queued_age = oldest_queued_at ? (now - oldest_queued_at).round(1) : 0.0

    eta_cutoff = now - ETA_WINDOW_SECONDS.seconds
    delivery_row = LoopsOutboxEnvelope.connection.select_one(<<~SQL)
      SELECT
        count(*) AS delivered_last_hour,
        percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM updated_at - created_at)) AS median_seconds,
        percentile_cont(0.95) WITHIN GROUP (ORDER BY extract(epoch FROM updated_at - created_at)) AS p95_seconds,
        count(*) FILTER (WHERE updated_at > #{LoopsOutboxEnvelope.connection.quote(eta_cutoff)}) AS delivered_in_eta_window
      FROM loops_outbox_envelopes
      WHERE status IN ('sent', 'partially_sent', 'ignored_noop')
        AND updated_at > now() - interval '1 hour'
    SQL

    created_last_hour = LoopsOutboxEnvelope.where("created_at > ?", now - 1.hour).count
    failed_last_hour_scope = LoopsOutboxEnvelope.failed.where("updated_at > ?", now - 1.hour)
    failed_last_hour = failed_last_hour_scope.count
    permanent_failures_last_hour = failed_last_hour_scope.where("error->>'transient' = 'false'").count
    transient_failures_last_hour = LoopsOutboxEnvelope
      .where(status: %w[queued sending failed])
      .where("error->>'transient' = 'true'")
      .where("updated_at > ?", now - 1.hour)
      .count
    retrying_envelopes = queued_envelopes.where("attempt_count > 0").count
    waiting_envelopes = queued_envelopes.count

    eta = delivery_eta(
      waiting: waiting_envelopes,
      finished_in_window: delivery_row["delivered_in_eta_window"].to_i +
        failed_last_hour_scope.where("updated_at > ?", eta_cutoff).count,
      created_in_window: LoopsOutboxEnvelope.where("created_at > ?", eta_cutoff).count,
      now: now
    )

    snapshot = {
      "generated_at" => now.utc.iso8601,
      "queues" => queues,
      "workers" => { "processes" => processes, "busy_threads" => stats.workers_size },
      "retry_size" => stats.retry_size,
      "dead_size" => stats.dead_size,
      "dead_added_last_hour" => dead_added_since(now - 1.hour),
      "polling" => {
        "active_sources" => total_sources,
        "polled_within_2m" => polled_2m,
        "stale_sources" => stale_sources,
        "failing_sources" => failing_sources
      },
      "dispatch" => {
        "envelopes_created_last_hour" => created_last_hour,
        "envelopes_waiting" => waiting_envelopes,
        "oldest_waiting_seconds" => oldest_queued_age,
        "delivered_last_hour" => delivery_row["delivered_last_hour"].to_i,
        "failed_last_hour" => failed_last_hour,
        "permanent_failures_last_hour" => permanent_failures_last_hour,
        "transient_failures_last_hour" => transient_failures_last_hour,
        "retrying" => retrying_envelopes,
        "failure_ratio_last_hour" => failure_ratio(delivery_row["delivered_last_hour"].to_i, failed_last_hour),
        "median_delivery_seconds" => delivery_row["median_seconds"]&.to_f&.round(1),
        "p95_delivery_seconds" => delivery_row["p95_seconds"]&.to_f&.round(1),
        "eta" => eta
      },
      "loops_rate_limited" => {
        "last_hour" => LoopsRateLimitMetrics.last_hour(now: now),
        "last_24h" => LoopsRateLimitMetrics.last_24h(now: now)
      }
    }

    heartbeat = LoopsDispatchWorker.last_heartbeat_at
    snapshot["dispatch"]["heartbeat_age_seconds"] = heartbeat ? (now.to_f - heartbeat).round(1) : nil
    snapshot["alerting"] = SystemAlerts.public_summary

    snapshot["verdict"] = verdict_for(snapshot)
    snapshot
  end

  # Number of Sidekiq jobs moved to the dead set since `since`. Dead-set
  # entries are scored by the epoch seconds at which they died.
  def self.dead_added_since(since)
    Sidekiq.redis { |conn| conn.call("ZCOUNT", "dead", since.to_f.to_s, "+inf") }.to_i
  end

  # Estimated time until everything waiting for Loops has been worked off.
  #
  #   eta_seconds = waiting / (finished in the window / window length)
  #
  # "Finished" means the envelope left the queue: delivered (sent, partially
  # sent, no-op) or failed for good. Both free up the dispatcher, so both
  # count toward the pace. The estimate covers what is waiting now; when new
  # changes arrive faster than envelopes finish, backlog_growing is true and
  # the real finish will be later than the estimate.
  #
  # state:
  #   "caught_up"  - nothing is waiting
  #   "stalled"    - work is waiting but nothing finished in the window, so
  #                  there is no pace to estimate from
  #   "estimating" - eta_seconds and estimated_finish_at are set
  def self.delivery_eta(waiting:, finished_in_window:, created_in_window:, now:, window_seconds: ETA_WINDOW_SECONDS)
    waiting = waiting.to_i
    finished = finished_in_window.to_i
    created = created_in_window.to_i
    per_second = finished.to_f / window_seconds

    eta = {
      "window_seconds" => window_seconds,
      "finished_in_window" => finished,
      "created_in_window" => created,
      "rate_per_minute" => (per_second * 60).round(1),
      "backlog_growing" => waiting.positive? && created > finished,
      "eta_seconds" => nil,
      "estimated_finish_at" => nil
    }

    if waiting.zero?
      eta.merge("state" => "caught_up")
    elsif finished.zero?
      eta.merge("state" => "stalled")
    else
      seconds = (waiting / per_second).ceil
      eta.merge(
        "state" => "estimating",
        "eta_seconds" => seconds,
        "estimated_finish_at" => (now + seconds.seconds).utc.iso8601
      )
    end
  end

  # Returns nil until there is a meaningful sample (see FAILURE_RATIO_MIN_SAMPLE).
  def self.failure_ratio(delivered, failed)
    attempted = delivered.to_i + failed.to_i
    return nil if attempted < FAILURE_RATIO_MIN_SAMPLE

    (failed.to_f / attempted).round(3)
  end

  def self.verdict_for(snapshot)
    worst_latency = snapshot["queues"].map { |q| q["latency_seconds"].to_f }.max || 0.0
    oldest_wait = snapshot.dig("dispatch", "oldest_waiting_seconds").to_f
    total = snapshot.dig("polling", "active_sources").to_i
    stale = snapshot.dig("polling", "stale_sources").to_i
    stale_ratio = total.positive? ? stale.to_f / total : 0.0
    processes = snapshot.dig("workers", "processes").to_i
    dead_growth = snapshot["dead_added_last_hour"].to_i
    transient_failures = snapshot.dig("dispatch", "transient_failures_last_hour").to_i
    ratio = snapshot.dig("dispatch", "failure_ratio_last_hour")

    return "down" if processes.zero?
    return "down" if worst_latency > QUEUE_LATENCY_DOWN_SECONDS
    return "down" if oldest_wait > ENVELOPE_WAIT_DOWN_SECONDS
    return "down" if stale_ratio > 0.5
    return "down" if dead_growth >= DEAD_GROWTH_DOWN_PER_HOUR
    return "down" if transient_failures >= TRANSIENT_FAILURES_DOWN_PER_HOUR
    return "down" if ratio && ratio.to_f > FAILURE_RATIO_DOWN

    return "degraded" if worst_latency > QUEUE_LATENCY_DEGRADED_SECONDS
    return "degraded" if oldest_wait > ENVELOPE_WAIT_DEGRADED_SECONDS
    return "degraded" if stale_ratio > 0.05
    return "degraded" if dead_growth >= DEAD_GROWTH_DEGRADED_PER_HOUR
    return "degraded" if transient_failures >= TRANSIENT_FAILURES_DEGRADED_PER_HOUR
    return "degraded" if ratio && ratio.to_f > FAILURE_RATIO_DEGRADED

    "ok"
  end
end
