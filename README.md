# rails-formal

Formal models of concurrent designs in [Ruby on Rails](https://github.com/rails/rails), checked with the [TLA+](https://lamport.azurewebsites.net/tla/tla.html) model checker TLC.

This is an experiment. A model describes a design, not the Ruby code: a passing model says nothing about Rails unless the model matches the code, so every model here lists the Ruby methods its actions stand for, and findings are confirmed with a Ruby test before they count.

## Running

`tlc` must be on `PATH`. With Nix:

```sh
nix shell nixpkgs#tlaplus -c bin/check
```

`bin/check` runs every configuration and compares the outcome (pass, or the invariant that is violated) with the expected one. It takes about eight minutes on 12 cores, most of it the temporal properties of `checkout_ends` and `fix_checkout_ends`. `bin/trace <dir> <module> <config>` prints the trace of one configuration, each state as its difference from the one before.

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

Not modelled yet: nested pins, non-joinable transactions, sticky versus non-sticky leases, the per-connection lock. The checkout queue, the pool size and the reaper are in `active_record/pool`, which in turn has no pinning.

### `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ConnectionPool`, as of rails/rails `ab3fa78e931`. One step of the model is one critical section of the pool's monitor (`synchronize`); other threads run between two steps, as they can in Ruby between two critical sections. Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

| Model action | Ruby |
|---|---|
| `StartLease`, `Store` | `#lease_connection` and `#with_connection`: `connection_lease`, then `checkout_lease` |
| `Poll` | `Queue#poll` without a timeout (`no_wait_poll`), and `ConnectionLeasingQueue`, which leases what it returns |
| `TryNew`, `Connect` | `#try_to_checkout_new_connection`, its two critical sections around `new_connection` |
| `Poll` at `wait`, `Expire`, `Wake` | `Queue#wait_poll`: `@cond.wait`, the timeout, and what the thread does once it has the monitor again |
| `SignalOne` | `@cond.signal` in `Queue#add`, with `BiasableQueue` preferring the thread of a group operation |
| `Release`, `Checkin` | `#release_connection`, `#checkin` with `AbstractAdapter#expire` |
| `Die` | a thread that ends without returning its connection |
| `Reap`, `Reaping` | `#reap`: `steal!` under the monitor, then `reset!` and `checkin`, or `#remove`, for each connection |
| `MkReserve`, `MkConnect`, `MkCheckin` | `#bulk_make_new_connections`, called by `#remove` and `#with_new_connections_blocked` |
| `RStart`, `Flush` | the reaper thread: `pool.reaper_lock { pool.reap; pool.flush }` |
| `GStart`, `GEnsure`, `GUnlock` | `#with_exclusively_acquired_all_connections` and `#with_new_connections_blocked` |
| `GReap`, `GLoop`, `GFail` | `#attempt_to_checkout_all_existing_connections` and `#checkout_for_exclusive_access` |
| `GWork` | the block of `#disconnect` (with `LeaseRegistry#clear`) or of `#clear_reloadable_connections` |
| `owner`, `lease`, `stale` | `AbstractAdapter#owner`, `Lease#connection`, `Lease#terminated?` |
| `nowConnecting`, `blocking`, `reaperLock` | `@now_connecting`, `@threads_blocking_new_connections`, `@reaper_lock` |

| Invariant | Meaning |
|---|---|
| `ExclusiveLease` | no connection is leased to two threads |
| `HolderOwns` | the connection a thread holds is in the pool and owned by it: the reaper and the group operations never take a connection in use |
| `LeaseRecorded`, `NoLeak`, `IdleIsAvailable`, `AvailIsIdle`, `Capacity` | no lost connections: the pool knows what each thread holds, a thread that is done owns nothing, an unused connection can be checked out, and the pool never exceeds its maximum |
| `CheckoutEnds` | a temporal property: every checkout ends, with a connection or with `ConnectionTimeoutError`. It assumes fairness (`FairSpec`): a thread that can take a step of its checkout takes it, and a thread that keeps going back to wait reaches its timeout |
| `NoStrandedWaiter` | a thread waits for its timeout only when the pool could not serve it: in every state where all other threads are at rest, a waiting thread sees a full pool with nothing available |
| `NoPoolError` | `lease`, `expire` and `steal!` never raise |

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main, every invariant but `NoStrandedWaiter` | holds, 115,420 states |
| `checkout_ends` | current main under `FairSpec`, `CheckoutEnds` only, without symmetry | holds |
| `faults` | the same, with connects that raise and `flush(0)` at any time | holds |
| `before_4992df6` | the code before [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) | `LeaseRecorded` violated in 11 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | the code before [fb134455f47](https://github.com/rails/rails/commit/fb134455f47), with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `stranded_waiter` | current main, `NoStrandedWaiter` only | violated in 15 states, see below |
| `flush_strands_waiter` | the next row's design with `flush(0)` at any time, `NoStrandedWaiter` only | violated in 22 states, see below |
| `atomic_wait` | the first half of the fix: the last attempt to make a connection and the start of the wait share a critical section | holds, with `NoStrandedWaiter` |
| `wide` | `atomic_wait` with four clients, two of which may die | holds, 1,147,500 states |
| `fix` | the whole fix: `atomic_wait`, and `flush` makes connections for waiting threads (`FlushTopUp`), with `flush(0)` at any time | holds, with `NoStrandedWaiter`, 125,149 states |
| `fix_checkout_ends` | the whole fix under `FairSpec`, `CheckoutEnds` only | holds |

#### Finding: a checkout can wait for its timeout on a pool that has room

`stranded_waiter`, on current main:

1. A thread checks out. Nothing is available, and `try_to_checkout_new_connection` returns nil because a `disconnect` (or `clear_reloadable_connections`) in another thread has new connections blocked.
2. The disconnect finishes. The ensure of `with_new_connections_blocked` counts the waiting threads to make connections for them, and counts none: the first thread has not reached `@available.poll(checkout_timeout)` yet.
3. The first thread starts to wait. The pool is empty and nothing will be checked in, so it raises `ConnectionTimeoutError`, "all pooled connections were in use", after `checkout_timeout`.

`acquire_connection` decides to wait in one critical section and starts to wait in the next. `atomic_wait` joins them and the invariant holds.

`flush_strands_waiter`: a checkin signals a waiting thread, and `flush` takes that connection before the thread has the monitor again. `#remove` makes a connection for a waiting thread when it takes one away (`needs_new_connection`), `#flush` does not. It needs a connection idle for `idle_timeout` while a thread waits, which the default of 300 seconds rules out; `flush!` and `flush(0)` do not.

The fix, on the branch [rails-bot/rails pool-stranded-waiters](https://github.com/rails/rails/compare/main...rails-bot:rails:pool-stranded-waiters), does both: `try_to_checkout_new_connection(checkout_timeout)` starts the wait in the critical section that finds it cannot connect, and `flush` calls `bulk_make_new_connections` for the waiting threads, up to as many as connections it took. `fix` and `fix_checkout_ends` check that design.

`stranded_waiter_test.rb` reproduces both on the real pool. The first test subscribes to the start of the `checkout_wait.active_record` event, which the pool sends between the two critical sections, and lets the disconnect finish there. Neither was seen in the wild.

#### Link to the code

`pool_invariants_stress_test.rb` checks the invariants on the real pool while six threads run the model's actions in a random order (`with_connection`, `lease_connection`, `checkout`, a thread that dies, `disconnect`, `clear_reloadable_connections`, `reap`, `flush(0)`). The pool has no reaper thread in this test, so the final state is at rest. It passes on main, and fails with `LeaseRecorded` when the fix of 4992df6324f is taken out, the same invariant TLC reports for `before_4992df6`.

Not modelled yet: the forced variants (`disconnect!`, `clear_reloadable_connections!`, `discard!`), the maintenance work of the reaper (`prepopulate`, `retire_old_connections`, `keep_alive`, `preconnect`, `@maintaining` and `try_to_queue_for_background_connection`), `checkout_and_verify` failing, pinning (see `pinned_lease`), fibers as execution contexts, and more than one group operation queued on the reaper lock with a dead holder. Timeouts have no clock: a wait can time out at any moment.
