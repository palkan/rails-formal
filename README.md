# rails-formal

Formal models of concurrent designs in [Ruby on Rails](https://github.com/rails/rails), checked with the [TLA+](https://lamport.azurewebsites.net/tla/tla.html) model checker TLC.

This is an experiment. A model describes a design, not the Ruby code: a passing model says nothing about Rails unless the model matches the code, so every model here lists the Ruby methods its actions stand for, and findings are confirmed with a Ruby test before they count.

## Running

`tlc` must be on `PATH`. With Nix:

```sh
nix shell nixpkgs#tlaplus -c bin/check
```

`bin/check` runs every configuration and compares the outcome (pass, or the invariant that is violated) with the expected one. It takes about ten minutes on 12 cores, nine of them the temporal properties of `checkout_ends` and `fix_checkout_ends`. `bin/trace <dir> <module> <config>` prints the trace of one configuration, each state as its difference from the one before.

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

Not modelled yet: nested pins, non-joinable transactions, sticky versus non-sticky leases, the per-connection lock. The checkout queue, the pool size and the reaper are in `active_record/pool`, which pins one connection without the units of work.

### `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ConnectionPool`, as of rails/rails `5a40ffd1034`. One step of the model is one critical section of the pool's monitor (`synchronize`); other threads run between two steps, as they can in Ruby between two critical sections. Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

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
| `RStart`, `Flush`, `Prepopulate`, `RUnlock` | the reaper thread: `pool.reaper_lock { pool.reap; pool.flush; pool.prepopulate; ... }` |
| `WStart`, `MPick`, `MReturn` | `#sequential_maintenance` behind `#retire_old_connections`, `#keep_alive` and `#preconnect`: `#checkout_for_maintenance`, the work outside the monitor, `#return_from_maintenance`. An executor thread runs it (`Workers`), or the reaper thread itself (`SyncMaint`) |
| `Bg` | `#try_to_queue_for_background_connection` |
| `Pin`, `PinEnter`, `Unpin`, `Unpinned` | `#pin_connection!`, the pinned branch of `#checkout`, `#unpin_connection!` and its `checkin` |
| `GStart`, `GEnsure`, `GUnlock` | `#with_exclusively_acquired_all_connections` and `#with_new_connections_blocked` |
| `GReap`, `GLoop`, `GFail` | `#attempt_to_checkout_all_existing_connections` and `#checkout_for_exclusive_access` |
| `GWork` | the block of `#disconnect` (with `LeaseRegistry#clear`) or of `#clear_reloadable_connections`; with `Forced`, of `#disconnect!` and `#clear_reloadable_connections!`, which go on after `ExclusiveConnectionTimeoutError` |
| `owner`, `lease`, `stale` | `AbstractAdapter#owner`, `Lease#connection`, `Lease#terminated?` |
| `nowConnecting`, `blocking`, `reaperLock` | `@now_connecting`, `@threads_blocking_new_connections`, `@reaper_lock` |
| `maintaining`, `pinned`, `collected` | `@maintaining`, `@pinned_connection`, `collected_conns.size` |

| Invariant | Meaning |
|---|---|
| `ExclusiveLease` | no connection is leased to two threads, except the pinned one, which is shared |
| `HolderOwns` | the connection a thread holds is in the pool and owned by it: the reaper and the group operations never take a connection in use. The pinned connection is exempt: its borrowers do not own it |
| `LeaseRecorded`, `NoLeak`, `IdleIsAvailable`, `AvailIsIdle`, `Capacity` | no lost connections: the pool knows what each thread holds, a thread that is done owns nothing, an unused connection can be checked out, and the pool never exceeds its maximum. The first two exempt the pinned connection |
| `CheckoutEnds` | a temporal property: every checkout ends, with a connection or with `ConnectionTimeoutError`. It assumes fairness (`FairSpec`): a thread that can take a step of its checkout takes it, and a thread that keeps going back to wait reaches its timeout |
| `NoStrandedWaiter` | a thread waits for its timeout only when the pool could not serve it: in every state where all other threads are at rest, a waiting thread sees a full pool with nothing available |
| `NoPoolError` | `lease`, `expire` and `steal!` never raise |
| `MaintainingCounts` | `@maintaining` is the number of connections under maintenance |
| `PinnedHeld` | the pinned connection is in use and never in the queue |
| `GroupWaits` | a `disconnect` or `clear_reloadable_connections` goes on only once it has every connection of the pool |
| `CollectedBounded` | it never counts more connections than the pool can have. A safety check, not termination: once the count is past the pool's size it only grows, and the loop cannot end |

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main, every invariant but `NoStrandedWaiter` | holds, 116,757 states |
| `checkout_ends` | current main under `FairSpec`, `CheckoutEnds` only, without symmetry | holds |
| `faults` | the same, with connects that raise and `flush(0)` at any time | holds |
| `before_4992df6` | the code before [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) | `LeaseRecorded` violated in 11 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | the code before [fb134455f47](https://github.com/rails/rails/commit/fb134455f47), with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `stranded_waiter` | current main, `NoStrandedWaiter` only | violated in 15 states, see below |
| `flush_strands_waiter` | the next row's design with `flush(0)` at any time, `NoStrandedWaiter` only | violated in 22 states, see below |
| `atomic_wait` | the first half of the fix: the last attempt to make a connection and the start of the wait share a critical section | holds, with `NoStrandedWaiter` |
| `wide` | `atomic_wait` with four clients, two of which may die | holds, 1,178,390 states |
| `fix` | the whole fix: `atomic_wait`, and `flush` makes connections for waiting threads (`FlushTopUp`), with `flush(0)` at any time | holds, with `NoStrandedWaiter`, 126,413 states |
| `fix_checkout_ends` | the whole fix under `FairSpec`, `CheckoutEnds` only | holds |
| `maintenance` | current main with one executor thread doing maintenance, `min_connections: 1` and `prepopulate` | holds, 1,514,294 states |
| `maintenance_sync` | the same with the reaper thread doing the maintenance, under the reaper lock | holds |
| `maintenance_fix` | the whole fix with an executor thread doing maintenance and `flush(0)` at any time | holds, with `NoStrandedWaiter` |
| `maintenance_checkout_ends` | two clients and an executor thread under `FairSpec`, `CheckoutEnds` only | holds |
| `pinned` | current main, a thread may pin its connection. Two assumptions: no other thread borrows it at unpin, and no `disconnect` or `clear_reloadable_connections` runs while it is pinned | holds, 496,858 states |
| `forced_maintenance` | `maintenance` with `disconnect!` and `clear_reloadable_connections!`, `MaintainingCounts` only | violated in 17 states, see below |
| `pinned_disconnect` | `pinned` with group operations while a connection is pinned, `GroupWaits` only | violated in 12 states, see below |
| `pinned_disconnect_spins` | the same, `CollectedBounded` only | violated in 14 states, see below |
| `pinned_unpin_in_flight` | `pinned` with an unpin while another thread borrows the connection | `HolderOwns` violated in 11 states: the trace of `pinned_lease/unpin_in_flight`, here with the queue |

#### Finding: a checkout can wait for its timeout on a pool that has room

`stranded_waiter`, on current main:

1. A thread checks out. Nothing is available, and `try_to_checkout_new_connection` returns nil because a `disconnect` (or `clear_reloadable_connections`) in another thread has new connections blocked.
2. The disconnect finishes. The ensure of `with_new_connections_blocked` counts the waiting threads to make connections for them, and counts none: the first thread has not reached `@available.poll(checkout_timeout)` yet.
3. The first thread starts to wait. The pool is empty and nothing will be checked in, so it raises `ConnectionTimeoutError`, "all pooled connections were in use", after `checkout_timeout`.

`acquire_connection` decides to wait in one critical section and starts to wait in the next. `atomic_wait` joins them and the invariant holds.

`flush_strands_waiter`: a checkin signals a waiting thread, and `flush` takes that connection before the thread has the monitor again. `#remove` makes a connection for a waiting thread when it takes one away (`needs_new_connection`), `#flush` does not. It needs a connection idle for `idle_timeout` while a thread waits, which the default of 300 seconds rules out; `flush!` and `flush(0)` do not.

The fix, on the branch [rails-bot/rails pool-stranded-waiters](https://github.com/rails/rails/compare/main...rails-bot:rails:pool-stranded-waiters), does both: `try_to_checkout_new_connection(checkout_timeout)` starts the wait in the critical section that finds it cannot connect, and `flush` calls `bulk_make_new_connections` for the waiting threads, up to as many as connections it took. `fix` and `fix_checkout_ends` check that design.

`stranded_waiter_test.rb` reproduces both on the real pool. The first test subscribes to the start of the `checkout_wait.active_record` event, which the pool sends between the two critical sections, and lets the disconnect finish there. Neither was seen in the wild.

#### Finding: `disconnect!` during maintenance leaves `@maintaining` too high

`forced_maintenance`, on current main:

1. Maintenance checks a connection out (`checkout_for_maintenance`, `@maintaining` is 1) and works on it outside the monitor: a keepalive ping, a connect.
2. `disconnect!` cannot get that connection within twice `checkout_timeout`, gives up waiting, steals it, checks it in and drops it.
3. The maintenance work returns. `return_from_maintenance` raises in `conn.expire`, "Cannot expire connection, it is not currently leased", one line before `@maintaining -= 1`.

`@maintaining` stays at 1 for the life of the pool. `try_to_queue_for_background_connection` then takes a checkout that finds the queue empty, with no other thread waiting, for one that should wait for the connection under maintenance: it waits `checkout_timeout` and raises instead of making a connection. A second checkout that arrives during that wait does make one. It needs maintenance work that outlasts twice `checkout_timeout`, 10 seconds by default, as on a database that stopped answering. `maintenance_leak_test.rb` reproduces it: after the `disconnect!`, two checkouts in a row time out on an empty pool. Not seen in the wild.

#### Finding: with a pinned connection, `disconnect` does not wait for the other connections

`attempt_to_checkout_all_existing_connections` has every connection once `collected_conns.size == @connections.size`, and adds what `checkout` returns to `collected_conns` without looking at it. With a pinned connection every `checkout` returns that one.

- `pinned_disconnect`: the pool has the pinned connection and one another thread uses. The second `checkout` returns the pinned connection again, the sizes are equal, and `disconnect` steals and disconnects the connection the other thread is using. Without the pin it waits and raises `ExclusiveConnectionTimeoutError`.
- `pinned_disconnect_spins`: another thread is establishing a connection (`@now_connecting` is 1), so the loop goes on, and counts past the number of connections. The sizes are never equal again, and the pinned `checkout` never waits, so there is no timeout: `disconnect` spins on the monitor.

`pinned_disconnect_test.rb` reproduces both. Pinning is what transactional tests do, so this is about test suites: a test that calls `disconnect` or `clear_reloadable_connections` on a pool with more than its pinned connection. Not seen in the wild.

#### Link to the code

`pool_invariants_stress_test.rb` checks the invariants on the real pool while six threads run the model's actions in a random order (`with_connection`, `lease_connection`, `checkout`, a thread that dies, `disconnect`, `clear_reloadable_connections`, `reap`, `flush(0)`). The pool has no reaper thread in this test, so the final state is at rest. It passes on main, and fails with `LeaseRecorded` when the fix of 4992df6324f is taken out, the same invariant TLC reports for `before_4992df6`.

Not modelled yet: `discard!`, what the forced variants do to the threads they take connections from (only `MaintainingCounts` is checked with them), what tells the three kinds of maintenance apart (which idle connection each picks, and what it does to it), more than one executor thread, `checkout_and_verify` failing, nested pins and the pinned connection's lock, units of work and transactions on the pinned connection (see `pinned_lease`), fibers as execution contexts, and more than one group operation queued on the reaper lock with a dead holder. Timeouts have no clock: a wait can time out at any moment.
