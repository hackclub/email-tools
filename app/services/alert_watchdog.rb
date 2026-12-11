# Watches the watcher. SystemAlerts runs inside Sidekiq, so if every Sidekiq
# process dies (or Redis goes away) nothing would report it. This watchdog runs
# as a thread in the web process instead and emails when the alert check has
# not run for STALE_AFTER, or when Redis can't be reached.
#
# It keeps its dedup state in memory: one email when the problem starts, a
# reminder every SystemAlerts.remind_after, and one when it clears. When Redis
# works it also takes a short Redis lock so several web processes send once.
class AlertWatchdog
  CHECK_EVERY_SECONDS = 60
  STALE_AFTER = 10.minutes
  # Give Sidekiq time to boot and run its first check after a deploy.
  STARTUP_GRACE = 10.minutes
  SEND_LOCK_KEY = "alerts:watchdog:send_lock"

  def self.start
    return if @thread&.alive?

    watchdog = new
    @thread = Thread.new do
      Thread.current.name = "alert-watchdog"
      loop do
        sleep CHECK_EVERY_SECONDS
        Rails.application.executor.wrap { watchdog.check }
      rescue => e
        Rails.logger.error("AlertWatchdog: check failed: #{e.class}")
      end
    end
  end

  def self.enabled?
    ENV["ALERT_WATCHDOG"] != "0" && AlertNotifier.configured?
  end

  def initialize(redis: REDIS_FOR_RATE_LIMITING, notifier: AlertNotifier, started_at: Time.current)
    @redis = redis
    @notifier = notifier
    @started_at = started_at
    @firing_since = nil
    @last_sent_at = nil
  end

  attr_reader :firing_since, :last_sent_at

  def check(now: Time.current)
    problem = detect(now)
    if problem
      @firing_since ||= now
      due = @last_sent_at.nil? || now - @last_sent_at >= SystemAlerts.remind_after
      send_alert(problem, now, reminder: !@last_sent_at.nil?) if due
    elsif @firing_since
      send_resolved(now) if @last_sent_at
      @firing_since = nil
      @last_sent_at = nil
    end
    problem
  end

  private

  attr_reader :redis, :notifier

  # Returns a short description of the problem, or nil when healthy.
  def detect(now)
    return nil if now - @started_at < STARTUP_GRACE

    last_run = begin
      redis.get("#{SystemAlerts::KEY_PREFIX}:last_run_at")
    rescue => e
      return "Redis is unreachable from the web process (#{e.class}). Sidekiq, polling and Loops dispatch all depend on it."
    end

    if last_run.blank?
      "No alert check has ever run. Sidekiq or its scheduler may not be running."
    elsif now.to_f - last_run.to_f > STALE_AFTER.to_f
      "No alert check has run for #{SystemAlerts.duration(now.to_f - last_run.to_f)} " \
        "(it runs every minute). Sidekiq or its scheduler has probably stopped."
    end
  end

  def send_alert(problem, now, reminder:)
    unless acquire_send_lock
      @last_sent_at = now # another web process just sent it
      return
    end

    alert = SystemAlerts::Alert.new(key: "watchdog", level: "critical", details: [ problem ])
    subject, body = SystemAlerts.compose([ { kind: reminder ? "reminder" : "new", alert: alert } ], {}, now: now)
    @last_sent_at = now if notifier.deliver(subject: subject, body: body)
  end

  def send_resolved(now)
    alert = SystemAlerts::Alert.new(key: "watchdog", level: nil, details: [])
    subject, body = SystemAlerts.compose([ { kind: "resolved", alert: alert, since: @firing_since.to_f } ], {}, now: now)
    notifier.deliver(subject: subject, body: body)
  end

  # Best effort: with Redis down, every web process sends its own email.
  def acquire_send_lock
    redis.set(SEND_LOCK_KEY, "1", nx: true, ex: 5 * 60) ? true : false
  rescue
    true
  end
end
