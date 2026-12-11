namespace :alerts do
  desc "Send one TEST alert email per alert class (ALERTS=verdict,dead_jobs to pick some)"
  task test_fire: :environment do
    keys = ENV["ALERTS"].to_s.split(",").map(&:strip).reject(&:empty?)
    keys = SystemAlerts::ALERT_KEYS + [ "watchdog" ] if keys.empty?
    unknown = keys - SystemAlerts::TITLES.keys
    abort "Unknown alert class(es): #{unknown.join(', ')}" if unknown.any?
    abort "Alert email is not configured: set ALERT_EMAIL_TO and LOOPS_ALERT_TRANSACTIONAL_ID" unless AlertNotifier.configured?

    results = SystemAlerts.test_fire!(keys)
    results.each { |key, ok| puts "#{key}: #{ok ? 'sent' : 'FAILED'}" }
    abort "Some test alerts failed" unless results.values.all?
  end

  desc "Run one alert check now and print what fired (sends real alerts if due)"
  task check: :environment do
    result = SystemAlerts.run
    puts "firing=#{result[:firing].join(',').presence || 'none'} sent=#{result[:sent]} due=#{result[:due]}"
  end
end
