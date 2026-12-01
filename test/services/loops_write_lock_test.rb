require "test_helper"

class LoopsWriteLockTest < ActiveSupport::TestCase
  # Disable transactional fixtures so a second DB connection can observe advisory locks
  # independently of the test transaction.
  self.use_transactional_tests = false

  def setup
    @email = "lock-test@example.com"
    @other_email = "other-lock-test@example.com"
  end

  # Hold an advisory lock on a dedicated separate PostgreSQL connection in a background thread.
  # Yields once the lock is held; releases and closes when the block finishes or `release_queue` receives a token.
  def with_external_lock(email)
    key = LoopsWriteLock.lock_key(email)
    acquired_queue = Queue.new
    release_queue = Queue.new

    thread = Thread.new do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      conn = PG.connect(
        host: config[:host],
        port: config[:port],
        dbname: config[:database],
        user: config[:username],
        password: config[:password]
      )
      begin
        res = conn.exec("SELECT pg_try_advisory_lock(#{key})")
        acquired_queue << (res[0]["pg_try_advisory_lock"] == "t")
        release_queue.pop
        conn.exec("SELECT pg_advisory_unlock(#{key})")
      ensure
        conn.close
      end
    end

    assert acquired_queue.pop, "Expected external connection to acquire advisory lock"
    yield release_queue
  ensure
    release_queue << :release if release_queue&.empty?
    thread&.join(5)
  end

  test "lock_key normalizes email and uses PLF namespace" do
    key1 = LoopsWriteLock.lock_key("  User@Example.COM ")
    key2 = LoopsWriteLock.lock_key("user@example.com")
    assert_equal key1, key2
    assert_equal LoopsWriteLock::ADVISORY_LOCK_NAMESPACE, (key1 >> 32)
  end

  test "try_with_lock yields, returns true, and releases lock" do
    yielded = false
    result = LoopsWriteLock.try_with_lock(@email) do
      yielded = true
    end

    assert yielded
    assert_equal true, result

    # Lock should be released and re-acquirable from another connection
    with_external_lock(@email) { |_q| assert true }
  end

  test "try_with_lock releases lock when block raises" do
    assert_raises(RuntimeError) do
      LoopsWriteLock.try_with_lock(@email) { raise "boom" }
    end

    with_external_lock(@email) { |_q| assert true }
  end

  test "try_with_lock returns false without yielding when another session holds the lock" do
    with_external_lock(@email) do |_release|
      yielded = false
      result = LoopsWriteLock.try_with_lock(@email) { yielded = true }

      assert_equal false, result
      assert_equal false, yielded
    end
  end

  test "with_lock yields, returns block value, and releases lock" do
    value = LoopsWriteLock.with_lock(@email) { { "success" => true } }
    assert_equal({ "success" => true }, value)

    with_external_lock(@email) { |_q| assert true }
  end

  test "with_lock waits until external lock is released" do
    with_external_lock(@email) do |release|
      releaser = Thread.new do
        sleep 0.15
        release << :release
      end

      result = LoopsWriteLock.with_lock(@email, timeout: 2.0, poll_interval: 0.05) { :acquired }
      assert_equal :acquired, result
      releaser.join(2)
    end
  end

  test "with_lock raises LockTimeoutError when lock stays held past timeout" do
    with_external_lock(@email) do |_release|
      assert_raises(LoopsWriteLock::LockTimeoutError) do
        LoopsWriteLock.with_lock(@email, timeout: 0.15, poll_interval: 0.05) { :should_not_run }
      end
    end
  end

  test "locks for different emails do not block each other" do
    with_external_lock(@email) do |_release|
      result = LoopsWriteLock.try_with_lock(@other_email) { :ok }
      assert_equal true, result
    end
  end
end
