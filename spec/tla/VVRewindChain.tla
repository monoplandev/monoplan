--------------------------- MODULE VVRewindChain ---------------------------
(*
  Server rewind TOGETHER WITH the fork check's push rule. VVRewind.tla
  checked rewind under the old push rule (gap / duplicate / store);
  VVFork.tla checked the new one (a push must extend exactly from where
  the server stands, count and chain value) with a server that never
  goes backwards. This module is the two at once, and it is the only
  place a device uploads another device's ops: after a rewind it holds
  some the server lost.

  A device can only state a chain value it has. So:

    own peer      it keeps the value at every push end it ever made
                  (ends[d]), never pruned;
    other peers   it keeps the values the server has shown it, at the
                  positions they were shown for (seen[d][p]): the end
                  of every row header it received, and the server's
                  standing at every completed pull.

  A push is only possible when the device has the value at both ends of
  every span. The questions: after a rewind, can everybody still push
  what the server lost; and is anybody wrongly told they have forked?

  No device's own store goes backwards here (that is VVFork.tla), so
  two different ops never share an id, and a chain value is fully
  described by its position. The model tracks positions only.

  ASSUMED: a row's span for a peer is imported whole or not at all. The
  model's broadcasts arrive in any order, so it says this outright; on
  a real socket a row arrives after everything it was built on.

  Read VVSync.tla and VVRewind.tla first.
*)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Devices, MaxOps, MaxFaults

VARIABLES
  doc, known, deps, sv, rows,   \* as in VVSync
  online, faults,               \* as in VVRewind
  ends,     \* ends[d]    : positions of d's own peer it has a chain value for
  seen,     \* seen[d][p] : positions of peer p the server has shown d a value for
  cooked    \* cooked[d]  : d has concluded it forked, and stopped

vars == <<doc, known, deps, sv, rows, online, faults, ends, seen, cooked>>

Symmetry == Permutations(Devices)

Counter == 0..MaxOps
VV      == [Devices -> Counter]
Zero    == [p \in Devices |-> 0]
Row     == [peer : Devices, start : Counter, end : Counter]

Max(a, b)   == IF a >= b THEN a ELSE b
Leq(a, b)   == \A p \in Devices : a[p] <= b[p]
Closed(vv)  == \A p \in Devices : \A c \in 1..vv[p] : Leq(deps[p][c], vv)

\* Does d have the chain value of peer p at position n? Everyone has
\* the (empty) value at 0.
Has(d, p, n) == n = 0 \/ (IF p = d THEN n \in ends[d] ELSE n \in seen[d][p])

---------------------------------------------------------------------------
Ready(vv, p, k) == \A q \in Devices \ {p} : deps[p][k][q] <= vv[q]

\* Whole or not at all (see ASSUMED).
Import(vv, b) ==
  IF b.start <= vv[b.peer] /\ vv[b.peer] < b.end
       /\ \A k \in (vv[b.peer] + 1)..b.end : Ready(vv, b.peer, k)
    THEN [vv EXCEPT ![b.peer] = b.end]
    ELSE vv

RECURSIVE ImportAll(_, _)
ImportAll(vv, S) ==
  LET grown == {Import(vv, b) : b \in S} \ {vv} IN
  IF grown = {}
    THEN vv
    ELSE CHOOSE r \in {ImportAll(w, S) : w \in {CHOOSE g \in grown : TRUE}} : TRUE

Needed(vv) == {b \in rows : b.end > vv[b.peer]}

---------------------------------------------------------------------------
Init ==
  /\ doc   = [d \in Devices |-> Zero]
  /\ known = [d \in Devices |-> Zero]
  /\ deps  = [p \in Devices |-> [c \in 1..MaxOps |-> Zero]]
  /\ sv    = Zero
  /\ rows  = {}
  /\ online = [d \in Devices |-> TRUE]
  /\ faults = 0
  /\ ends   = [d \in Devices |-> {}]
  /\ seen   = [d \in Devices |-> [p \in Devices |-> {}]]
  /\ cooked = [d \in Devices |-> FALSE]

Edit(d) ==
  /\ ~cooked[d]
  /\ doc[d][d] < MaxOps
  /\ LET c == doc[d][d] + 1 IN
       /\ deps' = [deps EXCEPT ![d][c] = doc[d]]
       /\ doc'  = [doc EXCEPT ![d][d] = c]
  /\ UNCHANGED <<known, sv, rows, online, faults, ends, seen, cooked>>

(* A push: everything the device holds past `known`, whoever wrote it.
   It needs the chain value at both ends of every span. The value at the
   end of its own span is the one it makes now, and keeps, whether or
   not the server takes the push.

   The server takes the push only if every span starts exactly where it
   stands. (With no forks the chain comparison adds nothing to the
   count, so the count is all the model compares.)                        *)
