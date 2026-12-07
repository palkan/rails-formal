# frozen_string_literal: true

# Reproduces on the real pool the two traces TLC finds for NoStrandedWaiter
# (stranded_waiter.cfg and flush_strands_waiter.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/stranded_waiter_test.rb
#
# The assertions describe the hazard, so the tests pass while it exists.
require "cases/helper"

class StrandedWaiterTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.5)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # stranded_waiter.cfg: a checkout finds new connections blocked by a
  # disconnect, and starts to wait only after the disconnect has counted the
  # waiting threads. Nothing wakes it, though the pool is empty.
  test "a checkout that races a disconnect waits for its timeout on an empty pool" do
    pool = @pool
    release = Queue.new
    holder = Thread.new { @pool.with_connection { release.pop } }
    wait_until { @pool.stat[:busy] == 1 }

    # Blocks new connections, then waits for the holder's connection.
    disconnecter = Thread.new { @pool.disconnect }
    wait_until { @pool.num_waiting_in_queue == 1 }

    # The pool starts this event between deciding to wait and waiting: the
    # disconnect finishes there.
    stat = nil
    listener = Object.new
    listener.define_singleton_method(:start) do |_name, _id, _payload|
      release << true
      disconnecter.join
      stat = pool.stat
    end
    listener.define_singleton_method(:finish) { |_name, _id, _payload| }
    subscriber = ActiveSupport::Notifications.subscribe("checkout_wait.active_record", listener)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(ActiveRecord::ConnectionTimeoutError) { @pool.checkout }
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_not_predicate disconnecter, :alive?, "the disconnect was over when the wait began"
    assert_equal 0, stat[:connections], "and the pool had no connection"
    assert_equal 0, stat[:waiting]
    assert_operator waited, :>=, 0.5
    assert_match(/all pooled connections were in use/, error.message)
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    holder&.join
  end

  # flush_strands_waiter.cfg: a connection is checked in, which signals the
  # waiting thread, and is flushed before that thread runs. Unlike #remove,
  # #flush does not make up for the connection it took from a waiting thread.
  test "a waiting checkout whose connection is flushed waits for its timeout on an empty pool" do
    first = @pool.checkout
    second = @pool.checkout

    waited = nil
    waiter = Thread.new do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(ActiveRecord::ConnectionTimeoutError) { @pool.checkout }
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end
    wait_until { @pool.num_waiting_in_queue == 1 }

    # The monitor stands for the scheduler running the flush before the waiter.
    @pool.synchronize do
      @pool.checkin(first)
      @pool.flush(0)
    end
    waiter.join

    assert_equal 1, @pool.stat[:connections], "the pool is below its maximum of 2"
    assert_operator waited, :>=, 0.5
  ensure
    @pool.checkin(second) if second
  end

  private
    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until yield
        raise "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Thread.pass
      end
    end
end
