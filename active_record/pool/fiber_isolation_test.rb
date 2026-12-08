# frozen_string_literal: true

# Reproduces on the real pool the traces TLC finds with FiberIsolation
# (fibers_no_bias.cfg and fibers_abandoned.cfg). Copy into
# activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/fiber_isolation_test.rb
#
# The assertions describe the hazard, so the tests pass while it exists.
require "cases/helper"

class FiberIsolationTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    @isolation_level = ActiveSupport::IsolatedExecutionState.isolation_level
    @pools = []
  end

  teardown do
    @pools.each(&:disconnect!)
    ActiveSupport::IsolatedExecutionState.isolation_level = @isolation_level
  end

  # A disconnect that waits for a connection is served before the threads that
  # were already waiting (BiasableQueue).
  test "under thread isolation, disconnect goes ahead of a waiting checkout" do
    assert_equal :disconnected, disconnect_behind_a_waiting_checkout(:thread)
  end

  # BiasedConditionVariable compares Thread.current with the execution
  # context, which is a Fiber here, so it prefers nobody.
  test "under fiber isolation, disconnect waits behind it and times out" do
    assert_equal ActiveRecord::ExclusiveConnectionTimeoutError, disconnect_behind_a_waiting_checkout(:fiber)
  end

  # reap takes back the connections of owners that are not alive?. A thread
  # that ended is not; a fiber that was abandoned while suspended still is.
  test "under thread isolation, the connection of a thread that ended is reaped" do
    pool = new_pool(:thread)
    Thread.new { pool.lease_connection }.join

    assert_equal 1, pool.stat[:dead]
    pool.reap
    assert_equal({ busy: 0, dead: 0 }, pool.stat.slice(:busy, :dead))
    pool.checkin(pool.checkout)
  end

  test "under fiber isolation, the connection of an abandoned fiber is never reaped" do
    pool = new_pool(:fiber)
    Thread.new do
      Fiber.new do
        pool.lease_connection
        Fiber.yield
      end.resume
    end.join # the thread ended, and nothing can resume the fiber

    pool.reap
    assert_equal({ busy: 1, dead: 0, idle: 0 }, pool.stat.slice(:busy, :dead, :idle))
    assert_raises(ActiveRecord::ConnectionTimeoutError) { pool.checkout }
  end

  private
    def new_pool(isolation_level)
      ActiveSupport::IsolatedExecutionState.isolation_level = isolation_level
      config = ActiveRecord::Base.connection_pool.db_config
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
        config.env_name, config.name,
        config.configuration_hash.merge(max_connections: 1, checkout_timeout: 0.3, reaping_frequency: nil)
      )
      pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
      ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config).tap { |pool| @pools << pool }
    end

    def disconnect_behind_a_waiting_checkout(isolation_level)
      pool = new_pool(isolation_level)
      conn = pool.checkout
      done = Queue.new

      first = Thread.new { pool.with_connection { done.pop } }
      Thread.pass until pool.num_waiting_in_queue == 1

      result = nil
      second = Thread.new do
        pool.disconnect
        result = :disconnected
      rescue ActiveRecord::ExclusiveConnectionTimeoutError => error
        result = error.class
      ensure
        done << true
      end
      Thread.pass until pool.num_waiting_in_queue == 2

      pool.checkin(conn)
      [first, second].each(&:join)
      result
    end
end
