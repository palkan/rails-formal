-------------------------------- MODULE Pool --------------------------------
(* Checkout, checkin, the reaper and the group operations of
   ActiveRecord::ConnectionAdapters::ConnectionPool, as of rails/rails
   5a40ffd1034. One step of the model is one critical section of the pool's
   monitor (`synchronize`); what Ruby does between two critical sections is
   where other threads' steps interleave. README.md maps actions to methods.

   FixLease = FALSE is the code before 4992df6324f, FixReap = FALSE the code
   before fb134455f47 with a `reset!` that can raise.
   ConnectMayFail lets establishing a connection raise.
   AtomicWait and FlushTopUp are the fix proposed in rails-bot/rails
   pool-stranded-waiters: AtomicWait makes the last attempt to make a
   connection and the start of the wait share one critical section, and
   FlushTopUp has `flush` make a connection for each waiting thread, up to
   the number of connections it took, as `#remove` does.
   SyncMaint has the reaper thread do the maintenance work itself, as it does
   without an async executor; Workers are the executor's threads otherwise.
   MinConns is min_connections, for prepopulate and flush.
   Pinning lets a thread pin its connection (pin_connection!); Quiesce
   assumes no other thread borrows the pinned connection when it is unpinned,
   and GroupWhilePinned allows disconnect and clear_reloadable_connections
   while a connection is pinned.
   CountPinnedOnce is the fix proposed for disconnect on a pool with a pinned
   connection: the group operation counts the pinned connection up front and
   takes the others from the queue, not through checkout.
   PinnedReloads says whether the pinned connection requires_reloading?, as
   every SQLite connection does: clear_reloadable_connections then calls
   disconnect! on it, inside its lock, and takes it out of @connections.
   GroupByPinner assumes only the thread that pinned runs a group operation
   while a connection is pinned. Another thread's would steal the pinned
   connection from the pinner and keep owning it.
   PinStable assumes no thread pins or unpins while a group operation runs.
   KeepLock = FALSE is the code before 9dbbff98885: a nested pin installs a
   new lock on the pinned connection.
   FiberIsolation is isolation_level = :fiber: an execution context is a
   fiber, which stays alive? when it is abandoned, and which BiasableQueue
   does not recognise as the thread to prefer.
   Discards adds discard!, at any time, in the same process.
   Forced adds disconnect! and clear_reloadable_connections!, which go on
   when they cannot get every connection. Threads then hold connections the
   pool took back, by design, so only MaintainingCounts is checked with it.
   IdleTimeoutZero lets `flush` take a connection the moment it is idle
   (`flush!`, `flush(0)`); otherwise it only runs while no client is in the
   middle of a checkout, since idle_timeout is far longer than a checkout. *)
EXTENDS Naturals, FiniteSets, TLC
CONSTANTS Clients, Reaper, Workers, Conns, None, Max, MaxDead, MinConns,
          FixLease, FixReap, ConnectMayFail, IdleTimeoutZero, AtomicWait,
          FlushTopUp, SyncMaint, Pinning, Quiesce, GroupWhilePinned, Forced,
          KeepLock, FiberIsolation, Discards, CountPinnedOnce,
          PinStable, PinnedReloads, GroupByPinner
VARIABLES conns,          \* @connections
          owner,          \* AbstractAdapter#owner, None when not in use
          avail,          \* @available, the queue's elements
          lease,          \* @leases: the connection in each thread's Lease
          stale,          \* the Lease a thread looked up was dropped by @leases.clear
          pc,             \* where each thread is
          loc,            \* the connection a client has in hand
          tmp,            \* the connection bulk_make_new_connections has in hand
          reapSet,        \* stale_connections of a thread inside #reap
          bulk,           \* connections bulk_make_new_connections still has to make
          alive,          \* Thread#alive?
          nowConnecting,  \* @now_connecting
          blocking,       \* @threads_blocking_new_connections
          reaperLock,     \* the thread holding @reaper_lock
          gop,            \* the group operation that thread runs, or the reaper's stage
          newly,          \* newly_checked_out of that operation
          err,            \* an error raised by lease, expire, steal! or checkout
          maintaining,    \* @maintaining
          visited,        \* connections_visited of a thread inside sequential_maintenance
          pinned,         \* @pinned_connection
          pinner,         \* the thread that pinned it
          collected,      \* collected_conns.size of the group operation
          plock,          \* the thread inside the pinned connection's lock
          mon,            \* a thread that waits for that lock with the pool's monitor
          depth,          \* @pinned_connections_depth
          discarded       \* discarded?
base == <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
          nowConnecting, blocking, reaperLock, gop, newly, err>>
ext == <<maintaining, visited, pinned, pinner, collected>>
ext2 == <<plock, mon, depth, discarded>>
vars == <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
          nowConnecting, blocking, reaperLock, gop, newly, err,
          maintaining, visited, pinned, pinner, collected,
          plock, mon, depth, discarded>>

Threads == Clients \cup {Reaper} \cup Workers
MaintOn == SyncMaint \/ Workers # {}
Min(a, b) == IF a < b THEN a ELSE b
Sym == Permutations(Clients) \cup Permutations(Conns)

Init == /\ conns = {} /\ avail = {}
        /\ owner = [c \in Conns |-> None]
        /\ lease = [t \in Threads |-> None]
        /\ stale = [t \in Threads |-> FALSE]
        /\ pc = [t \in Threads |-> "idle"]
        /\ loc = [t \in Threads |-> None]
        /\ tmp = [t \in Threads |-> None]
        /\ reapSet = [t \in Threads |-> {}]
        /\ bulk = [t \in Threads |-> 0]
        /\ alive = [t \in Threads |-> TRUE]
        /\ nowConnecting = 0 /\ blocking = 0
        /\ reaperLock = None /\ gop = "none" /\ newly = {} /\ err = ""
        /\ maintaining = 0 /\ visited = [t \in Threads |-> {}]
        /\ pinned = None /\ pinner = None /\ collected = 0
        /\ plock = None /\ mon = None /\ depth = 0 /\ discarded = FALSE

