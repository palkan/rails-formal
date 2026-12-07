# frozen_string_literal: true

# Checks the invariants of Pool.tla on the real pool while threads run the
# model's actions in a random order. Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/pool_invariants_stress_test.rb
#
# A failure prints the seed; run it again with `--seed`.
require "cases/helper"
require "concurrent/map"

class PoolInvariantsStressTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  MAX = 2
  THREADS = 6
  STEPS = 150
  ACTIONS = %i[with_connection with_connection lease lease checkout checkout
               die disconnect clear_reloadable reap flush]

  setup do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: MAX, checkout_timeout: 0.02, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    @pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)
    @users = Concurrent::Map.new
    @violations = Queue.new
  end

  teardown { @pool.disconnect! }

  test "the model's invariants hold under random interleavings" do
    seed = Minitest.seed
    workers = THREADS.times.map do |i|
      Thread.new do
        random = Random.new(seed + i)
        STEPS.times { step(ACTIONS.sample(random: random), random) }
      end
    end

    while workers.any?(&:alive?)
      check "Capacity", @pool.stat[:connections] <= MAX
      Thread.pass
    end
    workers.each(&:join)
    @pool.reap

    stat = @pool.stat
    check "NoLeak", stat[:busy] == 0 && stat[:dead] == 0
    check "IdleIsAvailable", @pool.num_available_in_queue == stat[:connections]
    check "Capacity", stat[:connections] <= MAX
    check "no thread is left waiting", stat[:waiting] == 0

    violations = []
    violations << @violations.pop until @violations.empty?
    assert_empty violations.tally, "seed #{seed}"
  end

  private
    def step(action, random)
      case action
      when :with_connection
        @pool.with_connection { |conn| use(conn, random) }
      when :lease
        conn = @pool.lease_connection
        check "LeaseRecorded", @pool.active_connection.equal?(conn)
        use(conn, random)
        check "LeaseRecorded", @pool.active_connection.equal?(conn)
        @pool.release_connection
      when :checkout
        conn = @pool.checkout
        use(conn, random)
        @pool.checkin(conn)
      when :die # a thread ends without returning its connection
        Thread.new do
          use(@pool.lease_connection, random)
        rescue ActiveRecord::ConnectionTimeoutError
        end.join
      when :disconnect
        @pool.disconnect
      when :clear_reloadable
        @pool.clear_reloadable_connections
      when :reap
        @pool.reap
      when :flush
        @pool.flush(0)
      end
    rescue ActiveRecord::ConnectionTimeoutError
      # ExclusiveConnectionTimeoutError too: the pool was busy for too long.
    rescue => error
      @violations << "NoPoolError: #{error.class}: #{error.message}"
    end

    # ExclusiveLease and HolderOwns, for as long as the thread has `conn`.
    def use(conn, random)
      other = @users.put_if_absent(conn, Thread.current)
      check "ExclusiveLease", other.nil?
      rand_pause(random)
      check "HolderOwns", conn.owner == Thread.current && @pool.connections.include?(conn)
      rand_pause(random)
    ensure
      @users.delete(conn) if other.nil?
    end

    def rand_pause(random)
      case random.rand(3)
      when 0 then Thread.pass
      when 1 then sleep(random.rand / 2000)
      end
    end

    def check(invariant, holds)
      @violations << invariant unless holds
    end
end
