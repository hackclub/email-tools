require "digest"
require_relative "../lib/email_normalizer"

# Per-email PostgreSQL advisory lock shared by all writers to Loops
# (LoopsDispatchWorker and MassUnsubscribeJob) so concurrent jobs cannot
# interleave LoopsService.update_contact calls for the same contact.
class LoopsWriteLock
  class LockTimeoutError < StandardError; end

  # Advisory lock namespace for per-email Loops writes (matches historical PLF namespace)
  ADVISORY_LOCK_NAMESPACE = 0x504C4600 # ASCII: "PLF"

  DEFAULT_TIMEOUT = 30.0
  DEFAULT_POLL_INTERVAL = 0.1

  class << self
    # Derive a deterministic signed 64-bit PostgreSQL advisory lock key for an email.
    # Always normalizes the email so callers with different casing/whitespace lock the same key.
    def lock_key(email)
      normalized = EmailNormalizer.normalize(email)
      hash_int = Digest::SHA256.hexdigest(normalized)[0..15].to_i(16)
      (ADVISORY_LOCK_NAMESPACE.to_i << 32) | (hash_int & 0xFFFFFFFF)
    end

    # Non-blocking acquire: tries once to acquire the per-email advisory lock.
    # If acquired, yields and releases the lock in ensure, returning true.
    # If already held by another session, does not yield and returns false.
    def try_with_lock(email)
      key = lock_key(email)

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        return false unless try_acquire(connection, key)

        begin
          yield
          true
        ensure
          release(connection, key)
        end
      end
    end

    # Blocking acquire with timeout: polls pg_try_advisory_lock until acquired or timeout expires.
    # Yields and returns the block's return value, releasing the lock in ensure.
    # Raises LockTimeoutError if the lock cannot be acquired within `timeout` seconds.
    def with_lock(email, timeout: DEFAULT_TIMEOUT, poll_interval: DEFAULT_POLL_INTERVAL)
      key = lock_key(email)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        acquired = false

        loop do
          if try_acquire(connection, key)
            acquired = true
            break
          end

          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            raise LockTimeoutError, "Timed out after #{timeout}s waiting for LoopsWriteLock on #{EmailNormalizer.normalize(email)}"
          end

          sleep(poll_interval)
        end

        begin
          yield
        ensure
          release(connection, key) if acquired
        end
      end
    end

    private

    def try_acquire(connection, key)
      result = connection.execute("SELECT pg_try_advisory_lock(#{key})")
      ActiveModel::Type::Boolean.new.cast(result.first["pg_try_advisory_lock"]) == true
    end

    def release(connection, key)
      connection.execute("SELECT pg_advisory_unlock(#{key})")
    end
  end
end