\* --- the queue (connection_pool/queue.rb) ---
Waiters == {t \in Threads : pc[t] \in {"waiting", "woken", "expired"}}
NumWaiting == Cardinality(Waiters)                    \* @num_waiting
CanPoll == Cardinality(avail) > NumWaiting            \* can_remove_no_wait?
IsGroup(t) == reaperLock = t /\ t # Reaper
ForcedOp == gop \in {"disconnect!", "clear!"}

\* @cond.signal: wakes one thread in @cond.wait, the group operation's thread
\* first (BiasableQueue), which compares Thread.current with the context and so
\* prefers nobody under fiber isolation. The result is the set of possible new
\* `pc`s.
SignalOne(p) ==
  LET W == {t \in Threads : p[t] = "waiting"}
      B == {t \in W : IsGroup(t)}
  IN IF W = {} THEN {p}
     ELSE {[p EXCEPT ![t] = "woken"] : t \in (IF B # {} /\ ~FiberIsolation THEN B ELSE W)}
RECURSIVE SignalN(_, _)
SignalN(p, n) == IF n = 0 THEN {p} ELSE UNION {SignalN(q, n - 1) : q \in SignalOne(p)}

CanConnect == blocking = 0 /\ Cardinality(conns) + nowConnecting < Max
DeadOwned == {c \in conns : owner[c] # None /\ ~alive[owner[c]]}
\* steal! takes the connection out of its owner's Lease, and only that one
Unlease(S) == [u \in Threads |-> IF lease[u] \in S /\ owner[lease[u]] = u THEN None ELSE lease[u]]

\* --- a client: lease_connection / with_connection, then release_connection ---
StartLease(t) ==                                      \* lease = connection_lease
  /\ pc[t] = "idle"
  /\ pc' = [pc EXCEPT ![t] = IF pinned # None THEN "pin_co" ELSE "poll1"]  \* unless @pinned_connection
  /\ stale' = [stale EXCEPT ![t] = FALSE]
  /\ UNCHANGED <<conns, owner, avail, lease, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* @available.poll, ConnectionLeasingQueue leases what it returns
Poll(t) ==
  /\ pc[t] \in {"poll1", "poll2", "wait"}
  /\ IF CanPoll
       THEN \E c \in avail :
              /\ avail' = avail \ {c}
              /\ owner' = [owner EXCEPT ![c] = t]
              /\ loc' = [loc EXCEPT ![t] = c]
              /\ pc' = [pc EXCEPT ![t] = "store"]
       ELSE /\ pc' = [pc EXCEPT ![t] = CASE pc[t] = "poll1" -> IF MaintOn THEN "bg1" ELSE "new1"
                                         [] pc[t] = "poll2" -> IF MaintOn THEN "bg2" ELSE "new2"
                                         [] pc[t] = "wait"  -> "waiting"]
            /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* try_to_queue_for_background_connection: wait for a connection that is
\* under maintenance instead of making one
Bg(t) ==
  /\ pc[t] \in {"bg1", "bg2"}
  /\ IF maintaining > NumWaiting
       THEN IF CanPoll
              THEN \E c \in avail :
                     /\ avail' = avail \ {c}
                     /\ owner' = [owner EXCEPT ![c] = t]
                     /\ loc' = [loc EXCEPT ![t] = c]
                     /\ pc' = [pc EXCEPT ![t] = "store"]
              ELSE /\ pc' = [pc EXCEPT ![t] = "waiting"]
                   /\ UNCHANGED <<avail, owner, loc>>
       ELSE /\ pc' = [pc EXCEPT ![t] = IF pc[t] = "bg1" THEN "new1" ELSE "new2"]
            /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* try_to_checkout_new_connection, its first critical section. The second
\* attempt is followed by @available.poll(checkout_timeout) in a critical
\* section of its own; AtomicWait joins the two.
TryNew(t) ==
  /\ pc[t] \in {"new1", "new2"}
  /\ IF CanConnect
       THEN /\ nowConnecting' = nowConnecting + 1
            /\ pc' = [pc EXCEPT ![t] = "connect"]
            /\ UNCHANGED <<avail, owner, loc>>
       ELSE /\ UNCHANGED nowConnecting
            /\ IF pc[t] = "new2" /\ AtomicWait /\ CanPoll
                 THEN \E c \in avail :
                        /\ avail' = avail \ {c}
                        /\ owner' = [owner EXCEPT ![c] = t]
                        /\ loc' = [loc EXCEPT ![t] = c]
                        /\ pc' = [pc EXCEPT ![t] = "store"]
                 ELSE /\ pc' = [pc EXCEPT ![t] = IF pc[t] = "new1" THEN "reap"
                                                   ELSE IF AtomicWait THEN "waiting"
                                                   ELSE "wait"]
                      /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err>>

\* ... and its second: adopt_connection and conn.lease, or the connect raised
Connect(t) ==
  /\ pc[t] = "connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \/ \E c \in Conns \ conns :
          /\ conns' = conns \cup {c}
          /\ owner' = [owner EXCEPT ![c] = t]
          /\ loc' = [loc EXCEPT ![t] = c]
          /\ pc' = [pc EXCEPT ![t] = "store"]
     \/ /\ ConnectMayFail
        /\ pc' = [pc EXCEPT ![t] = "idle"]
        /\ UNCHANGED <<conns, owner, loc>>
  /\ UNCHANGED <<avail, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err>>

\* lease.connection = checkout, on the Lease looked up before the checkout
Store(t) ==
  /\ pc[t] = "store"
  /\ lease' = IF stale[t] /\ ~FixLease THEN lease ELSE [lease EXCEPT ![t] = loc[t]]
  /\ stale' = [stale EXCEPT ![t] = FALSE]
  /\ pc' = [pc EXCEPT ![t] = "holding"]
  /\ UNCHANGED <<conns, owner, avail, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* release_connection: connection_lease.release ...
Release(t) ==
  /\ pc[t] = "holding"
  /\ pc' = [pc EXCEPT ![t] = IF lease[t] = None THEN "idle" ELSE "checkin"]
  /\ loc' = [loc EXCEPT ![t] = lease[t]]
  /\ lease' = [lease EXCEPT ![t] = None]
  /\ UNCHANGED <<conns, owner, avail, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* ... then checkin: conn.expire and @available.add
Checkin(t) ==
  /\ pc[t] = "checkin"
  /\ IF loc[t] = pinned                               \* return if @pinned_connection.equal?(conn)
       THEN /\ loc' = [loc EXCEPT ![t] = None]
            /\ pc' = [pc EXCEPT ![t] = "idle"]
            /\ UNCHANGED <<owner, avail, err>>
       ELSE IF owner[loc[t]] = t
       THEN /\ owner' = [owner EXCEPT ![loc[t]] = None]
            /\ avail' = avail \cup {loc[t]}
            /\ loc' = [loc EXCEPT ![t] = None]
            /\ pc' \in SignalOne([pc EXCEPT ![t] = "idle"])
            /\ UNCHANGED err
       ELSE err' = "Cannot expire connection" /\ UNCHANGED <<owner, avail, loc, pc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly>>

\* the thread ends without returning its connection. A fiber that is abandoned
\* while it is suspended does not end: it stays alive?.
Die(t) ==
  /\ pc[t] = "holding"
  /\ ~(pinned # None /\ t = pinner)
  /\ Cardinality({u \in Threads : pc[u] = "dead"}) < MaxDead
  /\ alive' = IF FiberIsolation THEN alive ELSE [alive EXCEPT ![t] = FALSE]
  /\ pc' = [pc EXCEPT ![t] = "dead"]
  /\ loc' = [loc EXCEPT ![t] = None]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* --- Queue#wait_poll ---
Expire(t) ==                                          \* the timeout passes
  /\ pc[t] = "waiting"
  /\ pc' = [pc EXCEPT ![t] = "expired"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* back from @cond.wait with the monitor: `return remove if any?`, else raise
\* ConnectionTimeoutError once the time is up, else wait again
Wake(t) ==
  /\ pc[t] \in {"woken", "expired"}
  /\ IF avail # {}
       THEN \E c \in avail :
              /\ avail' = avail \ {c}
              /\ owner' = [owner EXCEPT ![c] = t]
              /\ IF IsGroup(t)
                   THEN /\ newly' = newly \cup {c}
                        /\ collected' = collected + 1
                        /\ pc' = [pc EXCEPT ![t] = "g_loop"]
                        /\ UNCHANGED loc
                   ELSE /\ loc' = [loc EXCEPT ![t] = c]
                        /\ pc' = [pc EXCEPT ![t] = "store"]
                        /\ UNCHANGED <<newly, collected>>
       \* a forced group operation gives up and goes on with what it has
       ELSE /\ pc' = [pc EXCEPT ![t] =
                        IF pc[t] = "woken" THEN "waiting"
                        ELSE IF IsGroup(t) THEN (IF ForcedOp THEN "g_work" ELSE "g_fail")
                        ELSE "idle"]
            /\ UNCHANGED <<avail, owner, loc, newly, collected>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err,
                 maintaining, visited, pinned, pinner>>

\* --- reap, from acquire_connection or from the reaper thread ---
Reap(t) ==                                            \* steal! from dead owners
  /\ pc[t] = "reap"
  /\ owner' = [c \in Conns |-> IF c \in DeadOwned THEN t ELSE owner[c]]
  /\ lease' = Unlease(DeadOwned)
  /\ reapSet' = [reapSet EXCEPT ![t] = DeadOwned]
  /\ pc' = [pc EXCEPT ![t] = "reaping"]
  /\ UNCHANGED <<conns, avail, stale, loc, tmp, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

Reaping(t) ==
  /\ pc[t] = "reaping"
  /\ IF reapSet[t] = {}
       THEN /\ pc' = [pc EXCEPT ![t] = IF t = Reaper THEN "flush" ELSE "poll2"]
            /\ UNCHANGED <<conns, owner, avail, reapSet, bulk, reaperLock>>
       ELSE \E c \in reapSet[t] :
              \/ /\ owner[c] = t                              \* reset!, checkin
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ IF c = pinned
                      THEN UNCHANGED <<owner, avail, pc>>
                      ELSE /\ owner' = [owner EXCEPT ![c] = None]
                           /\ avail' = avail \cup {c}
                           /\ pc' \in SignalOne(pc)
                 /\ UNCHANGED <<conns, bulk, reaperLock>>
              \/ /\ conns' = conns \ {c}                      \* remove
                 /\ owner' = [owner EXCEPT ![c] = IF @ = t THEN None ELSE @]
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ IF NumWaiting > maintaining               \* needs_new_connection
                      THEN /\ bulk' = [bulk EXCEPT ![t] = 1]
                           /\ pc' = [pc EXCEPT ![t] = "mk_reserve"]
                      ELSE UNCHANGED <<bulk, pc>>
                 /\ avail' = avail \ {c}
                 /\ UNCHANGED reaperLock
              \/ /\ ~FixReap                                  \* reset! raises out of reap
                 /\ reapSet' = [reapSet EXCEPT ![t] = {}]
                 /\ pc' = [pc EXCEPT ![t] = "idle"]
                 /\ reaperLock' = IF reaperLock = t THEN None ELSE reaperLock
                 /\ UNCHANGED <<conns, owner, avail, bulk>>
  /\ UNCHANGED <<lease, stale, loc, tmp, alive, nowConnecting, blocking, gop, newly, err>>

\* the reaper's next stage: prepopulate, then the maintenance work
AfterPrepopulate == IF SyncMaint THEN "m_pick" ELSE "r_unlock"
AfterFlush == IF MinConns > 0 THEN "pp" ELSE AfterPrepopulate

\* --- bulk_make_new_connections: try_to_checkout_new_connection, checkin ---
MkNext(t, p, n) == [p EXCEPT ![t] = IF n > 0 THEN "mk_reserve"
                                   ELSE IF IsGroup(t) THEN "g_unlock"
                                   ELSE IF t = Reaper /\ gop = "flush" THEN AfterFlush
                                   ELSE IF t = Reaper /\ gop = "prepopulate" THEN "pp_loop"
                                   ELSE "reaping"]
MkReserve(t) ==
  /\ pc[t] = "mk_reserve"
  /\ IF CanConnect
       THEN /\ nowConnecting' = nowConnecting + 1
            /\ pc' = [pc EXCEPT ![t] = "mk_connect"]
            /\ UNCHANGED bulk
       ELSE /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
            /\ pc' = MkNext(t, pc, bulk[t] - 1)
            /\ UNCHANGED nowConnecting
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, alive,
                 blocking, reaperLock, gop, newly, err>>

MkConnect(t) ==
  /\ pc[t] = "mk_connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \/ \E c \in Conns \ conns :
          /\ conns' = conns \cup {c}
          /\ owner' = [owner EXCEPT ![c] = t]
          /\ tmp' = [tmp EXCEPT ![t] = c]
          /\ pc' = [pc EXCEPT ![t] = "mk_checkin"]
          /\ UNCHANGED bulk
     \/ /\ ConnectMayFail                              \* reported, the loop goes on
        /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
        /\ pc' = MkNext(t, pc, bulk[t] - 1)
        /\ UNCHANGED <<conns, owner, tmp>>
  /\ UNCHANGED <<avail, lease, stale, loc, reapSet, alive,
                 blocking, reaperLock, gop, newly, err>>

MkCheckin(t) ==
  /\ pc[t] = "mk_checkin"
  /\ tmp' = [tmp EXCEPT ![t] = None]
  /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
  /\ IF owner[tmp[t]] = t
       THEN /\ owner' = [owner EXCEPT ![tmp[t]] = None]
            /\ avail' = avail \cup {tmp[t]}
            /\ pc' \in SignalOne(MkNext(t, pc, bulk[t] - 1))
       ELSE /\ pc' = MkNext(t, pc, bulk[t] - 1)         \* stolen: expire raises, reported
            /\ UNCHANGED <<owner, avail>>
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* --- the reaper thread: pool.reaper_lock { pool.reap; pool.flush } ---
RStart ==
  /\ pc[Reaper] = "idle" /\ reaperLock = None
  /\ reaperLock' = Reaper
  /\ pc' = [pc EXCEPT ![Reaper] = "reap"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, gop, newly, err>>

ClientsQuiet == \A t \in Clients : pc[t] \in {"idle", "holding", "dead"}
\* FlushTopUp: bulk_make_new_connections for the waiting threads, still under
\* the reaper lock
Flush ==
  /\ pc[Reaper] = "flush"
  /\ \E F \in SUBSET {c \in conns : owner[c] = None} :
       LET need == IF FlushTopUp THEN Min(Cardinality(F), NumWaiting) ELSE 0
       IN /\ F # {} => IdleTimeoutZero \/ ClientsQuiet
          \* idles_to_retain, unless everything is flushed
          /\ ~IdleTimeoutZero => Cardinality(conns \ F) >= Min(MinConns, Cardinality(conns))
          /\ conns' = conns \ F
          /\ avail' = avail \ F
          /\ IF need > 0
               THEN /\ bulk' = [bulk EXCEPT ![Reaper] = need]
                    /\ gop' = "flush"
                    /\ pc' = [pc EXCEPT ![Reaper] = "mk_reserve"]
                    /\ UNCHANGED reaperLock
               ELSE IF AfterFlush = "r_unlock"
               THEN /\ reaperLock' = None
                    /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
                    /\ UNCHANGED <<bulk, gop>>
               ELSE /\ pc' = [pc EXCEPT ![Reaper] = AfterFlush]
                    /\ UNCHANGED <<bulk, gop, reaperLock>>
  /\ UNCHANGED <<owner, lease, stale, loc, tmp, reapSet, alive,
                 nowConnecting, blocking, newly, err>>

RUnlock ==
  /\ pc[Reaper] = "r_unlock"
  /\ reaperLock' = None /\ gop' = "none"
  /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, newly, err>>

\* prepopulate: while new_conn = try_to_checkout_new_connection { @connections.size < @min_connections }
Prepopulate ==
  /\ pc[Reaper] \in {"pp", "pp_loop"}
  /\ \/ /\ pc[Reaper] = "pp"                          \* return unless @activated
        /\ pc' = [pc EXCEPT ![Reaper] = AfterPrepopulate]
        /\ UNCHANGED <<nowConnecting, bulk, gop>>
     \/ IF CanConnect /\ Cardinality(conns) < MinConns
          THEN /\ nowConnecting' = nowConnecting + 1
               /\ bulk' = [bulk EXCEPT ![Reaper] = 1]
               /\ gop' = "prepopulate"
               /\ pc' = [pc EXCEPT ![Reaper] = "mk_connect"]
          ELSE /\ pc' = [pc EXCEPT ![Reaper] = AfterPrepopulate]
               /\ UNCHANGED <<nowConnecting, bulk, gop>>
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, alive,
                 blocking, reaperLock, newly, err>>

\* --- sequential_maintenance: retire_old_connections, keep_alive, preconnect ---
\* They differ in the idle connection they pick and in what they do to it
\* outside the monitor, so they are one pass here. The reaper thread runs it
\* under the reaper lock (SyncMaint), an executor thread without it.
WStart(w) ==                                          \* @async_executor.post(&perform_work)
  /\ pc[w] = "idle"
  /\ pc' = [pc EXCEPT ![w] = "m_pick"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* perform_work picks a connection: checkout_for_maintenance
MPick(m) ==
  /\ pc[m] = "m_pick"
  /\ \/ \E c \in {d \in conns : owner[d] = None} \ visited[m] :
          /\ owner' = [owner EXCEPT ![c] = m]
          /\ avail' = avail \ {c}
          /\ tmp' = [tmp EXCEPT ![m] = c]
          /\ maintaining' = maintaining + 1
          /\ visited' = [visited EXCEPT ![m] = @ \cup {c}]
          /\ pc' = [pc EXCEPT ![m] = "m_work"]
     \/ /\ visited' = [visited EXCEPT ![m] = {}]       \* no candidate is left
        /\ pc' = [pc EXCEPT ![m] = IF m = Reaper THEN "r_unlock" ELSE "idle"]
        /\ UNCHANGED <<owner, avail, tmp, maintaining>>
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, pinned, pinner, collected>>

\* return_from_maintenance: conn.expire(false), @available.add_back, @maintaining -= 1.
\* expire raises when the connection was stolen, before the count goes down.
MReturn(m) ==
  /\ pc[m] = "m_work"
  /\ tmp' = [tmp EXCEPT ![m] = None]
  /\ IF owner[tmp[m]] = m
       THEN /\ owner' = [owner EXCEPT ![tmp[m]] = None]
            /\ avail' = avail \cup {tmp[m]}
            /\ maintaining' = maintaining - 1
            /\ pc' \in SignalOne([pc EXCEPT ![m] = "m_pick"])
            /\ UNCHANGED visited
       ELSE /\ pc' = [pc EXCEPT ![m] = IF m = Reaper THEN "r_unlock" ELSE "idle"]
            /\ visited' = [visited EXCEPT ![m] = {}]
            /\ UNCHANGED <<owner, avail, maintaining>>
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, pinned, pinner, collected>>

\* --- pin_connection! and unpin_connection!, as transactional tests use them ---
\* The thread pins the connection it leases. Nested pins are not modelled.
Pin(t) ==
  /\ Pinning /\ pinned = None
  /\ pc[t] = "holding" /\ lease[t] = loc[t] /\ owner[loc[t]] = t
  /\ (GroupWhilePinned /\ ~PinStable) \/ reaperLock \in {None, Reaper}
  /\ pinned' = loc[t] /\ pinner' = t
  /\ UNCHANGED <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 maintaining, visited, collected>>

\* checkout with a pinned connection: @pinned_connection.lock.synchronize {
\* synchronize { ... } }, the connection's lock first (PinLock), then the
\* pool's monitor. When the connection was unpinned while the thread waited
\* for its lock, it goes on to acquire_connection.
PinEnter(t) ==
  /\ pc[t] = "pin_in"
  /\ IF pinned # None
       THEN /\ conns' = conns \cup {pinned}
            /\ loc' = [loc EXCEPT ![t] = pinned]
            /\ pc' = [pc EXCEPT ![t] = "store"]
            /\ UNCHANGED err
       ELSE /\ pc' = [pc EXCEPT ![t] = "poll1"]
            /\ UNCHANGED <<conns, loc, err>>
  /\ UNCHANGED <<owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly>>

Borrowing(u) == \/ pc[u] \in {"pin_co", "pin_in"}
                \/ lease[u] = pinned
                \/ pc[u] \in {"store", "holding", "checkin"} /\ loc[u] = pinned

\* unpin_connection!, outside the monitor: @pinned_connection = nil, steal!
Unpin(t) ==
  /\ pinned # None /\ t = pinner /\ pc[t] \in {"idle", "holding"}
  /\ Quiesce => \A u \in Clients \ {t} : ~Borrowing(u)
  /\ PinStable => reaperLock \in {None, Reaper}
  /\ owner' = [owner EXCEPT ![pinned] = t]
  /\ lease' = [u \in Threads |-> IF u # t /\ lease[u] = pinned /\ owner[pinned] = u
                                   THEN None ELSE lease[u]]
  /\ tmp' = [tmp EXCEPT ![t] = pinned]
  /\ pinned' = None
  /\ pc' = [pc EXCEPT ![t] = "unpin"]
  /\ UNCHANGED <<conns, avail, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err,
                 maintaining, visited, pinner, collected>>

