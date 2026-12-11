# Start the alert watchdog (see AlertWatchdog) in the web server process only:
# it reports when the Sidekiq-side alert check stops running.
Rails.application.config.after_initialize do
  AlertWatchdog.start if defined?(Rails::Server) && !Rails.env.test? && AlertWatchdog.enabled?
end
