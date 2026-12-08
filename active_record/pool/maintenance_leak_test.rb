# frozen_string_literal: true

# Reproduces on the real pool the trace TLC finds for MaintainingCounts with
# forced_maintenance.cfg. Copy into activerecord/test/cases/ of a rails/rails
# checkout and run:
#
#   cd activerecord && bin/test test/cases/maintenance_leak_test.rb
#
# The assertions describe the hazard, so the test passes while it exists.
require "cases/helper"

class MaintenanceLeakTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.2, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown { @pool.disconnect! }

  # The pool runs maintenance on its async executor when it has one; the tests
  # of Active Record configure the global one.
  #
  # A keepalive ping is stuck, as on a database that stopped answering.
  # disconnect! gives up waiting for that connection and takes it. When the
  # ping returns, return_from_maintenance raises in conn.expire, before it
  # counts @maintaining down. From then on a checkout that finds the queue
  # empty waits for a connection "under maintenance" that does not exist.
  test "disconnect! during maintenance leaves the pool waiting for a connection that never comes" do
    conn = @pool.checkout
    @pool.checkin(conn)

    pinging = Queue.new
    resume = Queue.new
    conn.define_singleton_method(:active?) do
      pinging << true
      resume.pop
      true
    end

    # return_from_maintenance calls conn.expire(false)
    expired = Queue.new
    conn.define_singleton_method(:expire) do |*args|
      super(*args)
    rescue => error
      expired << error
      raise
    end

    @pool.keep_alive(-1) # on the pool's executor, as the reaper runs it
    pinging.pop

    @pool.disconnect!
    resume << true
    assert_equal "Cannot expire connection, it is not currently leased.", expired.pop.message

    assert_equal 1, @pool.instance_variable_get(:@maintaining), "no connection is under maintenance"
    assert_equal 0, @pool.stat[:connections], "the pool is empty"

    2.times do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(ActiveRecord::ConnectionTimeoutError) { @pool.checkout }
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_match(/all pooled connections were in use/, error.message)
      assert_operator waited, :>=, 0.2
      assert_equal 0, @pool.stat[:connections], "and stays empty"
    end
  end
end