\* ... then its checkin(connection)
Unpinned(t) ==
  /\ pc[t] = "unpin"
  /\ owner' = [owner EXCEPT ![tmp[t]] = None]
  /\ avail' = avail \cup {tmp[t]}
  /\ lease' = [lease EXCEPT ![t] = IF @ = tmp[t] THEN None ELSE @]
  /\ loc' = [loc EXCEPT ![t] = None]
  /\ tmp' = [tmp EXCEPT ![t] = None]
  /\ pc' \in SignalOne([pc EXCEPT ![t] = "idle"])
  /\ UNCHANGED <<conns, stale, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err>>

\* --- disconnect and clear_reloadable_connections, and their forced variants ---
\* @reaper_lock.synchronize { with_new_connections_blocked { ... } }
GStart(t, op) ==
  /\ pc[t] \in {"idle", "holding"} /\ reaperLock = None
  /\ op \in {"disconnect!", "clear!"} => Forced
  /\ pinned # None => GroupWhilePinned /\ (GroupByPinner => t = pinner)
  /\ reaperLock' = t /\ gop' = op /\ newly' = {}
  /\ blocking' = blocking + 1
  /\ pc' = [pc EXCEPT ![t] = "g_reap"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, err>>

\* reap called with the monitor held runs in one critical section, and its
\* `remove` cannot make new connections while they are blocked
ReapInline(t, next) ==
  \E K \in SUBSET DeadOwned :
    /\ conns' = conns \ (DeadOwned \ K)
    \* the checkin of the pinned connection does nothing: the reaping thread keeps it
    /\ owner' = [c \in Conns |-> IF c \in DeadOwned
                                   THEN (IF c = pinned /\ c \in K THEN t ELSE None)
                                   ELSE owner[c]]
    /\ avail' = avail \cup (K \ {pinned})
    /\ lease' = Unlease(DeadOwned)
    /\ pc' \in SignalN([pc EXCEPT ![t] = next], Cardinality(K \ {pinned}))

