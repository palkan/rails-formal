# Proposal: TLA+ models of the connection pool in rails/rails

## What this is

`ActiveRecord::ConnectionAdapters::ConnectionPool` is 1,300 lines of locks, queues and a background thread, and its bugs are interleavings nobody wrote a test for until a user hit them. A model checker tries every interleaving of a small configuration. This repository holds two [TLA+](https://lamport.azurewebsites.net/tla/tla.html) models of the pool, checked with TLC, and the Ruby tests that tie them to the code.

## What was found

- **Four fixed bugs, replayed.** With the fix switched off, TLC finds each one in under a second, in 8 to 12 steps, as the scenario its pull request describes: [#60182](https://github.com/rails/rails/pull/60182) (a borrowed pinned connection kept after a unit of work), [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) (a lease lost across a disconnect), [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) (a reaped connection whose reset fails) and [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885) (a nested pin that replaces the pinned connection's lock). With the fix, the model passes.
- **Eleven windows on current main**, each reproduced by a Ruby test on the real pool. Three pull requests are open for five of them:
  - A unit of work in flight when a test unpins its connection keeps a lease on a connection another thread can check out. A streaming response in a system test reaches it.
  - A checkout that races a `disconnect` can wait for its whole timeout and raise, on an empty pool with room for a connection ([#60249](https://github.com/rails/rails/pull/60249)).
  - The same after a `flush` takes the connection a waiting thread was signalled for (same pull request).
  - A `disconnect!` while maintenance works on a connection leaves `@maintaining` too high for the life of the pool. A checkout then waits for its timeout on an empty pool instead of connecting ([#60256](https://github.com/rails/rails/pull/60256)).
  - With a pinned connection, as in transactional tests, `disconnect` counts that connection once for every connection of the pool, and disconnects one another thread is using ([#60257](https://github.com/rails/rails/pull/60257)).
  - The same `disconnect` never returns when another thread is connecting at that moment (same pull request).
  - That `disconnect` and a checkout in another thread can deadlock: one takes the pinned connection's lock and then the pool's monitor, the other the reverse.
  - `clear_reloadable_connections` followed by an unpin leaves a connection in the queue that the pool does not count, so a pool of one gives out two.
  - Under fiber isolation, a waiting `disconnect` is not served ahead of waiting checkouts as it is under thread isolation.
  - Under fiber isolation, the connection of an abandoned fiber is never reaped. This may be a known limit.
  - A checkout that was connecting when the pool is discarded returns a connection nobody owns.
- **What holds.** On three threads, the reaper and two connections, across all 116,757 reachable states: no connection is leased to two threads, none is lost, the pool never exceeds its size, every checkout ends with a connection or a timeout, and the reaper and `disconnect` never take a connection in use. The same holds with a thread doing the reaper's maintenance work (1,514,294 states). With a pinned connection it holds under two assumptions, each of which fails without it: no thread borrows the connection when it is unpinned, and no `disconnect` or `clear_reloadable_connections` runs while it is pinned.
- **Fixes checked as designs.** The model with the fix of #60249 passes, with and without maintenance. With the fix of #60257 it passes under stated assumptions, and still finds the deadlock above, which that pull request says it leaves.

## What it costs

- **Size:** two models, 950 lines of TLA+, 35 configurations. `bin/check` runs them in about twelve minutes on 12 cores, nine of them for two liveness checks.
- **Tools:** TLC is one jar and needs Java; nothing is added to the Gemfile.
- **Skill:** reading a model takes an afternoon to learn, writing one a few days. A model is a second description of the design and can drift from the code. Three things limit that:
  - each model maps its actions to Ruby methods;
  - a finding counts only once a Ruby test reproduces it;
  - a stress test checks the model's invariants on the real pool.
- **Limits:** a passing model says the design is sound for a small configuration under the model's assumptions, not that the Ruby code is. Fibers are modelled only as owners that stay alive and that the queue does not prefer, and `discard!` only in the same process.

## How it would live in rails/rails

- `tools/formal/active_record/` holds the models, their configurations and `bin/check`, with a README that has the action to method map. Nothing under `activerecord/lib` changes and no gem depends on it.
- An **advisory CI job** runs `bin/check` when `connection_pool.rb`, `connection_pool/` or `tools/formal/` change. It does not block a merge: a red run means the model and the code disagree, and someone decides which one is wrong.
- The stress test goes to `activerecord/test/cases/` as a normal test.
- A pull request that changes the pool's locking updates the model in the same pull request, or says why not. Whoever reviews pool changes owns the models; without an owner they should be deleted, not left to rot.

## Decisions asked of the team

1. Is the pool worth a second description, given the bugs above?
2. If yes: in `tools/formal/` with an advisory job, or kept in a separate repository and run by hand before pool changes?
3. Which of the remaining windows on main are worth a fix?
