# Counts HTTP 429 responses from the Loops API in hourly Redis buckets so
# SystemStatus can show how often we hit Loops' rate limit.
#
# Each bucket is keyed by UTC hour ("metrics:loops:429:2026120105") and expires
# after BUCKET_TTL_SECONDS, which is long enough to cover a full 24h window
# plus the partially-weighted bucket at its edge. Only counts are stored —
# never emails, URLs, or tokens.
module LoopsRateLimitMetrics
  KEY_PREFIX = "metrics:loops:429"
  BUCKET_TTL_SECONDS = 26 * 3600

  module_function

  def redis
    REDIS_FOR_RATE_LIMITING
  end

  def bucket_key(time)
    "#{KEY_PREFIX}:#{time.utc.strftime('%Y%m%d%H')}"
  end

  # Increments the current hour's bucket. Never raises: metrics must not
  # break the request path.
  def record_429!(now: Time.current)
    key = bucket_key(now)
    redis.multi do |tx|
      tx.incr(key)
      tx.expire(key, BUCKET_TTL_SECONDS)
    end
  rescue => e
    Rails.logger.warn("LoopsRateLimitMetrics: failed to record 429: #{e.class}")
    nil
  end

  # Approximate count of 429s in the trailing `hours` window (sliding-window
  # estimate over hourly buckets): the current bucket and the previous
  # `hours - 1` buckets count fully; the bucket `hours` ago is weighted by the
  # part of it still inside the window.
  def count_in_last(hours, now: Time.current)
    now = now.utc
    full_keys = (0...hours).map { |i| bucket_key(now - i.hours) }
    edge_key = bucket_key(now - hours.hours)
    values = redis.mget(*full_keys, edge_key).map(&:to_i)

    edge_value = values.pop
    elapsed_fraction = (now.min * 60 + now.sec) / 3600.0
    (values.sum + edge_value * (1.0 - elapsed_fraction)).round
  end

  def last_hour(now: Time.current)
    count_in_last(1, now: now)
  end

  def last_24h(now: Time.current)
    count_in_last(24, now: now)
  end
end
