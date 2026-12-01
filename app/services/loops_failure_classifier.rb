# Classifies Loops dispatch errors into transient (retryable with backoff) vs
# permanent (fail immediately without retrying).
#
# Supports both live Ruby exceptions (`classify`) and stored `envelope.error`
# JSONB hashes (`classify_error_hash`) for auditing and dry-run analysis.
class LoopsFailureClassifier
  TRANSIENT_EXCEPTION_CLASSES = [
    "LoopsService::RateLimitError",
    "LoopsService::TimeoutError",
    "LoopsWriteLock::LockTimeoutError",
    "HTTPX::TimeoutError",
    "HTTPX::ConnectionError",
    "Net::OpenTimeout",
    "Net::ReadTimeout",
    "Net::WriteTimeout",
    "Timeout::Error",
    "Errno::ECONNRESET",
    "Errno::ECONNREFUSED",
    "Errno::ETIMEDOUT",
    "Errno::EHOSTUNREACH",
    "Errno::ENETUNREACH",
    "Errno::EPIPE",
    "SocketError",
    "EOFError",
    "OpenSSL::SSL::SSLError"
  ].freeze

  PERMANENT_BODY_TOO_LONG_PATTERN = /longer than allowable|body.*too long/i
  PERMANENT_EMAIL_BLOCKED_PATTERN = /email is blocked/i
  PERMANENT_INVALID_EMAIL_PATTERN = /invalid email/i

  TRANSIENT_TIMEOUT_PATTERN = /timed out|timeout/i
  TRANSIENT_RATE_LIMIT_PATTERN = /rate limit|too many requests|429/i
  TRANSIENT_SERVER_ERROR_PATTERN = /loops api error:\s*5\d\d|\b50[0234]\b/i
  TRANSIENT_NETWORK_PATTERN = /connection reset by peer|ssl_connect|connection refused|broken pipe|end of file reached|eof|socket|getaddrinfo|temporary failure in name resolution|network is unreachable|host is unreachable|closed stream/i

  class << self
    # Classify a live Ruby exception raised during Loops dispatch.
    # Returns `{ transient: Boolean, category: String }`.
    def classify(error)
      return { transient: false, category: "unknown" } if error.nil?

      if error.is_a?(LoopsService::ApiError)
        return classify_api_status(error.status_code, error.message)
      end

      class_name = error.class.name
      message = error.message.to_s

      if transient_exception_class?(error)
        return { transient: true, category: transient_category_for(class_name, message) }
      end

      # LoopsService wraps HTTPX non-HTTP transport errors (e.g. ECONNRESET,
      # SSL_connect, select timeouts) as plain RuntimeError("Loops API error: ...")
      classify_message(class_name, message)
    end

    # Classify a stored `LoopsOutboxEnvelope#error` JSONB hash.
    # Returns `{ transient: Boolean, category: String }`.
    def classify_error_hash(error_hash)
      return { transient: false, category: "unknown" } unless error_hash.is_a?(Hash)

      class_name = (error_hash["class"] || error_hash[:class]).to_s
      message = (error_hash["message"] || error_hash[:message]).to_s
      status_code = extract_status_code(error_hash, message)

      if class_name == "LoopsService::ApiError" && status_code
        return classify_api_status(status_code, message)
      end

      if TRANSIENT_EXCEPTION_CLASSES.include?(class_name)
        return { transient: true, category: transient_category_for(class_name, message) }
      end

      classify_message(class_name, message)
    end

    def transient?(error)
      classify(error)[:transient]
    end

    private

    def transient_exception_class?(error)
      TRANSIENT_EXCEPTION_CLASSES.any? do |name|
        klass = name.safe_constantize
        klass && error.is_a?(klass)
      end
    end

    def classify_api_status(status_code, message)
      code = status_code.to_i
      return { transient: true, category: "rate_limited" } if code == 429
      return { transient: true, category: "timeout" } if code == 408
      return { transient: true, category: "server_error" } if code.between?(500, 599)

      if code.between?(400, 499)
        return { transient: false, category: permanent_api_category(code, message) }
      end

      { transient: false, category: "api_error_#{code}" }
    end

    def permanent_api_category(code, message)
      return "body_too_long" if message.match?(PERMANENT_BODY_TOO_LONG_PATTERN)
      return "email_blocked" if message.match?(PERMANENT_EMAIL_BLOCKED_PATTERN)
      return "invalid_email" if message.match?(PERMANENT_INVALID_EMAIL_PATTERN)

      "client_error_#{code}"
    end

    def transient_category_for(class_name, message)
      return "rate_limited" if class_name == "LoopsService::RateLimitError"
      return "lock_timeout" if class_name == "LoopsWriteLock::LockTimeoutError"
      return "timeout" if class_name.include?("Timeout") || message.match?(TRANSIENT_TIMEOUT_PATTERN)

      "network_error"
    end

    def classify_message(class_name, message)
      return { transient: false, category: "unknown" } if message.blank?

      return { transient: false, category: "body_too_long" } if message.match?(PERMANENT_BODY_TOO_LONG_PATTERN)
      return { transient: false, category: "email_blocked" } if message.match?(PERMANENT_EMAIL_BLOCKED_PATTERN)
      return { transient: false, category: "invalid_email" } if message.match?(PERMANENT_INVALID_EMAIL_PATTERN)

      return { transient: true, category: "rate_limited" } if message.match?(TRANSIENT_RATE_LIMIT_PATTERN)
      return { transient: true, category: "timeout" } if message.match?(TRANSIENT_TIMEOUT_PATTERN)
      return { transient: true, category: "server_error" } if message.match?(TRANSIENT_SERVER_ERROR_PATTERN)
      return { transient: true, category: "network_error" } if message.match?(TRANSIENT_NETWORK_PATTERN)

      return { transient: false, category: "unsuccessful_response" } if message.include?("Loops API update did not succeed")
      return { transient: false, category: "invalid_request" } if %w[ArgumentError JSON::ParserError].include?(class_name)

      { transient: false, category: "unknown" }
    end

    def extract_status_code(error_hash, message)
      code = error_hash["status_code"] || error_hash[:status_code]
      return code.to_i if code.present?

      if (match = message.match(/Loops API error:\s*(\d{3})/))
        return match[1].to_i
      end

      nil
    end
  end
end