\* attempt_to_checkout_all_existing_connections: reap, then collected_conns
\* starts with the connections the thread owns
GReap(t) ==
  /\ pc[t] = "g_reap"
  /\ ReapInline(t, "g_loop")
  /\ collected' = Cardinality({c \in conns' : owner'[c] = t \/ (CountPinnedOnce /\ c = pinned)})
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 maintaining, visited, pinned, pinner>>

\* one round of its loop: done when it collected as many connections as the
\* pool has, or checkout_for_exclusive_access. With a pinned connection every
\* checkout returns that one, and each counts.
GLoop(t) ==
  /\ pc[t] = "g_loop"
  /\ IF collected = Cardinality(conns) /\ nowConnecting = 0
       THEN /\ pc' = [pc EXCEPT ![t] = "g_work"]
            /\ UNCHANGED <<conns, owner, avail, lease, newly, collected>>
       ELSE IF pinned # None /\ ~CountPinnedOnce
         THEN /\ conns' = conns \cup {pinned}
              /\ collected' = Min(collected + 1, Max + 1)   \* past Max it never ends
              /\ UNCHANGED <<owner, avail, lease, newly, pc>>
       ELSE IF CanPoll
         THEN \E c \in avail :
                /\ avail' = avail \ {c}
                /\ owner' = [owner EXCEPT ![c] = t]
                /\ newly' = newly \cup {c}
                /\ collected' = collected + 1
                /\ UNCHANGED <<conns, lease, pc>>
       \* try_to_queue_for_background_connection waits, before any reap
       ELSE IF MaintOn /\ maintaining > NumWaiting
         THEN /\ pc' = [pc EXCEPT ![t] = "waiting"]
              /\ UNCHANGED <<conns, owner, avail, lease, newly, collected>>
         \* acquire_connection goes on under the monitor: reap, poll again,
         \* and wait when that gave nothing
         ELSE \E K \in SUBSET DeadOwned :
                LET av == avail \cup K
                    freed == [c \in Conns |-> IF c \in DeadOwned THEN None ELSE owner[c]]
                IN /\ conns' = conns \ (DeadOwned \ K)
                   /\ lease' = Unlease(DeadOwned)
                   /\ IF Cardinality(av) > NumWaiting
                        THEN \E c \in av :
                               /\ avail' = av \ {c}
                               /\ owner' = [freed EXCEPT ![c] = t]
                               /\ newly' = newly \cup {c}
                               /\ collected' = collected + 1
                               /\ pc' \in SignalN(pc, Cardinality(K))
                        ELSE /\ avail' = av
                             /\ owner' = freed
                             /\ pc' \in {[q EXCEPT ![t] = "waiting"] : q \in SignalN(pc, Cardinality(K))}
                             /\ UNCHANGED <<newly, collected>>
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err,
                 maintaining, visited, pinned, pinner>>

