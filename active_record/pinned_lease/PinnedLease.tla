---------------------------- MODULE PinnedLease ----------------------------
(* Spike: lease/pin protocol of ActiveRecord::ConnectionAdapters::ConnectionPool
   as used by transactional system tests. Abstracts:
     pin_connection! / unpin_connection!      (connection_pool.rb)
     lease_connection / checkout / checkin    (connection_pool.rb)
     ExecutorHooks.complete                   (connection_pool.rb)
     AbstractAdapter#lease / #expire / #steal! (abstract_adapter.rb)
   Fix = FALSE is the code before rails/rails#60182, Fix = TRUE after.
   Quiesce = TRUE assumes no request is in flight when the test unpins. *)
EXTENDS FiniteSets
CONSTANTS Conns, Servers, T, None, Fix, Quiesce
VARIABLES owner, lease, pinned, txOpen, inReq, err
vars == <<owner, lease, pinned, txOpen, inReq, err>>

Init == /\ owner = [c \in Conns |-> None]
        /\ lease = [s \in Servers |-> None]
        /\ pinned = None /\ txOpen = FALSE
        /\ inReq = [s \in Servers |-> FALSE] /\ err = FALSE

\* --- test thread ---
Pin == /\ pinned = None
       /\ \E c \in Conns : /\ owner[c] = None
                           /\ owner' = [owner EXCEPT ![c] = T]
                           /\ pinned' = c
       /\ UNCHANGED <<lease, txOpen, inReq, err>>

BeginTx == pinned # None /\ ~txOpen /\ txOpen' = TRUE
           /\ UNCHANGED <<owner, lease, pinned, inReq, err>>
EndTx   == txOpen /\ txOpen' = FALSE
           /\ UNCHANGED <<owner, lease, pinned, inReq, err>>

\* steal! + checkin: the connection goes back to the pool unowned
Unpin == /\ pinned # None /\ ~txOpen
         /\ Quiesce => \A s \in Servers : ~inReq[s]
         /\ owner' = [owner EXCEPT ![pinned] = None]
         /\ pinned' = None
         /\ UNCHANGED <<lease, txOpen, inReq, err>>

\* --- server threads (executor.wrap around a request) ---
Start(s) == ~inReq[s] /\ inReq' = [inReq EXCEPT ![s] = TRUE]
            /\ UNCHANGED <<owner, lease, pinned, txOpen, err>>

Lease(s) == /\ inReq[s] /\ lease[s] = None
            /\ IF pinned # None
                 THEN lease' = [lease EXCEPT ![s] = pinned] /\ UNCHANGED owner
                 ELSE \E c \in Conns : /\ owner[c] = None
                                       /\ owner' = [owner EXCEPT ![c] = s]
                                       /\ lease' = [lease EXCEPT ![s] = c]
            /\ UNCHANGED <<pinned, txOpen, inReq, err>>

Complete(s) ==
  /\ inReq[s] /\ inReq' = [inReq EXCEPT ![s] = FALSE]
  /\ UNCHANGED <<pinned, txOpen>>
  /\ LET c == lease[s]
         joinableOpen == c = pinned /\ txOpen
         borrowed == c = pinned /\ owner[c] # s
         keep == joinableOpen /\ ~(Fix /\ borrowed)
     IN IF c = None \/ keep THEN UNCHANGED <<owner, lease, err>>
        ELSE /\ lease' = [lease EXCEPT ![s] = None]
             /\ IF c = pinned THEN UNCHANGED <<owner, err>>          \* checkin no-op
                ELSE IF owner[c] = s
                       THEN owner' = [owner EXCEPT ![c] = None] /\ UNCHANGED err
                       ELSE err' = TRUE /\ UNCHANGED owner           \* "Cannot expire connection"

Next == Pin \/ BeginTx \/ EndTx \/ Unpin
        \/ \E s \in Servers : Start(s) \/ Lease(s) \/ Complete(s)
Spec == Init /\ [][Next]_vars

\* A thread never holds a lease on a connection that is neither its own nor pinned.
LeaseOwned == \A s \in Servers :
                lease[s] # None => (owner[lease[s]] = s \/ lease[s] = pinned)
NoExpireError == ~err
=============================================================================
