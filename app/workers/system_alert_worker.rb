# Checks system health every minute and emails an alert when something needs
# a human. See SystemAlerts for the alert classes and deduplication rules.
class SystemAlertWorker
  include Sidekiq::Worker

  # The scheduler queue has the highest weight, so alerts still run when the
  # default or polling queues are backed up (one of the things they report).
  sidekiq_options queue: :scheduler, retry: false

  LOCK_KEY = "alerts:worker_lock"
  LOCK_TTL_SECONDS = 50

  def perform
    # Two Sidekiq processes run the scheduler; only one check per minute.
    return unless REDIS_FOR_RATE_LIMITING.set(LOCK_KEY, Process.pid.to_s, nx: true, ex: LOCK_TTL_SECONDS)

    SystemAlerts.run
  end
end
