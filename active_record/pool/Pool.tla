-------------------------------- MODULE Pool --------------------------------
(* Checkout, checkin, the reaper and the group operations of
   ActiveRecord::ConnectionAdapters::ConnectionPool, as of rails/rails
   ab3fa78e931. One step of the model is one critical section of the pool's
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
   IdleTimeoutZero lets `flush` take a connection the moment it is idle
   (`flush!`, `flush(0)`); otherwise it only runs while no client is in the
   middle of a checkout, since idle_timeout is far longer than a checkout. *)
EXTENDS Naturals, FiniteSets, TLC
CONSTANTS Clients, Reaper, Conns, None, Max, MaxDead,
          FixLease, FixReap, ConnectMayFail, IdleTimeoutZero, AtomicWait,
          FlushTopUp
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
          gop,            \* the group operation that thread runs, or "flush"
          newly,          \* newly_checked_out of that operation
          err             \* an ActiveRecordError raised by lease, expire or steal!
vars == <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
          nowConnecting, blocking, reaperLock, gop, newly, err>>

Threads == Clients \cup {Reaper}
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

\* --- the queue (connection_pool/queue.rb) ---
Waiters == {t \in Threads : pc[t] \in {"waiting", "woken", "expired"}}
NumWaiting == Cardinality(Waiters)                    \* @num_waiting
CanPoll == Cardinality(avail) > NumWaiting            \* can_remove_no_wait?
IsGroup(t) == reaperLock = t /\ t # Reaper