\* the block: every connection in use is stolen and checked in, then dropped.
\* Checking in the pinned connection does nothing: the thread keeps it.
GWork(t) ==
  /\ pc[t] = "g_work"
  /\ owner' = [c \in Conns |-> IF c \in conns /\ c = pinned THEN t
                                 ELSE IF c \in conns THEN None ELSE owner[c]]
  /\ avail' = {}
  /\ pc' \in SignalN([pc EXCEPT ![t] = "g_ensure"],
                      Cardinality({c \in conns : owner[c] # None} \ {pinned}))
  /\ IF gop \in {"disconnect", "disconnect!"}
       THEN /\ conns' = IF pinned # None THEN {pinned} ELSE {}
            /\ lease' = [u \in Threads |-> None]                 \* @leases.clear
            /\ stale' = [u \in Threads |->
                           u \in Clients /\ u # t /\ pc[u] \notin {"idle", "holding", "dead"}]
       ELSE /\ \E R \in SUBSET (conns \ {pinned}) :                \* requires_reloading?
                 conns' = conns \ (R \cup (IF PinnedReloads THEN {pinned} ELSE {}))
            \* steal! clears the lease of another owner, checkin the caller's
            \* own, unless that is the pinned connection
            /\ lease' = [u \in Threads |->
                           IF /\ lease[u] \in conns
                              /\ \/ u # t /\ owner[lease[u]] = u
                                 \/ u = t /\ lease[u] # pinned
                             THEN None ELSE lease[u]]
            /\ UNCHANGED stale
  /\ UNCHANGED <<loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* ExclusiveConnectionTimeoutError: check in what this call checked out
GFail(t) ==
  /\ pc[t] = "g_fail"
  /\ IF newly = {}
       THEN /\ pc' = [pc EXCEPT ![t] = "g_ensure"]
            /\ UNCHANGED <<owner, avail, newly>>
       ELSE \E c \in newly :
              /\ owner' = [owner EXCEPT ![c] = None]
              /\ avail' = avail \cup {c}
              /\ newly' = newly \ {c}
              /\ pc' \in SignalOne(pc)
  /\ UNCHANGED <<conns, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err>>

\* the ensure of with_new_connections_blocked
GEnsure(t) ==
  /\ pc[t] = "g_ensure"
  /\ blocking' = blocking - 1
  /\ LET idle == {c \in conns : owner[c] = None}
         need == IF NumWaiting > Cardinality(idle) THEN NumWaiting - Cardinality(idle) ELSE 0
     IN /\ avail' = idle
        /\ bulk' = [bulk EXCEPT ![t] = need]
        /\ pc' \in SignalN(MkNext(t, pc, need), Cardinality(idle))
  /\ UNCHANGED <<conns, owner, lease, stale, loc, tmp, reapSet, alive,
                 nowConnecting, reaperLock, gop, newly, err>>

GUnlock(t) ==
  /\ pc[t] = "g_unlock"
  /\ reaperLock' = None /\ gop' = "none" /\ newly' = {}
  /\ pc' = [pc EXCEPT ![t] = IF lease[t] = None THEN "idle" ELSE "holding"]
  /\ loc' = [loc EXCEPT ![t] = lease[t]]
  /\ collected' = 0
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, err, maintaining, visited, pinned, pinner>>

\* --- the pinned connection's lock, nested pins, discard! ---
\* Every other action needs the monitor, and a pool that is not discarded.
Free == mon = None /\ ~discarded

PinLock(t) ==
  /\ Free /\ pc[t] = "pin_co" /\ plock = None
  /\ plock' = t
  /\ pc' = [pc EXCEPT ![t] = "pin_in"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext,
                 mon, depth, discarded>>

Unlock(t) == plock' = IF plock = t THEN None ELSE plock

\* pin_connection! on a pool that is pinned: the connection goes back into
\* @connections when it is not there, the depth goes up, and before
\* 9dbbff98885 the connection got a new lock, whoever was inside the old one
NestedPin(t) ==
  /\ Free /\ Pinning /\ pinned # None /\ t = pinner /\ depth = 1
  /\ pc[t] \in {"idle", "holding"}
  /\ conns' = conns \cup {pinned}
  /\ depth' = 2
  /\ plock' = IF KeepLock THEN plock ELSE None
  /\ UNCHANGED <<owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 ext, mon, discarded>>

\* unpin_connection! runs inside the connection's lock
UnpinA(t) ==
  /\ Free /\ plock = None /\ UNCHANGED <<mon, discarded>>
  /\ IF depth = 2
       THEN /\ t = pinner /\ pc[t] \in {"idle", "holding"}
            /\ depth' = 1
            /\ UNCHANGED <<base, ext, plock>>
       ELSE Unpin(t) /\ depth' = 0 /\ plock' = t

\* A group operation takes the pinned connection's lock while it has the
\* monitor: in checkout_for_exclusive_access, and in conn.disconnect!, which
\* disconnect calls on every connection and clear_reloadable_connections on
\* those that require reloading. Every other thread takes the lock first and
\* the monitor second.
NeedsLock(t) ==
  /\ pinned # None
  /\ \/ pc[t] = "g_loop" /\ ~CountPinnedOnce /\ ~(collected = Cardinality(conns) /\ nowConnecting = 0)
     \/ /\ pc[t] = "g_work" /\ pinned \in conns
        /\ gop \in {"disconnect", "disconnect!"} \/ PinnedReloads
Blocked(t) == NeedsLock(t) /\ plock \notin {None, t}
GBlock(t) ==
  /\ Free /\ IsGroup(t) /\ Blocked(t)
  /\ mon' = t
  /\ UNCHANGED <<base, ext, plock, depth, discarded>>
GResume(t) ==
  /\ mon = t /\ ~Blocked(t)
  /\ mon' = None
  /\ UNCHANGED <<base, ext, plock, depth, discarded>>

\* discard!: @connections = @available = @leases = nil
Discard(t) ==
  /\ Free /\ Discards /\ pc[t] \in {"idle", "holding"} /\ reaperLock = None
  /\ conns' = {} /\ avail' = {}
  /\ lease' = [u \in Threads |-> None]
  /\ discarded' = TRUE
  /\ UNCHANGED <<owner, stale, pc, loc, tmp, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, ext, plock, mon, depth>>

\* The second critical section of try_to_checkout_new_connection on a
\* discarded pool: conn.discard!, and the connection is not adopted. The
\* method still returns it. Nothing else is modelled on a discarded pool.
ConnectDiscarded(t) ==
  /\ discarded /\ pc[t] = "connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \E c \in Conns : loc' = [loc EXCEPT ![t] = c]
  /\ pc' = [pc EXCEPT ![t] = "store"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err, ext, ext2>>

\* the actions that leave maintaining, visited, pinned, pinner and collected alone
Plain ==
  \/ \E t \in Clients :
       \/ StartLease(t) \/ Poll(t) \/ Bg(t) \/ TryNew(t) \/ Connect(t) \/ Store(t)
       \/ Release(t) \/ Checkin(t) \/ Die(t) \/ Expire(t)
       \/ \E op \in {"disconnect", "clear", "disconnect!", "clear!"} : GStart(t, op)
       \/ GWork(t) /\ ~Blocked(t)
       \/ GFail(t) \/ GEnsure(t)
  \/ \E t \in Threads : Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
  \/ \E w \in Workers : WStart(w)
  \/ RStart \/ Flush \/ Prepopulate \/ RUnlock
Next ==
  \/ Free /\ Plain /\ UNCHANGED ext /\ UNCHANGED ext2
  \/ /\ Free /\ UNCHANGED ext2
     /\ \/ \E t \in Clients : Wake(t) \/ GReap(t) \/ GUnlock(t) \/ (GLoop(t) /\ ~Blocked(t))
        \/ \E m \in Workers \cup {Reaper} : MPick(m) \/ MReturn(m)
  \/ \E t \in Clients :
       \* the model has one lock: no pin while the last unpin is inside its own
       \/ Free /\ plock = None /\ Pin(t) /\ depth' = 1 /\ UNCHANGED <<plock, mon, discarded>>
       \/ NestedPin(t) \/ UnpinA(t) \/ PinLock(t)
       \/ Free /\ PinEnter(t) /\ Unlock(t) /\ UNCHANGED <<ext, mon, depth, discarded>>
       \/ Free /\ Unpinned(t) /\ Unlock(t) /\ UNCHANGED <<ext, mon, depth, discarded>>
       \/ GBlock(t) \/ GResume(t) \/ Discard(t) \/ ConnectDiscarded(t)
Spec == Init /\ [][Next]_vars

\* A thread that can take a step of its checkout takes it, and the clock runs:
\* a thread that keeps going back to wait reaches its timeout.
Checkout(t) ==
  \/ Free /\ Wake(t) /\ UNCHANGED ext2
  \/ /\ Free /\ UNCHANGED ext /\ UNCHANGED ext2
     /\ \/ Poll(t) \/ Bg(t) \/ TryNew(t) \/ Connect(t) \/ Store(t)
        \/ Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
  \/ PinLock(t)
  \/ Free /\ PinEnter(t) /\ Unlock(t) /\ UNCHANGED <<ext, mon, depth, discarded>>
FairSpec == Spec /\ \A t \in Clients :
              /\ WF_vars(Checkout(t))
              /\ SF_vars(Free /\ Expire(t) /\ UNCHANGED ext /\ UNCHANGED ext2)

\* The reaper thread gets the reaper lock again and again, and goes on.
ReaperSteps ==
  /\ Free /\ UNCHANGED ext /\ UNCHANGED ext2
  /\ \/ Reap(Reaper) \/ Reaping(Reaper) \/ Flush \/ Prepopulate \/ RUnlock
     \/ MkReserve(Reaper) \/ MkConnect(Reaper) \/ MkCheckin(Reaper)
GroupSteps(t) ==
  /\ Free /\ UNCHANGED ext2
  /\ \/ GReap(t) \/ GUnlock(t) \/ (GLoop(t) /\ ~Blocked(t))
     \/ UNCHANGED ext /\ ((GWork(t) /\ ~Blocked(t)) \/ GFail(t) \/ GEnsure(t))
ReaperSpec == FairSpec /\ SF_vars(Free /\ RStart /\ UNCHANGED ext /\ UNCHANGED ext2)
                       /\ WF_vars(ReaperSteps)
                       /\ \A t \in Clients : WF_vars(GroupSteps(t))

\* --- invariants ---
Holding(t) == pc[t] = "holding"

\* No connection is leased to two threads, but the pinned one, which is shared.
ExclusiveLease == \A t, u \in Clients :
                    Holding(t) /\ Holding(u) /\ t # u => loc[t] # loc[u] \/ loc[t] = pinned

\* The reaper and the group operations never take a connection in use: a
\* thread that holds a connection owns it, and the connection is in the pool.
\* The pinned connection is shared, and clear_reloadable_connections may take
\* it out of the pool until the next checkout puts it back.
HolderOwns == \A t \in Clients :
                Holding(t) /\ loc[t] # pinned => loc[t] \in conns /\ owner[loc[t]] = t

\* No lost connections: the pool knows what a thread holds, a thread that is
\* done owns nothing, and a connection nobody uses can be checked out.
LeaseRecorded == \A t \in Clients : Holding(t) => lease[t] = loc[t] \/ loc[t] = pinned
NoLeak == \A t \in Threads : pc[t] = "idle" => \A c \in conns : owner[c] = t => c = pinned
IdleIsAvailable == blocking = 0 => \A c \in conns : owner[c] = None => c \in avail
AvailIsIdle == avail \subseteq {c \in conns : owner[c] = None}
Capacity == Cardinality(conns) + nowConnecting <= Max

\* A checkout ends: the thread gets a connection or ConnectionTimeoutError.
\* A temporal property, checked under FairSpec.
CheckoutEnds == \A t \in Clients : pc[t] \in {"poll1", "pin_co"} ~> pc[t] \in {"holding", "idle"}

\* A thread never waits for its timeout while the pool could serve it: once
\* every other thread is at rest, nothing is available and the pool is full.
Quiescent == \A t \in Threads : pc[t] \in {"idle", "holding", "waiting", "dead"}
NoStrandedWaiter ==
  Quiescent => \A t \in Threads : pc[t] = "waiting" =>
                 /\ avail = {}
                 /\ IsGroup(t) \/ blocking > 0 \/ Cardinality(conns) = Max

NoPoolError == err = ""

\* @maintaining counts the connections that are under maintenance.
MaintainingCounts == maintaining = Cardinality({m \in Threads : pc[m] = "m_work"})

\* The pinned connection is in use and never in the queue, and a group
\* operation's loop ends.
PinnedHeld == pinned # None => owner[pinned] # None /\ pinned \notin avail
\* A group operation that does not force its way has every connection when it
\* goes on, and it never counts more connections than the pool can have. Once
\* it has, its loop cannot end: the count only grows.
GroupWaits == \A t \in Clients :
                IsGroup(t) /\ pc[t] = "g_work" /\ ~ForcedOp
                  => \A c \in conns : owner[c] = t \/ c = pinned
CollectedBounded == collected <= Max

\* A signal goes to a waiting group operation before any other thread, so it
\* is not left to its timeout behind the threads it shares the queue with.
\* BiasableQueue is what makes it so. A property of steps, not of states.
GroupSignalledFirst ==
  [][\A u \in Threads :
       pc[u] = "waiting" /\ pc'[u] = "woken" /\ ~IsGroup(u)
         => ~\E t \in Clients : IsGroup(t) /\ pc[t] = "waiting"]_vars

\* One thread at a time is inside the pinned connection's lock.
LockExcludes == Cardinality({t \in Clients : pc[t] \in {"pin_in", "unpin"}}) <= 1

\* No thread waits for the pinned connection's lock while it has the pool's
\* monitor. In this model whoever holds that lock needs the monitor next, so
\* such a wait never ends.
NoLockCycle == mon = None

\* discard! leaves the pool empty.
DiscardedIsEmpty == discarded => conns = {} /\ avail = {}
\* The connection a checkout returns is leased to the calling thread, or is
\* the pinned one.
CheckoutReturnsLeased ==
  \A t \in Clients : pc[t] = "store" => owner[loc[t]] = t \/ loc[t] = pinned

\* The connection of a thread that ended is taken back. A temporal property,
\* checked under ReaperSpec.
DeadReclaimed == \A t \in Clients :
                   (pc[t] = "dead" /\ \E c \in conns : owner[c] = t) ~> (\A c \in conns : owner[c] # t)
=============================================================================
