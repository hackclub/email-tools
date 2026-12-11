# Sends operational alert emails through Email Tools' own Loops transactional
# email, the same way Email Tools already sends OTP codes and alt-unsubscribe
# results (all from team@hackclub.com). Don't point it at another team's
# template, such as the shared "generic empty mailer" that sends as a person.
#
# Configuration (all three must be set for alerts to go out):
# - ALERT_EMAIL_TO: who gets alerts, comma-separated emails.
# - LOOPS_ALERT_TRANSACTIONAL_ID: the "Email Tools alert" transactional email
#   (`bin/rails alerts:create_loops_template` makes it; see LoopsAlertTemplate),
#   whose subject and body come from the `subject` and `body` data variables.
# - LOOPS_API_KEY: already required by the app.
# Optional: ALERT_EMAIL_CC is sent as the `cc` data variable only when set
# (the template's `cc` is optional, with a blank fallback).
class AlertNotifier
  TO_ENV = "ALERT_EMAIL_TO"
  CC_ENV = "ALERT_EMAIL_CC"
  TRANSACTIONAL_ID_ENV = "LOOPS_ALERT_TRANSACTIONAL_ID"

  # Loops data variables are limited in size; alerts are short anyway.
  MAX_BODY_CHARS = 8_000

  def self.recipients
    ENV.fetch(TO_ENV, "").split(",").map(&:strip).reject(&:empty?)
  end

  def self.transactional_id
    ENV[TRANSACTIONAL_ID_ENV].to_s.strip.presence
  end

  def self.configured?
    recipients.any? && transactional_id.present? && ENV["LOOPS_API_KEY"].present?
  end

  # Returns true when at least one recipient's send was accepted by Loops.
  # Never raises: alerting must not crash the worker that calls it.
  def self.deliver(subject:, body:)
    unless configured?
      Rails.logger.warn("AlertNotifier: not configured (#{TO_ENV}, #{TRANSACTIONAL_ID_ENV}); alert not sent: #{subject}")
      return false
    end

    data = {
      subject: subject.to_s[0, 200],
      body: body.to_s[0, MAX_BODY_CHARS]
    }
    cc = ENV[CC_ENV].to_s.strip
    data[:cc] = cc if cc.present?

    recipients.map { |to| deliver_one(to, data) }.any?
  end

  def self.deliver_one(to, data)
    response = begin
      LoopsService.send_transactional_email(email: to, transactional_id: transactional_id, data_variables: data)
    rescue Redis::BaseError, RedisClient::Error
      # Redis is down, so the shared Loops rate limiter can't be used. One
      # alert request is negligible against the Loops budget: send directly.
      send_without_rate_limiter(to, data)
    end
    ok = response.is_a?(Hash) && response["success"] == true
    Rails.logger.error("AlertNotifier: Loops did not accept the alert email (#{response.class})") unless ok
    ok
  rescue => e
    Rails.logger.error("AlertNotifier: failed to send alert email: #{e.class}")
    false
  end

  def self.send_without_rate_limiter(to, data)
    response = HTTPX.with(timeout: { request_timeout: 15 }).post(
      "#{LoopsService::API_URL}/transactional",
      headers: { "Authorization" => "Bearer #{ENV.fetch('LOOPS_API_KEY')}" },
      json: { transactionalId: transactional_id, email: EmailNormalizer.normalize(to), dataVariables: data }
    )
    return nil if response.is_a?(HTTPX::ErrorResponse)

    response.json rescue nil
  end
end
