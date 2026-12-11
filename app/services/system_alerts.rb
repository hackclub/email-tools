require "sidekiq/api"

# Push alerting for Email Tools. SystemAlertWorker runs #run every minute: it
# reads a fresh SystemStatus snapshot, decides which alert classes are firing,
# and emails the people in ALERT_EMAIL_TO (see AlertNotifier) when something
# needs a human.
#
# Deduplication, so a problem means a handful of emails and not one a minute:
# - An alert class emails when it starts firing, when it gets worse
#   (warning -> critical), and again every ALERT_REMIND_AFTER_HOURS while it
#   keeps firing.
# - It emails "resolved" only after it has stayed clear for RESOLVE_AFTER, so
#   a flapping condition doesn't send a fire/resolve pair every minute.
# - All notifications due in one run go out as a single email, and at most
#   MAX_EMAILS_PER_HOUR emails go out per hour. Anything held back by the cap
#   or by a failed delivery is retried on the next run.
# - New dead jobs are events, not conditions: each one is reported once.
#
# Alerts carry the same aggregate counts as the public status page. They never
# include emails, job arguments, error messages or source names.
class SystemAlerts
  KEY_PREFIX = "alerts"

  # Alert classes, in the order they appear in an email.
  ALERT_KEYS = %w[verdict queue_age write_failures dispatcher_heartbeat dead_jobs stale_sources retries].freeze

  TITLES = {
    "verdict" => "Status page verdict is not ok",
    "queue_age" => "Work is waiting too long in a queue",
    "write_failures" => "Loops writes are failing",
    "dispatcher_heartbeat" => "The Loops dispatcher has stopped running",
    "dead_jobs" => "New Sidekiq jobs died",
    "stale_sources" => "Sync sources have stopped polling",
    "retries" => "Sidekiq retry set is growing (error spike)",
    "watchdog" => "The alert checker itself is not running (Sidekiq or Redis may be down)"
  }.freeze

  LEVELS = { "warning" => 1, "critical" => 2 }.freeze

  RESOLVE_AFTER = 10.minutes
  DEFAULT_REMIND_AFTER_HOURS = 12
  MAX_EMAILS_PER_HOUR = 6

  # LoopsDispatchWorker is scheduled every 10s; 5 minutes without a run means
  # the scheduler or every Sidekiq process has stopped picking it up.
  DISPATCHER_HEARTBEAT_STALE_SECONDS = 300

  # Permanent Loops failures (invalid or blocked email, body too long) arrive
  # at roughly 20 a day. 25 in one hour is a burst worth a look.
  PERMANENT_FAILURES_WARNING_PER_HOUR = 25

  # Sidekiq retry set size. Normally 0.
  RETRIES_WARNING = 25
  RETRIES_CRITICAL = 250

  DEAD_JOBS_LISTED = 20

  Alert = Struct.new(:key, :level, :details, :watermark, keyword_init: true)

  def self.run(**kwargs)
    new(**kwargs).run
  end

  def self.remind_after
    hours = Integer(ENV.fetch("ALERT_REMIND_AFTER_HOURS", DEFAULT_REMIND_AFTER_HOURS).to_s, 10) rescue DEFAULT_REMIND_AFTER_HOURS
    hours = DEFAULT_REMIND_AFTER_HOURS unless hours.positive?
    hours.hours
  end

  def self.dashboard_url
    # Compose passes unset variables through as "", so treat blank as unset.
    ENV["ALERT_DASHBOARD_URL"].presence || "https://email-tools.hackclub.com/internal-dashboard"
  end

  # Privacy-safe alerting summary for the public status page.
  def self.public_summary(redis: REDIS_FOR_RATE_LIMITING, prefix: KEY_PREFIX)
    firing = ALERT_KEYS.select { |key| redis.hget("#{prefix}:state:#{key}", "status") == "firing" }
    {
      "configured" => AlertNotifier.configured?,
      "last_check_at" => iso_or_nil(redis.get("#{prefix}:last_run_at")),
      "last_sent_at" => iso_or_nil(redis.get("#{prefix}:last_sent_at")),
      "firing" => firing
    }
  rescue => e
    Rails.logger.warn("SystemAlerts: could not read alerting summary: #{e.class}")
    { "configured" => AlertNotifier.configured?, "firing" => nil }
  end

  def self.iso_or_nil(epoch)
    epoch.present? ? Time.at(epoch.to_f).utc.iso8601 : nil
  end

  def initialize(redis: REDIS_FOR_RATE_LIMITING, notifier: AlertNotifier, now: Time.current,
                 prefix: KEY_PREFIX, snapshot: nil, dead_set: DeadSetReader.new,
                 heartbeat: nil)
    @redis = redis
    @notifier = notifier
    @now = now
    @prefix = prefix
    @snapshot = snapshot
    @dead_set = dead_set
    @heartbeat = heartbeat || -> { LoopsDispatchWorker.last_heartbeat_at(redis: redis) }
  end

  # Evaluates every alert class and sends what is due. Returns a hash with the
  # firing alerts and whether an email was sent (for logs and tests).
  def run
    redis.set(key("last_run_at"), now.to_f)

    snap = snapshot
    alerts = evaluate(snap)
    firing = alerts.index_by(&:key)

    due = []
    ALERT_KEYS.each do |alert_key|
      next if alert_key == "dead_jobs" # event-style, handled below

      due.concat(transition(alert_key, firing[alert_key]))
    end
    dead_alert = firing["dead_jobs"]
    due << { kind: "new", alert: dead_alert } if dead_alert

    return { firing: firing.keys, sent: false, due: 0 } if due.empty?

    sent = deliver(due, snap)
    if sent
      commit(due)
      advance_dead_watermark(dead_alert) if dead_alert
    end
    { firing: firing.keys, sent: sent, due: due.size }
  end

  # Returns the list of firing Alerts for a snapshot. Public for tests.
  def evaluate(snap)
    [
      verdict_alert(snap),
      queue_age_alert(snap),
      write_failures_alert(snap),
      dispatcher_heartbeat_alert,
      dead_jobs_alert,
      stale_sources_alert(snap),
      retries_alert(snap)
    ].compact
  end

  def self.duration(seconds)
    s = seconds.to_f.round
    return "#{s}s" if s < 120
    return "#{(s / 60.0).round}m" if s < 7200

    "#{(s / 3600.0).round(1)}h"
  end

  # Builds the email subject and body for a list of due notifications.
  def self.compose(due, snap, now: Time.current, test: false)
    active = due.reject { |d| d[:kind] == "resolved" }
    resolved = due.select { |d| d[:kind] == "resolved" }

    worst = active.map { |d| d[:alert].level }.max_by { |l| LEVELS.fetch(l.to_s, 0) }
    head = if active.any?
      "#{worst.to_s.upcase}: #{active.map { |d| TITLES.fetch(d[:alert].key, d[:alert].key) }.join('; ')}"
    else
      "RESOLVED: #{resolved.map { |d| TITLES.fetch(d[:alert].key, d[:alert].key) }.join('; ')}"
    end
    subject = "[email-tools]#{test ? ' TEST' : ''} #{head}"

    lines = []
    lines << "THIS IS A TEST ALERT. Nothing is wrong; it checks that alert email reaches you." << "" if test
    active.each do |d|
      alert = d[:alert]
      label = { "new" => "FIRING", "escalated" => "WORSE", "reminder" => "STILL FIRING" }.fetch(d[:kind], d[:kind].to_s.upcase)
      lines << "#{label} [#{alert.level}] #{TITLES.fetch(alert.key, alert.key)} (#{alert.key})"
      alert.details.each { |line| lines << "  #{line}" }
      lines << ""
    end
    resolved.each do |d|
      since = d[:since].present? ? " (firing since #{Time.at(d[:since].to_f).utc.iso8601})" : ""
      lines << "RESOLVED #{TITLES.fetch(d[:alert].key, d[:alert].key)} (#{d[:alert].key})#{since}"
    end
    lines << "" if resolved.any?

    lines << "Status page verdict: #{snap['verdict'] || 'unknown'}"
    lines << "Now: #{metrics_line(snap)}" if snap["queues"]
    lines << "Status page: #{dashboard_url}"
    lines << "Checked at #{now.utc.iso8601}."
    lines << "Reminders repeat every #{remind_after.in_hours.round}h while an alert keeps firing."
    [ subject, lines.join("\n") ]
  end

  # One line of the headline numbers behind the verdict.
  def self.metrics_line(snap)
    worst = Array(snap["queues"]).map { |q| q["latency_seconds"].to_f }.max || 0.0
    dispatch = snap["dispatch"] || {}
    polling = snap["polling"] || {}
    [
      "Sidekiq processes #{snap.dig('workers', 'processes').to_i}",
      "oldest queued job #{duration(worst)}",
      "oldest Loops write waiting #{duration(dispatch['oldest_waiting_seconds'])}",
      "delivered/failed last hour #{dispatch['delivered_last_hour'].to_i}/#{dispatch['failed_last_hour'].to_i}",
      "stale sources #{polling['stale_sources'].to_i}/#{polling['active_sources'].to_i}",
      "jobs died last hour #{snap['dead_added_last_hour'].to_i}",
      "retry set #{snap['retry_size'].to_i}"
    ].join(", ")
  end

  # Sample alerts used by `bin/rails alerts:test_fire` so every alert class's
  # email can be checked end to end without breaking anything.
  def self.sample_alert(alert_key)
    details = {
      "verdict" => [ "Verdict: degraded (sample)" ],
      "queue_age" => [ "Oldest job waiting: 12m in the default queue (sample)" ],
      "write_failures" => [ "Permanent failures, last hour: 30 (sample)" ],
      "dispatcher_heartbeat" => [ "Last LoopsDispatchWorker run: 7m ago (sample)" ],
      "dead_jobs" => [ "1 job(s) died since the last check (sample):", "  1 x ExampleJob (RuntimeError)" ],
      "stale_sources" => [ "2 of 100 active sync sources have not polled successfully in 10m (sample)" ],
      "retries" => [ "Jobs waiting to retry after an error: 30 (sample)" ],
      "watchdog" => [ "No alert check has run for 15m (sample)" ]
    }.fetch(alert_key)
    Alert.new(key: alert_key, level: "warning", details: details)
  end

  def self.test_fire!(keys = ALERT_KEYS + [ "watchdog" ], notifier: AlertNotifier, now: Time.current)
    keys.map do |alert_key|
      subject, body = compose([ { kind: "new", alert: sample_alert(alert_key) } ], { "verdict" => "test" }, now: now, test: true)
      [ alert_key, notifier.deliver(subject: subject, body: body) ]
    end.to_h
  end

  # Reads the Sidekiq dead set. Only the job class, error class and time of
  # death are read: never arguments or error messages, which can hold emails.
  class DeadSetReader
    def latest_score
      entry = Sidekiq.redis { |conn| conn.call("ZRANGE", "dead", "-1", "-1", "WITHSCORES") }
      score = Array(entry).flatten.last
      score&.to_f
    end

    # Jobs that died after `since` (epoch seconds), oldest first.
    def since(since)
      raw = Sidekiq.redis do |conn|
        conn.call("ZRANGEBYSCORE", "dead", "(#{since}", "+inf", "WITHSCORES", "LIMIT", "0", "500")
      end
      Array(raw).flatten.each_slice(2).map do |payload, score|
        job = JSON.parse(payload) rescue {}
        {
          class: (job["wrapped"] || job["class"] || "unknown").to_s,
          error_class: (job["error_class"] || "unknown").to_s,
          score: score.to_f
        }
      end
    end
  end

  private

  attr_reader :redis, :notifier, :now, :prefix

  def key(*parts)
    ([ prefix ] + parts).join(":")
  end

  def snapshot
    @snapshot ||= SystemStatus.compute
  rescue => e
    Rails.logger.error("SystemAlerts: failed to compute status snapshot: #{e.class}")
    { "verdict" => "unknown", "snapshot_error" => e.class.name }
  end

  # --- alert classes ----------------------------------------------------

  def verdict_alert(snap)
    verdict = snap["verdict"].to_s
    return nil if verdict == "ok"

    level = verdict == "degraded" ? "warning" : "critical"
    details = [ "Verdict: #{verdict.presence || 'missing'}" ]
    details << "The status snapshot itself failed (#{snap['snapshot_error']})." if snap["snapshot_error"]
    Alert.new(key: "verdict", level: level, details: details)
  end

  def queue_age_alert(snap)
    queues = Array(snap["queues"])
    worst = queues.max_by { |q| q["latency_seconds"].to_f }
    worst_latency = worst ? worst["latency_seconds"].to_f : 0.0
    oldest_wait = snap.dig("dispatch", "oldest_waiting_seconds").to_f

    level = if worst_latency > SystemStatus::QUEUE_LATENCY_DOWN_SECONDS || oldest_wait > SystemStatus::ENVELOPE_WAIT_DOWN_SECONDS
      "critical"
    elsif worst_latency > SystemStatus::QUEUE_LATENCY_DEGRADED_SECONDS || oldest_wait > SystemStatus::ENVELOPE_WAIT_DEGRADED_SECONDS
      "warning"
    end
    return nil unless level

    Alert.new(key: "queue_age", level: level, details: [
      "Oldest job waiting: #{duration(worst_latency)} in the #{worst&.dig('name') || '?'} queue " \
        "(warning above #{duration(SystemStatus::QUEUE_LATENCY_DEGRADED_SECONDS)})",
      "Oldest Loops write waiting: #{duration(oldest_wait)} " \
        "(warning above #{duration(SystemStatus::ENVELOPE_WAIT_DEGRADED_SECONDS)})",
      "Loops writes waiting: #{snap.dig('dispatch', 'envelopes_waiting').to_i}"
    ])
  end

  def write_failures_alert(snap)
    dispatch = snap["dispatch"] || {}
    ratio = dispatch["failure_ratio_last_hour"]
    transient = dispatch["transient_failures_last_hour"].to_i
    permanent = dispatch["permanent_failures_last_hour"].to_i

    critical = (ratio && ratio.to_f > SystemStatus::FAILURE_RATIO_DOWN) ||
      transient >= SystemStatus::TRANSIENT_FAILURES_DOWN_PER_HOUR
    warning = (ratio && ratio.to_f > SystemStatus::FAILURE_RATIO_DEGRADED) ||
      transient >= SystemStatus::TRANSIENT_FAILURES_DEGRADED_PER_HOUR ||
      permanent >= PERMANENT_FAILURES_WARNING_PER_HOUR
    return nil unless critical || warning

    Alert.new(key: "write_failures", level: critical ? "critical" : "warning", details: [
      "Failure ratio, last hour: #{ratio.nil? ? 'n/a (small sample)' : "#{(ratio.to_f * 100).round(1)}%"} " \
        "(warning above #{(SystemStatus::FAILURE_RATIO_DEGRADED * 100).round}%)",
      "Delivered / failed, last hour: #{dispatch['delivered_last_hour'].to_i} / #{dispatch['failed_last_hour'].to_i}",
      "Permanent failures, last hour: #{permanent} (warning at #{PERMANENT_FAILURES_WARNING_PER_HOUR})",
      "Transient failures (timeouts, 5xx, 429), last hour: #{transient} " \
        "(warning at #{SystemStatus::TRANSIENT_FAILURES_DEGRADED_PER_HOUR})"
    ])
  end

  def dispatcher_heartbeat_alert
    last = @heartbeat.call
    if last
      redis.del(key("heartbeat_missing_since"))
      age = now.to_f - last.to_f
    else
      # No heartbeat recorded yet (fresh Redis or first deploy with this
      # code): only alert once it has been missing for the stale window.
      redis.set(key("heartbeat_missing_since"), now.to_f, nx: true)
      age = now.to_f - redis.get(key("heartbeat_missing_since")).to_f
    end
    return nil if age <= DISPATCHER_HEARTBEAT_STALE_SECONDS

    Alert.new(key: "dispatcher_heartbeat", level: "critical", details: [
      last ? "Last LoopsDispatchWorker run: #{duration(age)} ago (it runs every 10s)" : "LoopsDispatchWorker has not run for at least #{duration(age)}",
      "Sidekiq processes: #{snapshot.dig('workers', 'processes').inspect}"
    ])
  end

  def dead_jobs_alert
    watermark = redis.get(key("dead_watermark"))
    if watermark.nil?
      # First run: start from the current dead set so the long-lived legacy
      # entries don't alert; only jobs that die from now on do.
      latest = @dead_set.latest_score
      redis.set(key("dead_watermark"), (latest || now.to_f).to_s)
      return nil
    end

    jobs = @dead_set.since(watermark.to_f)
    return nil if jobs.empty?

    by_kind = jobs.map { |j| "#{j[:class]} (#{j[:error_class]})" }.tally
    details = [ "#{jobs.size} job(s) died since the last check:" ]
    by_kind.first(DEAD_JOBS_LISTED).each { |kind, count| details << "  #{count} x #{kind}" }
    details << "Review them in Sidekiq Web (/admin/sidekiq/morgue)."
    Alert.new(key: "dead_jobs", level: "warning", details: details, watermark: jobs.map { |j| j[:score] }.max)
  end

  def stale_sources_alert(snap)
    polling = snap["polling"] || {}
    total = polling["active_sources"].to_i
    stale = polling["stale_sources"].to_i
    return nil unless stale.positive?

    level = total.positive? && stale.to_f / total > 0.5 ? "critical" : "warning"
    Alert.new(key: "stale_sources", level: level, details: [
      "#{stale} of #{total} active sync sources have not polled successfully in " \
        "#{duration(SystemStatus::SOURCE_STALE_AFTER_SECONDS)}",
      "Sources with 3+ consecutive failures: #{polling['failing_sources'].to_i}"
    ])
  end

  def retries_alert(snap)
    size = snap["retry_size"].to_i
    level = if size >= RETRIES_CRITICAL then "critical"
    elsif size >= RETRIES_WARNING then "warning"
    end
    return nil unless level

    Alert.new(key: "retries", level: level, details: [
      "Jobs waiting to retry after an error: #{size} (warning at #{RETRIES_WARNING})"
    ])
  end

  def advance_dead_watermark(alert)
    redis.set(key("dead_watermark"), alert.watermark.to_s) if alert.watermark
  end

  # --- dedup state machine ----------------------------------------------

  def state(alert_key)
    redis.hgetall(key("state", alert_key))
  end

  # Returns the notifications due for one condition-style alert class.
  def transition(alert_key, alert)
    st = state(alert_key)
    firing_before = st["status"] == "firing"

    if alert
      redis.hdel(key("state", alert_key), "clear_since") if st["clear_since"]
      unless firing_before
        redis.hset(key("state", alert_key), "status", "firing", "since", now.to_f.to_s)
        return [ { kind: "new", alert: alert } ]
      end
      return [ { kind: "new", alert: alert } ] if st["last_sent_at"].blank? # previous delivery failed

      if LEVELS.fetch(alert.level, 0) > LEVELS.fetch(st["last_sent_level"].to_s, 0)
        return [ { kind: "escalated", alert: alert } ]
      end
      if now.to_f - st["last_sent_at"].to_f >= self.class.remind_after.to_f
        return [ { kind: "reminder", alert: alert } ]
      end
      return []
    end

    return [] unless firing_before

    if st["last_sent_at"].blank?
      # It fired but nobody was told (delivery failed or capped): just forget it.
      redis.del(key("state", alert_key))
      return []
    end
    if st["clear_since"].blank?
      redis.hset(key("state", alert_key), "clear_since", now.to_f.to_s)
      return []
    end
    return [] if now.to_f - st["clear_since"].to_f < RESOLVE_AFTER.to_f

    [ { kind: "resolved", alert: Alert.new(key: alert_key, level: nil, details: []), since: st["since"] } ]
  end

  def commit(due)
    due.each do |item|
      alert = item[:alert]
      next if alert.key == "dead_jobs"

      if item[:kind] == "resolved"
        redis.del(key("state", alert.key))
      else
        redis.hset(key("state", alert.key), "last_sent_at", now.to_f.to_s, "last_sent_level", alert.level.to_s)
      end
    end
  end

  # --- delivery -----------------------------------------------------------

  def deliver(due, snap)
    unless notifier.configured?
      warn_unconfigured
      return false
    end

    sent_this_hour = redis.get(key("sent_count", hour_bucket))
    if sent_this_hour.to_i >= MAX_EMAILS_PER_HOUR
      Rails.logger.warn("SystemAlerts: hourly email cap (#{MAX_EMAILS_PER_HOUR}) reached; #{due.size} notification(s) deferred")
      return false
    end

    subject, body = self.class.compose(due, snap, now: now)
    ok = notifier.deliver(subject: subject, body: body)
    if ok
      redis.multi do |tx|
        tx.incr(key("sent_count", hour_bucket))
        tx.expire(key("sent_count", hour_bucket), 2 * 3600)
        tx.set(key("last_sent_at"), now.to_f)
      end
      Rails.logger.warn("SystemAlerts: sent alert email: #{subject}")
    end
    ok
  end

  def hour_bucket
    now.utc.strftime("%Y%m%d%H")
  end

  def warn_unconfigured
    return unless redis.set(key("unconfigured_warned"), "1", nx: true, ex: 3600)

    Rails.logger.warn("SystemAlerts: alerts are firing but alert email is not configured " \
                      "(set ALERT_EMAIL_TO and LOOPS_ALERT_TRANSACTIONAL_ID)")
  end

  def duration(seconds)
    self.class.duration(seconds)
  end
end