\* @cond.signal: wakes one thread in @cond.wait, the group operation's thread
\* first (BiasableQueue). The result is the set of possible new `pc`s.
SignalOne(p) ==
  LET W == {t \in Threads : p[t] = "waiting"}
      B == {t \in W : IsGroup(t)}
  IN IF W = {} THEN {p}
     ELSE {[p EXCEPT ![t] = "woken"] : t \in (IF B # {} THEN B ELSE W)}
RECURSIVE SignalN(_, _)
SignalN(p, n) == IF n = 0 THEN {p} ELSE UNION {SignalN(q, n - 1) : q \in SignalOne(p)}

CanConnect == blocking = 0 /\ Cardinality(conns) + nowConnecting < Max
DeadOwned == {c \in conns : owner[c] # None /\ ~alive[owner[c]]}
\* steal! takes the connection out of the previous owner's Lease
Unlease(S) == [u \in Threads |-> IF lease[u] \in S THEN None ELSE lease[u]]

\* --- a client: lease_connection / with_connection, then release_connection ---
StartLease(t) ==                                      \* lease = connection_lease
  /\ pc[t] = "idle"
  /\ pc' = [pc EXCEPT ![t] = "poll1"]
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
       ELSE /\ pc' = [pc EXCEPT ![t] = CASE pc[t] = "poll1" -> "new1"
                                         [] pc[t] = "poll2" -> "new2"
                                         [] pc[t] = "wait"  -> "waiting"]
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
  /\ IF owner[loc[t]] = t
       THEN /\ owner' = [owner EXCEPT ![loc[t]] = None]
            /\ avail' = avail \cup {loc[t]}
            /\ loc' = [loc EXCEPT ![t] = None]
            /\ pc' \in SignalOne([pc EXCEPT ![t] = "idle"])
            /\ UNCHANGED err
       ELSE err' = "Cannot expire connection" /\ UNCHANGED <<owner, avail, loc, pc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly>>

\* the thread ends without returning its connection
Die(t) ==
  /\ pc[t] = "holding"
  /\ Cardinality({u \in Threads : ~alive[u]}) < MaxDead
  /\ alive' = [alive EXCEPT ![t] = FALSE]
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
                        /\ pc' = [pc EXCEPT ![t] = "g_loop"]
                        /\ UNCHANGED loc
                   ELSE /\ loc' = [loc EXCEPT ![t] = c]
                        /\ pc' = [pc EXCEPT ![t] = "store"]
                        /\ UNCHANGED newly
       ELSE /\ pc' = [pc EXCEPT ![t] =
                        IF pc[t] = "woken" THEN "waiting"
                        ELSE IF IsGroup(t) THEN "g_fail" ELSE "idle"]
            /\ UNCHANGED <<avail, owner, loc, newly>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err>>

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
              \/ /\ owner' = [owner EXCEPT ![c] = None]       \* reset!, checkin
                 /\ avail' = avail \cup {c}
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ pc' \in SignalOne(pc)
                 /\ UNCHANGED <<conns, bulk, reaperLock>>
              \/ /\ conns' = conns \ {c}                      \* remove
                 /\ owner' = [owner EXCEPT ![c] = None]
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ IF NumWaiting > 0                         \* needs_new_connection
                      THEN /\ bulk' = [bulk EXCEPT ![t] = 1]
                           /\ pc' = [pc EXCEPT ![t] = "mk_reserve"]
                      ELSE UNCHANGED <<bulk, pc>>
                 /\ UNCHANGED <<avail, reaperLock>>
              \/ /\ ~FixReap                                  \* reset! raises out of reap
                 /\ reapSet' = [reapSet EXCEPT ![t] = {}]
                 /\ pc' = [pc EXCEPT ![t] = "idle"]
                 /\ reaperLock' = IF reaperLock = t THEN None ELSE reaperLock
                 /\ UNCHANGED <<conns, owner, avail, bulk>>
  /\ UNCHANGED <<lease, stale, loc, tmp, alive, nowConnecting, blocking, gop, newly, err>>

\* --- bulk_make_new_connections: try_to_checkout_new_connection, checkin ---
MkNext(t, p, n) == [p EXCEPT ![t] = IF n > 0 THEN "mk_reserve"
                                   ELSE IF IsGroup(t) THEN "g_unlock"
                                   ELSE IF t = Reaper /\ gop = "flush" THEN "r_unlock"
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
  /\ owner' = [owner EXCEPT ![tmp[t]] = None]
  /\ avail' = avail \cup {tmp[t]}
  /\ tmp' = [tmp EXCEPT ![t] = None]
  /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
  /\ pc' \in SignalOne(MkNext(t, pc, bulk[t] - 1))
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
          /\ conns' = conns \ F
          /\ avail' = avail \ F
          /\ IF need > 0
               THEN /\ bulk' = [bulk EXCEPT ![Reaper] = need]
                    /\ gop' = "flush"
                    /\ pc' = [pc EXCEPT ![Reaper] = "mk_reserve"]
                    /\ UNCHANGED reaperLock
               ELSE /\ reaperLock' = None
                    /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
                    /\ UNCHANGED <<bulk, gop>>
  /\ UNCHANGED <<owner, lease, stale, loc, tmp, reapSet, alive,
                 nowConnecting, blocking, newly, err>>

RUnlock ==
  /\ pc[Reaper] = "r_unlock"
  /\ reaperLock' = None /\ gop' = "none"
  /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, newly, err>>

\* --- disconnect and clear_reloadable_connections (the raising variants) ---
\* @reaper_lock.synchronize { with_new_connections_blocked { ... } }
GStart(t, op) ==
  /\ pc[t] \in {"idle", "holding"} /\ reaperLock = None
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
    /\ owner' = [c \in Conns |-> IF c \in DeadOwned THEN None ELSE owner[c]]
    /\ avail' = avail \cup K
    /\ lease' = Unlease(DeadOwned)
    /\ pc' \in SignalN([pc EXCEPT ![t] = next], Cardinality(K))

GReap(t) ==                                           \* attempt_to_checkout_all_existing_connections
  /\ pc[t] = "g_reap"
  /\ ReapInline(t, "g_loop")
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* one round of its loop: done, or checkout_for_exclusive_access
GLoop(t) ==
  /\ pc[t] = "g_loop"
  /\ IF (\A c \in conns : owner[c] = t) /\ nowConnecting = 0
       THEN /\ pc' = [pc EXCEPT ![t] = "g_work"]
            /\ UNCHANGED <<conns, owner, avail, lease, newly>>
       ELSE IF CanPoll
         THEN \E c \in avail :
                /\ avail' = avail \ {c}
                /\ owner' = [owner EXCEPT ![c] = t]
                /\ newly' = newly \cup {c}
                /\ UNCHANGED <<conns, lease, pc>>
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
                               /\ pc' \in SignalN(pc, Cardinality(K))
                        ELSE /\ avail' = av
                             /\ owner' = freed
                             /\ pc' \in {[q EXCEPT ![t] = "waiting"] : q \in SignalN(pc, Cardinality(K))}
                             /\ UNCHANGED newly
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err>>

\* the block: every connection is checked in, then dropped
GWork(t) ==
  /\ pc[t] = "g_work"
  /\ owner' = [c \in Conns |-> None]
  /\ avail' = {}
  /\ pc' \in SignalN([pc EXCEPT ![t] = "g_ensure"], Cardinality(conns))
  /\ IF gop = "disconnect"
       THEN /\ conns' = {}
            /\ lease' = [u \in Threads |-> None]                 \* @leases.clear
            /\ stale' = [u \in Threads |->
                           u \in Clients /\ u # t /\ pc[u] \notin {"idle", "holding", "dead"}]
       ELSE /\ \E R \in SUBSET conns : conns' = conns \ R         \* requires_reloading?
            /\ lease' = [lease EXCEPT ![t] = None]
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
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, err>>

Next ==
  \/ \E t \in Clients :
       \/ StartLease(t) \/ Poll(t) \/ TryNew(t) \/ Connect(t) \/ Store(t)
       \/ Release(t) \/ Checkin(t) \/ Die(t) \/ Expire(t) \/ Wake(t)
       \/ GStart(t, "disconnect") \/ GStart(t, "clear")
       \/ GReap(t) \/ GLoop(t) \/ GWork(t) \/ GFail(t) \/ GEnsure(t) \/ GUnlock(t)
  \/ \E t \in Threads : Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
  \/ RStart \/ Flush \/ RUnlock
Spec == Init /\ [][Next]_vars

\* A thread that can take a step of its checkout takes it, and the clock runs:
\* a thread that keeps going back to wait reaches its timeout.
Checkout(t) == \/ Poll(t) \/ TryNew(t) \/ Connect(t) \/ Store(t) \/ Wake(t)
               \/ Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
FairSpec == Spec /\ \A t \in Clients : WF_vars(Checkout(t)) /\ SF_vars(Expire(t))

\* --- invariants ---
Holding(t) == pc[t] = "holding"

\* No connection is leased to two threads.
ExclusiveLease == \A t, u \in Clients : Holding(t) /\ Holding(u) /\ t # u => loc[t] # loc[u]

\* The reaper and the group operations never take a connection in use: a
\* thread that holds a connection owns it, and the connection is in the pool.
HolderOwns == \A t \in Clients : Holding(t) => loc[t] \in conns /\ owner[loc[t]] = t

\* No lost connections: the pool knows what a thread holds, a thread that is
\* done owns nothing, and a connection nobody uses can be checked out.
LeaseRecorded == \A t \in Clients : Holding(t) => lease[t] = loc[t]
NoLeak == \A t \in Threads : pc[t] = "idle" => \A c \in conns : owner[c] # t
IdleIsAvailable == blocking = 0 => \A c \in conns : owner[c] = None => c \in avail
AvailIsIdle == avail \subseteq {c \in conns : owner[c] = None}
Capacity == Cardinality(conns) + nowConnecting <= Max

\* A checkout ends: the thread gets a connection or ConnectionTimeoutError.
\* A temporal property, checked under FairSpec.
CheckoutEnds == \A t \in Clients : pc[t] = "poll1" ~> pc[t] \in {"holding", "idle"}

\* A thread never waits for its timeout while the pool could serve it: once
\* every other thread is at rest, nothing is available and the pool is full.
Quiescent == \A t \in Threads : pc[t] \in {"idle", "holding", "waiting", "dead"}
NoStrandedWaiter ==
  Quiescent => \A t \in Threads : pc[t] = "waiting" =>
                 /\ avail = {}
                 /\ IsGroup(t) \/ blocking > 0 \/ Cardinality(conns) = Max

NoPoolError == err = ""
=============================================================================
