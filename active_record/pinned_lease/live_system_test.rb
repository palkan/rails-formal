# frozen_string_literal: true

# An ActionController::Live action, visited by a real browser in an
# ActionDispatch::SystemTestCase with transactional tests, keeps working after
# the test that opened it has ended.
#
# Run from a rails/rails checkout:
#
#   bundle exec ruby live_system_test.rb
require "rails"
require "active_record/railtie"
require "action_controller/railtie"
require "minitest/autorun"
require "tmpdir"

ENV["DATABASE_URL"] = "sqlite3:#{Dir.mktmpdir}/test.sqlite3"
ENV["RAILS_ENV"] = "test"

class TestApp < Rails::Application
  config.load_defaults Rails::VERSION::STRING.to_f
  config.eager_load = false
  config.logger = Logger.new(ENV["LOG"] ? $stdout : IO::NULL)
  config.secret_key_base = "secret_key_base"
  config.hosts.clear
  routes.append do
    get "/page" => "feed#page"
    get "/events" => "feed#events"
  end
end
Rails.application.initialize!

ActiveRecord::Schema.define do
  create_table :posts, force: true do |t|
    t.string :title
  end
end

class Post < ActiveRecord::Base
end

class FeedController < ActionController::Base
  include ActionController::Live

  RESULTS = Queue.new

  def page
    render html: <<~HTML.html_safe
      <h1>Feed</h1><p id="out"></p>
      <script>
        fetch("/events").then(async (r) => {
          const reader = r.body.getReader()
          for (;;) { const { done, value } = await reader.read(); if (done) break
            document.getElementById("out").textContent += new TextDecoder().decode(value) }
        })
      </script>
    HTML
  end

  # Streams what it has, then does some slow work and records it.
  def events
    response.headers["Content-Type"] = "text/plain"
    response.stream.write "posts: #{Post.count}\n"
    sleep 1
    connection = Post.lease_connection
    state = { pinned: connection.pinned, owner: !!connection.owner, open_transactions: connection.open_transactions }
    Post.create!(title: "written by the stream")
    RESULTS << state
  rescue => e
    RESULTS << "#{e.class}: #{e.message}"
  ensure
    response.stream.close
  end
end

require "rails/test_help"
require "action_dispatch/system_test_case"
Capybara.server = :puma, { Silent: true }

class FeedTest < ActionDispatch::SystemTestCase
  driven_by :selenium, using: :headless_firefox
  self.use_transactional_tests = true
  i_suck_and_my_tests_are_order_dependent!

  def test_1_shows_the_feed
    visit "/page"
    assert_text "posts: 0"
  end

  def test_2_starts_clean
    stream = FeedController::RESULTS.pop
    puts "\nthe stream, after test 1 ended, wrote on a connection that was: #{stream.inspect}"
    puts "posts visible in test 2: #{Post.pluck(:title).inspect}"
    assert_equal 0, Post.count, "test 2 sees a record written by a request from test 1"
  end

  Minitest.after_run do
    left = ActiveRecord::Base.connection_pool.with_connection { |c| c.select_value("SELECT COUNT(*) FROM posts") }
    puts "posts left in the database after the suite: #{left}"
  end
end
