require "test_helper"

class LoopsFailureClassifierTest < ActiveSupport::TestCase
  test "classifies 5xx, 429, and 408 ApiError as transient" do
    assert_equal({ transient: true, category: "server_error" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(500, '{"message":"Internal error"}')))
    assert_equal({ transient: true, category: "server_error" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(502, "Bad Gateway")))
    assert_equal({ transient: true, category: "server_error" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(503, "Service Unavailable")))
    assert_equal({ transient: true, category: "rate_limited" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(429, '{"message":"Rate limit"}')))
    assert_equal({ transient: true, category: "timeout" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(408, "Request Timeout")))
  end

  test "classifies RateLimitError, TimeoutError, LockTimeoutError, and network exceptions as transient" do
    assert_equal({ transient: true, category: "rate_limited" },
      LoopsFailureClassifier.classify(LoopsService::RateLimitError.new("Rate limit exceeded")))
    assert_equal({ transient: true, category: "timeout" },
      LoopsFailureClassifier.classify(LoopsService::TimeoutError.new("https://app.loops.so/api/v1/contacts/update", "Timed out")))
    assert_equal({ transient: true, category: "lock_timeout" },
      LoopsFailureClassifier.classify(LoopsWriteLock::LockTimeoutError.new("Timed out")))
    assert_equal({ transient: true, category: "network_error" },
      LoopsFailureClassifier.classify(Errno::ECONNRESET.new("Connection reset by peer")))
    assert_equal({ transient: true, category: "timeout" },
      LoopsFailureClassifier.classify(Net::ReadTimeout.new("Net::ReadTimeout")))
    assert_equal({ transient: true, category: "network_error" },
      LoopsFailureClassifier.classify(OpenSSL::SSL::SSLError.new("SSL_connect")))
  end

  test "classifies wrapped LoopsService transport RuntimeErrors as transient" do
    assert_equal({ transient: true, category: "network_error" },
      LoopsFailureClassifier.classify(RuntimeError.new("Loops API error: Loops API error: Connection reset by peer")))
    assert_equal({ transient: true, category: "network_error" },
      LoopsFailureClassifier.classify(RuntimeError.new("Loops API error: Loops API error: Connection reset by peer - SSL_connect")))
    assert_equal({ transient: true, category: "timeout" },
      LoopsFailureClassifier.classify(RuntimeError.new("Loops API error: Loops API error: timed out while waiting on select")))
  end

  test "classifies permanent 4xx ApiError cases accurately" do
    assert_equal({ transient: false, category: "body_too_long" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(400, '{"message":"Some body key or value is longer than allowable."}')))
    assert_equal({ transient: false, category: "email_blocked" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(400, '{"message":"Email is blocked"}')))
    assert_equal({ transient: false, category: "invalid_email" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(400, '{"message":"Invalid email address"}')))
    assert_equal({ transient: false, category: "client_error_422" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(422, '{"message":"Unprocessable"}')))
    assert_equal({ transient: false, category: "client_error_401" },
      LoopsFailureClassifier.classify(LoopsService::ApiError.new(401, '{"message":"Unauthorized"}')))
  end

  test "classifies unsuccessful response, ArgumentError, and unknown errors as permanent" do
    assert_equal({ transient: false, category: "unsuccessful_response" },
      LoopsFailureClassifier.classify(StandardError.new("Loops API update did not succeed. Response: {}")))
    assert_equal({ transient: false, category: "invalid_request" },
      LoopsFailureClassifier.classify(ArgumentError.new("Either email or userId must be provided")))
    assert_equal({ transient: false, category: "unknown" },
      LoopsFailureClassifier.classify(StandardError.new("Something unexpected")))
  end

  test "classify_error_hash classifies stored production error hashes" do
    assert_equal({ transient: false, category: "body_too_long" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "LoopsService::ApiError", "message" => "Some body key or value is longer than allowable." }))
    assert_equal({ transient: false, category: "email_blocked" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "LoopsService::ApiError", "message" => "Email is blocked" }))
    assert_equal({ transient: false, category: "invalid_email" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "LoopsService::ApiError", "message" => "Invalid email address" }))
    assert_equal({ transient: true, category: "server_error" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "LoopsService::ApiError", "message" => "Loops API error: 500" }))
    assert_equal({ transient: true, category: "network_error" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "RuntimeError", "message" => "Loops API error: Loops API error: Connection reset by peer" }))
    assert_equal({ transient: true, category: "timeout" },
      LoopsFailureClassifier.classify_error_hash({ "class" => "RuntimeError", "message" => "Loops API error: Loops API error: timed out while waiting on select" }))
    assert_equal({ transient: false, category: "unknown" },
      LoopsFailureClassifier.classify_error_hash({}))
    assert_equal({ transient: false, category: "unknown" },
      LoopsFailureClassifier.classify_error_hash(nil))
  end
end
