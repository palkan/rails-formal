# frozen_string_literal: true

# Reproduces on the real pool the trace TLC finds for DiscardedGivesNothing
# (discard_during_connect.cfg). Copy into activerecord/test/cases/ of a
# rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/discard_during_connect_test.rb
#
# The assertions describe what happens today. discard! is for the child of a
# fork, where no other thread survives, so this needs a discard! called by
# hand while another thread connects.
require "cases/helper"

class DiscardDuringConnectTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  test "a checkout that was connecting when the pool is discarded returns a connection nobody owns" do
    config = ActiveRecord::Base.connection_pool.db_config
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
      config.env_name, config.name, config.configuration_hash.merge(reaping_frequency: nil)
    )
    pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(ActiveRecord::Base, db_config, :writing, :default)
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(pool_config)

    connecting = Queue.new
    resume = Queue.new
    pool.define_singleton_method(:new_connection) do
      connecting << true
      resume.pop
      super()
    end

    thread = Thread.new { pool.checkout }
    connecting.pop
    pool.discard!
    resume << true
    connection = thread.value

    assert_predicate pool, :discarded?
    assert_kind_of ActiveRecord::ConnectionAdapters::AbstractAdapter, connection
    assert_not_predicate connection, :in_use?, "try_to_checkout_new_connection discarded it and did not lease it"
  end
end
