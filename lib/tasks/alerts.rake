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

  desc "Create (or find) the Email Tools alert Loops transactional email and print its ID (DRY_RUN=1 only reads)"
  task create_loops_template: :environment do
    dry_run = ENV["DRY_RUN"].present? && ENV["DRY_RUN"] != "0"
    result = LoopsAlertTemplate.ensure!(dry_run: dry_run)

    case result.status
    when :existing then puts "#{LoopsAlertTemplate::NAME} already exists and is published."
    when :created then puts "Created and published #{LoopsAlertTemplate::NAME}."
    when :finished then puts "Finished and published the existing unpublished #{LoopsAlertTemplate::NAME}."
    when :would_create, :would_finish
      verb = result.status == :would_create ? "create" : "finish and publish"
      puts "DRY RUN: would #{verb} #{LoopsAlertTemplate::NAME} in group #{result.group_id || '(default)'} with:"
      result.message_attributes.each { |k, v| puts "  #{k}: #{v.inspect}" }
    end
    puts "LOOPS_ALERT_TRANSACTIONAL_ID=#{result.id}" if result.id
    puts "Template: #{result.url}" if result.url
  rescue LoopsAlertTemplate::Error => e
    abort "Could not set up #{LoopsAlertTemplate::NAME}: #{e.message}"
  end

  desc "Run one alert check now and print what fired (sends real alerts if due)"
  task check: :environment do
    result = SystemAlerts.run
    puts "firing=#{result[:firing].join(',').presence || 'none'} sent=#{result[:sent]} due=#{result[:due]}"
  end
end