Push(d, acked) ==
  LET live  == {p \in Devices : known[d][p] < doc[d][p]}
      spans == {[peer |-> p, start |-> known[d][p], end |-> doc[d][p]] : p \in live}
      extends == \A p \in live : known[d][p] = sv[p]
  IN
  /\ online[d] /\ ~cooked[d]
  /\ live # {}
  /\ \A p \in live : Has(d, p, known[d][p]) /\ (p = d \/ Has(d, p, doc[d][p]))
  /\ ends' = [ends EXCEPT ![d] = IF d \in live THEN @ \cup {doc[d][d]} ELSE @]
  /\ IF extends
       THEN /\ rows' = rows \cup spans
            /\ sv'   = [p \in Devices |-> IF p \in live THEN doc[d][p] ELSE sv[p]]
            /\ known' = IF acked
                          THEN [known EXCEPT ![d] = [p \in Devices |->
                                  IF p \in live THEN doc[d][p] ELSE known[d][p]]]
                          ELSE known
            /\ UNCHANGED online
       ELSE /\ online' = [online EXCEPT ![d] = FALSE]
            /\ UNCHANGED <<rows, sv, known>>
  /\ UNCHANGED <<doc, deps, faults, seen, cooked>>

\* A broadcast row. Its header shows the chain value at its end, read
\* or not.
Deliver(d, b) ==
  /\ online[d] /\ ~cooked[d]
  /\ b \in rows
  /\ b.peer # d
  /\ doc'   = [doc EXCEPT ![d] = Import(doc[d], b)]
  /\ known' = [known EXCEPT ![d][b.peer] = Max(@, b.end)]
  /\ seen'  = [seen EXCEPT ![d][b.peer] = @ \cup {b.end}]
  /\ UNCHANGED <<deps, sv, rows, online, faults, ends, cooked>>

(* A pull. The reply shows where the server stands on every peer, with
   the chain value there. On its own peer the device runs the fork
   check: the server stands at n, the device at m.                        *)
Pull(d) ==
  LET n == sv[d]
      m == doc[d][d]
      agree == n <= m /\ Has(d, d, n)
      heal  == n > m /\ known[d][d] = m
  IN
  /\ ~cooked[d]
  /\ ~online[d] \/ ~Leq(sv, doc[d]) \/ known[d] # sv
  /\ IF agree \/ heal
       THEN /\ doc'    = [doc EXCEPT ![d] = ImportAll(doc[d], Needed(doc[d]))]
            /\ known'  = [known EXCEPT ![d] = sv]
            /\ seen'   = [seen EXCEPT ![d] = [p \in Devices |-> @[p] \cup {sv[p]}]]
            /\ ends'   = [ends EXCEPT ![d] = IF heal THEN @ \cup {n} ELSE @]
            /\ online' = [online EXCEPT ![d] = TRUE]
            /\ UNCHANGED cooked
       ELSE /\ cooked' = [cooked EXCEPT ![d] = TRUE]
            /\ UNCHANGED <<doc, known, seen, ends, online>>
  /\ UNCHANGED <<deps, sv, rows, faults>>

\* As in VVRewind: the server falls back to an earlier state of itself,
\* and every socket drops.
Rewind ==
  /\ faults < MaxFaults
  /\ \E w \in VV :
       LET kept == {b \in rows : b.end <= w[b.peer]} IN
       /\ Leq(w, sv) /\ w # sv
       /\ Closed(w)
       /\ \A p \in Devices : \A c \in 1..w[p] :
            \E b \in kept : b.peer = p /\ b.start < c /\ c <= b.end
       /\ sv'   = w
       /\ rows' = kept
  /\ online' = [d \in Devices |-> FALSE]
  /\ faults' = faults + 1
  /\ UNCHANGED <<doc, known, deps, ends, seen, cooked>>

Next ==
  \/ Rewind
  \/ \E d \in Devices :
       \/ Edit(d)
       \/ \E acked \in BOOLEAN : Push(d, acked)
       \/ \E b \in rows : Deliver(d, b)
       \/ Pull(d)

Fairness ==
  \A d \in Devices :
    /\ WF_vars(Pull(d))
    /\ WF_vars(Push(d, TRUE))

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
TypeOK ==
  /\ doc \in [Devices -> VV]
  /\ known \in [Devices -> VV]
  /\ sv \in VV
  /\ rows \subseteq Row
  /\ online \in [Devices -> BOOLEAN]
  /\ faults \in 0..MaxFaults
  /\ ends \in [Devices -> SUBSET Counter]
  /\ seen \in [Devices -> [Devices -> SUBSET Counter]]
  /\ cooked \in [Devices -> BOOLEAN]

\* No device's store went backwards in this module, so nobody has
\* forked, and nobody may be told they have.
NoFalseAlarm == \A d \in Devices : ~cooked[d]

\* Wherever the server stands on a peer, that peer's device has the
\* chain value for it. This is what lets the fork check pass after a
\* rewind, and it is why the values are never pruned.
ServerAtAnEnd == \A p \in Devices : Has(p, p, sv[p])

\* A device has the chain value at the position of everything it holds
\* of another peer, so it can always upload it.
HoldingsSeen == \A d, p \in Devices : p # d => Has(d, p, doc[d][p])

KnownSound == \A d \in Devices : online[d] => Leq(known[d], sv)

NoHoles ==
  \A p \in Devices : \A c \in 1..sv[p] :
    \E b \in rows : b.peer = p /\ b.start < c /\ c <= b.end

ServerClosed == Closed(sv)
DocClosed    == \A d \in Devices : Closed(doc[d])

PullSufficient ==
  \A d \in Devices : Leq(sv, ImportAll(doc[d], Needed(doc[d])))

\* Docs never shrink, so converging after a rewind means everything the
\* server lost was uploaded again, under the exact-extension rule.
Converged == \A d \in Devices : doc[d] = sv /\ known[d] = sv /\ online[d]
EventuallyConverged == <>[]Converged

=============================================================================
