# frozen_string_literal: true

# Reaches the unpin_in_flight trace through a real request: Capybara's server
# (Puma) behind ActionDispatch::Executor, with a response body that is still
# streaming when the test ends. Capybara stops counting a request as pending
# when the app's `call` returns, so its wait does not cover the streaming body.
#
# Copy into activerecord/test/cases/ of a rails/rails checkout and run:
#
#   cd activerecord && BETWEEN=1 bin/test test/cases/streaming_across_teardown_test.rb
#
# BETWEEN=1 lets the body finish between the two tests (after the unpin);
# BETWEEN=0 lets it finish during the next test. It prints what happened.
require "cases/helper"
require "capybara"
require "rack/handler/puma" rescue require "rackup/handler/puma"
require "action_dispatch"
require "net/http"
require "models/topic"



class ReachTest < ActiveRecord::TestCase
  self.use_transactional_tests = true
  i_suck_and_my_tests_are_order_dependent!

  GATE = Queue.new
  LOG = Queue.new
  DONE = Queue.new
  def after_teardown
    super
  ensure
    if (ENV["BETWEEN"] == "1") && name =~ /test_1/
      GATE << true; DONE.pop; sleep 0.2
      LOG << [:completion_error, SERVER.error.inspect]
    end
  end

  class SlowBody
    def each
      yield "first\n"
      GATE.pop # the response is still streaming
      begin
        c = Topic.lease_connection
        LOG << [:straggler_conn, c.object_id, :owner, c.owner.inspect, :pinned, c.pinned, :open_tx, c.open_transactions]
        Topic.create!(title: "straggler")
        LOG << [:straggler_write, :ok]
        DONE << true
      rescue => e
        LOG << [:straggler_write, "#{e.class}: #{e.message}"]
      end
      yield "last\n"
    end
  end

  EXECUTOR = Class.new(ActiveSupport::Executor)
  ActiveRecord::ConnectionAdapters::ConnectionPool.install_executor_hooks(EXECUTOR)
  ActiveRecord::QueryCache.install_executor_hooks(EXECUTOR) if ActiveRecord::QueryCache.respond_to?(:install_executor_hooks)

  INNER = ActionDispatch::Executor.new(->(env) {
    Topic.lease_connection # what `ActiveRecord::Base.connection` did in a controller
    Topic.count
    [200, { "content-type" => "text/plain" }, SlowBody.new]
  }, EXECUTOR)

  class CloseSpy
    def initialize(body) = @body = body
    def each(&b) = @body.each(&b)
    def close
      @body.close
      LOG << [:executor_complete, :ok]
    rescue => e
      LOG << [:executor_complete, "#{e.class}: #{e.message}"]
    end
  end
  APP = ->(env) { s, h, b = INNER.call(env); [s, h, CloseSpy.new(b)] }

  Capybara.server = :puma, { Silent: true }
  SERVER = Capybara::Server.new(APP).boot

  teardown do
    # What Capybara.reset_sessions! does in ActionDispatch::SystemTestCase#after_teardown,
    # before ActiveRecord::TestFixtures#after_teardown unpins.
    SERVER.wait_for_pending_requests
    LOG << [:capybara_pending_at_teardown, SERVER.send(:pending_requests?)]
  end

  def test_1_a_page_keeps_streaming_when_the_test_ends
    @@client = Thread.new do
      Net::HTTP.start(SERVER.host, SERVER.port) { |http| http.get("/").body }
    rescue => e
      "#{e.class}: #{e.message}"
    end
    sleep 0.3 # the "browser" got the head of the page
    assert_equal 0, Topic.where(title: "straggler").count
  end

  def test_2_the_next_test
    pool = ActiveRecord::Base.connection_pool
        GATE << true unless (ENV["BETWEEN"] == "1")
    LOG << [:test2_conn, pool.lease_connection.object_id, :open_tx, pool.lease_connection.open_transactions]
    body = @@client.value
    LOG << [:client_body, body]
    sleep 0.2
    LOG << [:visible_in_test_2, Topic.where(title: "straggler").count]
    LOG << [:server_error, SERVER.error.inspect]
    puts
    puts LOG.pop.inspect until LOG.empty?
    assert true
  end

  Minitest.after_run do
    c = ActiveRecord::Base.connection_pool.with_connection { |conn| conn.select_value("select count(*) from topics where title = 'straggler'") }
    puts "straggler rows left in the database after the suite: #{c}"
  end
end
