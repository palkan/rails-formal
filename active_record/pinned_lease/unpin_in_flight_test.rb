# frozen_string_literal: true

# Reproduces the trace TLC finds with unpin_in_flight.cfg on the real pool.
# Copy into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && bin/test test/cases/unpin_in_flight_test.rb
#
# The assertions describe the hazard, so the test passes while it exists.
require "cases/helper"

class UnpinInFlightTest < ActiveRecord::TestCase
  self.use_transactional_tests = false

  test "a unit of work in flight across unpin keeps a lease on a connection it does not own" do
    executor = Class.new(ActiveSupport::Executor)
    ActiveRecord::ConnectionAdapters::ConnectionPool.install_executor_hooks(executor)
    pool = ActiveRecord::Base.connection_pool
    pool.release_connection

    pool.pin_connection!(true)
    pinned = pool.lease_connection

    leased = Queue.new
    resume = Queue.new
    still_leased = other = error = nil

    server = Thread.new do
      executor.wrap do
        assert_same pinned, ActiveRecord::Base.lease_connection
        leased << true
        resume.pop
        still_leased = pool.active_connection?
        other = Thread.new { pool.checkout.tap { |c| pool.checkin(c) } }.value
      end
    rescue ActiveRecord::ActiveRecordError => e
      error = e
    end

    leased.pop
    pool.unpin_connection! # what teardown_transactional_fixtures does
    resume << true
    server.join

    assert_same pinned, still_leased, "the borrowing thread still leases the unpinned connection"
    assert_same pinned, other, "and another thread can check the same connection out"
    assert_equal "Cannot expire connection, it is not currently leased.", error&.message
  ensure
    pool&.disconnect!
  end
end
