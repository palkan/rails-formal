# frozen_string_literal: true

# Reproduces on the real pool the traces TLC finds for GroupWaits and
# CollectedBounded (pinned_disconnect.cfg and pinned_disconnect_spins.cfg). Copy
# into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/pinned_disconnect_test.rb
#
# The assertions describe the hazard, so the tests pass while it exists.
require "cases/helper"

class PinnedDisconnectTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 2, checkout_timeout: 0.1, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
  end

  teardown do
    @pool.unpin_connection! if @pool.instance_variable_get(:@pinned_connection)
    @pool.disconnect!
  end

  test "disconnect waits for a connection another thread uses" do
    with_connection_held_by_another_thread do
      @pool.lease_connection

      assert_raises(ActiveRecord::ExclusiveConnectionTimeoutError) { @pool.disconnect }
    end
  end

  # With a pinned connection every checkout returns that connection, and
  # attempt_to_checkout_all_existing_connections counts each one: it has "all"
  # the connections once it counted as many as the pool has.
  test "with a pinned connection, disconnect takes a connection another thread uses" do
    with_connection_held_by_another_thread do |other|
      @pool.lease_connection
      @pool.pin_connection!(true)

      assert_nothing_raised { @pool.disconnect }

      assert_not_predicate other, :in_use?, "the other thread's connection was taken from it"
      assert_not_includes @pool.connections, other
    end
  end

  # When another thread is establishing a connection, the count goes past the
  # number of connections and never equals it again. The pinned checkout never
  # waits, so there is no timeout either.
  test "with a pinned connection, disconnect spins while another thread connects" do
    connecting = Queue.new
    resume = Queue.new
    @pool.lease_connection

    gate = true
    @pool.define_singleton_method(:new_connection) do
      if gate
        gate = false
        connecting << true
        resume.pop
      end
      super()
    end

    other = Thread.new { @pool.checkout }
    connecting.pop
    @pool.pin_connection!(true)

    # The rounds of disconnect's loop, each a checkout of the pinned connection.
    rounds = 0
    disconnecter = nil
    @pool.define_singleton_method(:checkout) do |*args|
      rounds += 1 if Thread.current.equal?(disconnecter)
      super(*args)
    end

    disconnecter = Thread.new { Thread.stop; @pool.disconnect }
    Thread.pass until disconnecter.stop?
    disconnecter.run
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until rounds > @pool.max_connections
      flunk "disconnect ended after #{rounds} rounds" unless disconnecter.alive?
      flunk "disconnect made #{rounds} rounds in 5 seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      Thread.pass
    end
    resume << true
    other = other.value

    assert_nil disconnecter.join(1), "disconnect is still running, 5 times its timeout later"
    assert_predicate other, :in_use?
  ensure
    disconnecter&.kill&.join
    resume << true
    other.join if other.is_a?(Thread)
  end

  private
    def with_connection_held_by_another_thread
      ready = Queue.new
      release = Queue.new
      holder = Thread.new do
        ready << @pool.checkout
        release.pop
      end
      yield ready.pop
    ensure
      release << true
      holder.join
    end
end
