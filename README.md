# rails-formal

Formal models of concurrent designs in [Ruby on Rails](https://github.com/rails/rails), checked with the [TLA+](https://lamport.azurewebsites.net/tla/tla.html) model checker TLC.

This is an experiment. A model describes a design, not the Ruby code: a passing model says nothing about Rails unless the model matches the code, so every model here lists the Ruby methods its actions stand for, and findings are confirmed with a Ruby test before they count.

## Running

`tlc` must be on `PATH`. With Nix:

```sh
nix shell nixpkgs#tlaplus -c bin/check
```

`bin/check` runs every configuration and compares the outcome (pass, or an invariant violation) with the expected one.

## Models

### `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

| Model action | Ruby |
|---|---|
| `Pin`, `Unpin` | `ConnectionPool#pin_connection!`, `#unpin_connection!` (with `AbstractAdapter#steal!` and `#checkin`) |
| `BeginTx`, `EndTx` | a joinable transaction opened by the test on the pinned connection |
| `Start`, `Complete` | `ConnectionPool::ExecutorHooks.run` and `.complete` around a unit of work |
| `Lease` | `ConnectionPool#lease_connection` and `#checkout` |
| `owner` | `AbstractAdapter#owner`, set by `#lease`, cleared by `#expire` |
| `err` | `Cannot expire connection, it is not currently leased` |

Invariant `LeaseOwned`: a thread never holds a lease on a connection that is neither its own nor the pinned one.

| Configuration | Meaning | Result |
|---|---|---|
| `before_60182` | the code before [rails/rails#60182](https://github.com/rails/rails/pull/60182) | violated in 8 states, the scenario that pull request describes |
| `after_60182` | with that fix, and no unit of work in flight at unpin | holds |
| `unpin_in_flight` | with that fix, unpin allowed while a unit of work is in flight | violated in 5 states |

`unpin_in_flight_test.rb` reproduces the last trace on the real pool (rails/rails `442cd549ef8`): the borrowing thread keeps its lease after the unpin, another thread checks the same connection out, and the unit of work ends with `Cannot expire connection, it is not currently leased`.

`streaming_across_teardown_test.rb` reaches it through a real request. Capybara counts a request as pending only until the app returns its response, so `Capybara.reset_sessions!` does not wait for a body that is still streaming, while `ActionDispatch::Executor` completes only when the body is closed. A body that touches the database after the test ended then either writes on the unpinned connection, outside any transaction, so the row stays in the database and the unit of work ends with `Cannot expire connection`, or writes into the next test's transaction.

`live_system_test.rb` shows the same window with code applications write: an `ActionController::Live` action, fetched by a page in headless Firefox, in an `ActionDispatch::SystemTestCase`. The stream writes a record one second after the test that opened the page has passed. The next test sees that record in its own transaction. When no test follows, the record is committed and stays in the database. In that run the stream thread checked out its own connection after the unpin, so it shows the leak without the lease violation. Observed on SQLite only.

Not modelled yet: the checkout queue and pool size, the reaper, nested pins, non-joinable transactions, sticky versus non-sticky leases, the per-connection lock.
