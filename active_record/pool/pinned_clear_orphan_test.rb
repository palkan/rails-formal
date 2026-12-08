# frozen_string_literal: true

# Reproduces on the real pool the trace TLC finds for AvailIsIdle
# (pinned_clear_orphan.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/pinned_clear_orphan_test.rb
#
# The assertions describe the hazard, so the test passes while it exists.
require "cases/helper"

class PinnedClearOrphanTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  # clear_reloadable_connections drops a connection that requires reloading
  # from @connections, the pinned one included (every SQLite connection
  # does). The next checkout puts the pinned connection back. Without one,
  # unpin checks it in: it is in the queue and not in the pool.
  test "clear_reloadable_connections then unpin leaves a connection in the queue that the pool does not have" do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name,
      config.configuration_hash.merge(max_connections: 1, checkout_timeout: 0.2, reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)

    pinned = pool.lease_connection
    pinned.define_singleton_method(:requires_reloading?) { true }
    pool.pin_connection!(true)

    pool.clear_reloadable_connections
    pool.unpin_connection!

    assert_equal 0, pool.stat[:connections]
    assert_equal 1, pool.num_available_in_queue

    # The pool of 1 hands it out, and has room for one more.
    orphan = Thread.new { pool.checkout }.value
    assert_same pinned, orphan
    assert_not_includes pool.connections, orphan
    second = pool.checkout
    assert_not_same orphan, second
    assert_equal 1, pool.max_connections
  ensure
    pool&.disconnect!
  end
end
