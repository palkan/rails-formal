# Proposal: TLA+ models of the connection pool in rails/rails

## What this is

`ActiveRecord::ConnectionAdapters::ConnectionPool` is 1,300 lines of locks, queues and a background thread, and its bugs are interleavings nobody wrote a test for until a user hit them. A model checker tries every interleaving of a small configuration. This repository holds two [TLA+](https://lamport.azurewebsites.net/tla/tla.html) models of the pool, checked with TLC, and the Ruby tests that tie them to the code.

## What was found

- **Three fixed bugs, replayed.** With the fix switched off, TLC finds each one in under a second, in 8 to 11 steps, as the scenario its pull request describes: [#60182](https://github.com/rails/rails/pull/60182) (a borrowed pinned connection kept after a unit of work), [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) (a lease lost across a disconnect) and [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) (a reaped connection whose reset fails). With the fix, the model passes.
- **Three windows on current main**, each reproduced by a Ruby test on the real pool:
  - A unit of work in flight when a test unpins its connection keeps a lease on a connection another thread can check out. A streaming response in a system test reaches it.
  - A checkout that races a `disconnect` can wait for its whole timeout and raise, on an empty pool with room for a connection.
  - The same after a `flush` takes the connection a waiting thread was signalled for.
- **What holds.** On three threads, the reaper and two connections, across all 115,420 reachable states: no connection is leased to two threads, none is lost, the pool never exceeds its size, every checkout ends with a connection or a timeout, and the reaper and `disconnect` never take a connection in use.

## What it costs

- **Size:** two models, 530 lines of TLA+, 12 configurations. `bin/check` runs them in about four minutes on 12 cores.
- **Tools:** TLC is one jar and needs Java; nothing is added to the Gemfile.
- **Skill:** reading a model takes an afternoon to learn, writing one a few days. A model is a second description of the design and can drift from the code. Three things limit that:
  - each model maps its actions to Ruby methods;
  - a finding counts only once a Ruby test reproduces it;
  - a stress test checks the model's invariants on the real pool.
- **Limits:** a passing model says the design is sound for a small configuration under the model's assumptions, not that the Ruby code is. Maintenance work, pinning together with the queue, and fibers are not modelled.

## How it would live in rails/rails

- `tools/formal/active_record/` holds the models, their configurations and `bin/check`, with a README that has the action to method map. Nothing under `activerecord/lib` changes and no gem depends on it.
- An **advisory CI job** runs `bin/check` when `connection_pool.rb`, `connection_pool/` or `tools/formal/` change. It does not block a merge: a red run means the model and the code disagree, and someone decides which one is wrong.
- The stress test goes to `activerecord/test/cases/` as a normal test.
- A pull request that changes the pool's locking updates the model in the same pull request, or says why not. Whoever reviews pool changes owns the models; without an owner they should be deleted, not left to rot.

## Decisions asked of the team

1. Is the pool worth a second description, given the bugs above?
2. If yes: in `tools/formal/` with an advisory job, or kept in a separate repository and run by hand before pool changes?
3. Should the two wait windows on main be fixed, and the system test teardown made to wait for streaming responses?
