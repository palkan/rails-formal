# Proposal: TLA+ models of the connection pool in rails/rails

## What this is

`ActiveRecord::ConnectionAdapters::ConnectionPool` is 1,300 lines of locks, queues and a background thread, and its bugs are interleavings nobody wrote a test for until a user hit them. A model checker tries every interleaving of a small configuration. This repository holds two [TLA+](https://lamport.azurewebsites.net/tla/tla.html) models of the pool, checked with TLC, and the Ruby tests that tie them to the code. The [README](README.md) has every trace.

## What was found

- **Four fixed bugs, replayed.** With the fix switched off, TLC finds each one in under a second, in 8 to 12 steps, as the scenario its pull request describes: [#60182](https://github.com/rails/rails/pull/60182), [4992df6324f](https://github.com/rails/rails/commit/4992df6324f), [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) and [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885). With the fix, the model passes.
- **Eleven windows on current main**, each reproduced by a Ruby test on the real pool. None was reported by a user.
  - **In a production pool, three.** A checkout waits for its whole timeout and raises on a pool that has room: when it races a `disconnect`, when `flush` takes the connection it was signalled for ([#60249](https://github.com/rails/rails/pull/60249) for both), and for the life of the pool after a `disconnect!` during maintenance ([#60256](https://github.com/rails/rails/pull/60256)).
  - **With a pinned connection, as in transactional tests, five.** A unit of work in flight at unpin keeps a connection another thread can check out. `disconnect` takes a connection another thread is using, or never returns ([#60257](https://github.com/rails/rails/pull/60257) for both). It can deadlock with a checkout in another thread. `clear_reloadable_connections` and then unpin make a pool of one give out two connections.
  - **Fibers and `discard!`, three.** Under fiber isolation a waiting `disconnect` is not served first, and an abandoned fiber's connection is never reaped, which may be a known limit. A checkout that was connecting when the pool is discarded by hand returns a connection nobody owns.
- **What holds.** On three threads, the reaper and two connections, in every reachable state: no connection is leased to two threads, none is lost, the pool never exceeds its size, every checkout ends with a connection or a timeout, and the reaper and `disconnect` never take a connection in use. The same holds with a thread doing the reaper's maintenance work. Under fiber isolation the safety properties hold; that every checkout ends was not checked there. With a pinned connection it holds only under assumptions the README states, each of which fails without it.
- **Fixes checked as designs.** The model with the fix of #60249 passes, with and without maintenance. With the fix of #60257 it passes under stated assumptions, and still finds the deadlock, which that pull request says it leaves.

## What it costs

- **Size:** two models, 950 lines of TLA+, 35 configurations. `bin/check` runs them in about twelve minutes on 12 cores.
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
