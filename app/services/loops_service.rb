require_relative "../lib/email_normalizer"

class LoopsService
  API_URL = "https://app.loops.so/api/v1"

  def self.api_token
    ENV.fetch("LOOPS_API_KEY")
  end

  # Loops allows 10 requests per second per *team*, not per API key
  # (https://loops.so/docs/api-reference/intro). Every Hack Club app with a key
  # from the same Loops team draws on that one budget; see "Loops rate limit" in
  # README.md.
  LOOPS_TEAM_RATE_LIMIT_PER_SECOND = 10
  DEFAULT_RATE_LIMIT_PER_SECOND = LOOPS_TEAM_RATE_LIMIT_PER_SECOND
  RATE_LIMIT_ENV_VAR = "LOOPS_RATE_LIMIT_PER_SECOND"

  # Requests per second Email Tools may send to Loops, from
  # LOOPS_RATE_LIMIT_PER_SECOND. Blank or unset means the default (10). Any
  # other value must be a whole number from 1 to 10; anything else raises
  # ArgumentError so a typo fails the boot instead of silently using the
  # whole team budget.
  def self.rate_limit_per_second(value = ENV[RATE_LIMIT_ENV_VAR])
    return DEFAULT_RATE_LIMIT_PER_SECOND if value.nil? || value.to_s.strip.empty?

    parsed = begin
      Integer(value.to_s.strip, 10)
    rescue ArgumentError, TypeError
      nil
    end

    unless parsed && parsed >= 1 && parsed <= LOOPS_TEAM_RATE_LIMIT_PER_SECOND
      raise ArgumentError,
            "#{RATE_LIMIT_ENV_VAR} must be a whole number from 1 to #{LOOPS_TEAM_RATE_LIMIT_PER_SECOND} " \
            "(Loops' per-team limit), got #{value.to_s.inspect}"
    end

    parsed
  end

  # Get the global rate limiter (lazy initialization). The Redis key is shared
  # by every Email Tools process (web and all Sidekiq workers), so they must all
  # run with the same LOOPS_RATE_LIMIT_PER_SECOND.
  def self.global_rate_limiter
    @global_rate_limiter ||= RateLimiter.new(
      redis: REDIS_FOR_RATE_LIMITING,
      key: "rate:loops:global",
      limit: rate_limit_per_second,
      period: 1.0
    )
  end

  # Get the configured rate limit (requests per second)
  def self.rate_limit_rps
    global_rate_limiter.limit
  end

  class RateLimitError < StandardError
    def initialize(message = "Rate limit exceeded")
      super(message)
    end
  end

  class TimeoutError < StandardError
    def initialize(url, message)
      super("Loops API request timed out: #{url}, #{message}")
    end
  end

  class ApiError < StandardError
    attr_reader :status_code, :response_body

    def initialize(status_code, response_body)
      @status_code = status_code
      @response_body = response_body

      # Try to parse error message from JSON response
      error_message = begin
        error_json = JSON.parse(response_body) rescue nil
        error_json&.dig("message") || "Loops API error: #{status_code}"
      rescue
        "Loops API error: #{status_code}"
      end

      super(error_message)
    end
  end

  class << self
    # Create a new contact
    def create_contact(email:, **kwargs)
      email = EmailNormalizer.normalize(email)
      body = { email: email }.merge(kwargs)
      make_request(:post, "#{API_URL}/contacts/create", body: body)
    end

    # Update or create a contact
    def update_contact(email: nil, userId: nil, **kwargs)
      unless email || userId
        raise ArgumentError, "Either email or userId must be provided"
      end

      body = {}
      body[:email] = EmailNormalizer.normalize(email) if email
      body[:userId] = userId if userId
      body.merge!(kwargs)

      make_request(:put, "#{API_URL}/contacts/update", body: body)
    end

    # Find a contact by email or userId
    def find_contact(email: nil, userId: nil)
      if email && userId
        raise ArgumentError, "Only one of email or userId can be provided"
      end
      unless email || userId
        raise ArgumentError, "Either email or userId must be provided"
      end

      params = {}
      params[:email] = EmailNormalizer.normalize(email) if email
      params[:userId] = userId if userId

      query_string = params.map { |k, v| "#{k}=#{CGI.escape(v.to_s)}" }.join("&")
      url = "#{API_URL}/contacts/find?#{query_string}"

      make_request(:get, url)
    end

    # Create a contact property
    def create_property(name:, type:)
      body = { name: name, type: type }
      make_request(:post, "#{API_URL}/contacts/properties", body: body)
    end

    # List contact properties
    def list_properties(list: nil)
      url = "#{API_URL}/contacts/properties"
      url += "?list=#{CGI.escape(list)}" if list
      make_request(:get, url)
    end

    # List mailing lists
    def list_mailing_lists
      make_request(:get, "#{API_URL}/lists")
    end

    # Send transactional email
    def send_transactional_email(email:, transactional_id:, data_variables: {})
      email = EmailNormalizer.normalize(email)
      body = {
        transactionalId: transactional_id,
        email: email,
        dataVariables: data_variables
      }
      make_request(:post, "#{API_URL}/transactional", body: body)
    end

    # Transactional email templates (Loops content API). Used by
    # LoopsAlertTemplate to set up the Email Tools alert template.

    # One page of transactional emails, newest first. Pass the previous page's
    # pagination.nextCursor to get the next one.
    def list_transactional_emails(cursor: nil, per_page: 50)
      query = { perPage: per_page }
      query[:cursor] = cursor if cursor.present?
      make_request(:get, "#{API_URL}/transactional-emails?#{URI.encode_www_form(query)}")
    end

    def get_transactional_email(transactional_id)
      make_request(:get, "#{API_URL}/transactional-emails/#{path_id(transactional_id)}")
    end

    def create_transactional_email(name:, transactional_group_id: nil)
      body = { name: name }
      body[:transactionalGroupId] = transactional_group_id if transactional_group_id.present?
      make_request(:post, "#{API_URL}/transactional-emails", body: body)
    end

    # Returns the transactional email with a draft email message, creating an
    # empty draft if it has none.
    def ensure_transactional_draft(transactional_id)
      make_request(:post, "#{API_URL}/transactional-emails/#{path_id(transactional_id)}/draft", body: {})
    end

    def publish_transactional_email(transactional_id)
      make_request(:post, "#{API_URL}/transactional-emails/#{path_id(transactional_id)}/publish", body: {})
    end

    def get_email_message(email_message_id)
      make_request(:get, "#{API_URL}/email-messages/#{path_id(email_message_id)}")
    end

    # attributes: subject, fromName, fromEmail, lmx, ... plus expectedRevisionId
    # (the message's current contentRevisionId).
    def update_email_message(email_message_id, attributes)
      make_request(:post, "#{API_URL}/email-messages/#{path_id(email_message_id)}", body: attributes)
    end

    private

    def path_id(id)
      value = id.to_s
      raise ArgumentError, "Loops ID must not be blank" if value.empty?
      raise ArgumentError, "Loops ID has unexpected characters" unless value.match?(/\A[A-Za-z0-9_-]+\z/)

      value
    end

    # Public for testing purposes
    def http_client
      @http_client ||= HTTPX.with(
        headers: {
          "Authorization" => "Bearer #{api_token}",
          "Content-Type" => "application/json"
        }
      )
    end

    # Logs a 429 without the query string (which may carry an email or userId),
    # request body, or headers (which carry the API token).
    def log_rate_limited(method, url, attempt:, max_attempts:)
      path = begin
        URI.parse(url).path
      rescue URI::InvalidURIError
        "unknown"
      end
      Rails.logger.warn(
        "LoopsService: Loops API rate limited (HTTP 429) method=#{method.to_s.upcase} path=#{path} " \
        "attempt=#{attempt}/#{max_attempts}"
      )
    end

    def make_request(method, url, body: nil, max_retries: 5, retry_count: 0)
      # Apply global rate limiting (LOOPS_RATE_LIMIT_PER_SECOND, default 10 req/sec)
      global_rate_limiter.acquire!

      initial_backoff = 0.5

      begin
        client = http_client

        response = if body
          client.send(method, url, json: body)
        else
          client.send(method, url)
        end

        # Check for HTTP errors (but 404/400/etc are still valid responses with status codes)
        # Store error check result to avoid multiple calls
        response_error = response.error
        if response_error && !response_error.is_a?(HTTPX::HTTPError)
          if response_error.message.include?("Timed out")
            raise TimeoutError.new(url, response_error.message)
          end
          raise "Loops API error: #{response_error.message}"
        end

        # Get status code - HTTPX::HTTPError responses still have status codes
        status = response_error.is_a?(HTTPX::HTTPError) ? response_error.response.status : response.status

        # Handle 429 Rate Limit responses with retry
        if status == 429
          new_retry_count = retry_count + 1
          log_rate_limited(method, url, attempt: new_retry_count, max_attempts: max_retries + 1)
          LoopsRateLimitMetrics.record_429!

          if new_retry_count > max_retries
            # Get error body and message
            resp_obj = response_error.is_a?(HTTPX::HTTPError) ? response_error.response : response
            error_body = resp_obj.body.to_s
            begin
              error_json = resp_obj.json rescue nil
              error_msg = error_json&.dig("message") || "Rate limit exceeded"
            rescue
              error_msg = "Rate limit exceeded after #{max_retries} retries"
            end
            raise RateLimitError.new(error_msg)
          end

          # Calculate exponential backoff delay
          backoff_delay = initial_backoff * (2 ** (new_retry_count - 1))

          # Optionally use rate limit headers to determine wait time
          resp_obj = response_error.is_a?(HTTPX::HTTPError) ? response_error.response : response
          headers = resp_obj.headers
          # HTTPX headers can be accessed as hash with string or symbol keys, case-insensitive
          rate_limit_remaining = headers["x-ratelimit-remaining"] ||
                                  headers[:"x-ratelimit-remaining"] ||
                                  headers["X-RateLimit-Remaining"] ||
                                  headers[:"X-RateLimit-Remaining"]
          rate_limit_remaining = rate_limit_remaining.to_i if rate_limit_remaining
          if rate_limit_remaining && rate_limit_remaining == 0
            # If rate limit is exhausted, wait longer
            # Calculate wait time based on rate limit window (1 second)
            backoff_delay = [ backoff_delay, 1.0 ].max
          end

          sleep(backoff_delay)

          # Retry the request
          return make_request(method, url, body: body, max_retries: max_retries, retry_count: new_retry_count)
        end

        # Handle other error status codes
        unless [ 200, 201 ].include?(status)
          resp_obj = response_error.is_a?(HTTPX::HTTPError) ? response_error.response : response
          error_body = resp_obj.body.to_s
          begin
            error_json = resp_obj.json rescue nil
            error_msg = error_json ? error_json.inspect : error_body
          rescue
            error_msg = error_body
          end
          raise ApiError.new(status, error_body)
        end

        # Parse JSON response
        resp_obj = response_error.is_a?(HTTPX::HTTPError) ? response_error.response : response
        return nil if resp_obj.body.to_s.empty?

        begin
          resp_obj.json
        rescue => e
          # If JSON parsing fails, return raw body or empty hash
          resp_obj.body.to_s.empty? ? {} : { "body" => resp_obj.body.to_s }
        end
      rescue RateLimitError, TimeoutError, ApiError
        # Re-raise custom errors
        raise
      rescue => e
        # Wrap unexpected errors
        raise "Loops API error: #{e.message}"
      end
    end
  end
end
