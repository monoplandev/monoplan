------------------------------ MODULE VVFork ------------------------------
(*
  VV-native sync when a DEVICE's own store goes backwards: it loses ops
  it had (and may already have pushed), then keeps working. The op ids
  it mints next are ids its peer already used, for different ops. If
  such ops reach the server, the same id means two things: a fork.

  VVSync and VVRewind assume this away ("doc never shrinks"). This
  module has it as a fault, Rollback(d), and checks the fork check:

    Every device keeps a CHAIN over its own ops: one value per saved
    batch, each a hash of the one before plus the batch. The value at
    op n stands for the whole run 1..n. The server keeps, per peer, the
    count of ops it holds and the chain value at that count.

    1. CLIENT, on pull. The reply says where the server stands on the
       device's own peer. Same count or lower than mine, same chain
       value there: fine. Different value: I have forked. Server ahead
       of me: I lost ops; if I have made none of my own since, I take
       them back, otherwise I have forked.
    2. SERVER, on push. A push must extend exactly from where the
       server stands on that peer, count and chain value both. Anything
       else is refused and the device pulls. (This replaces "a
       duplicate is acked": a retry after a lost ack is now a refusal
       and a pull, which ends in the same place.)

  A forked device is COOKED: it stops syncing that doc and says so. No
  repair is modelled, because none is built: the user exports or starts
  again.

  How the model says "a different op under the same id": every op has a
  VERSION, a fresh number per Edit. own[d] is the versions of d's own
  ops as d holds them; srv[p] is the versions of p's ops as the server
  holds them. A chain value at n is modelled as what it stands for: the
  run of versions 1..n. Two runs are equal exactly when their chain
  values would be.

  Not here: direct hand-off (a device does not know another peer's
  chain values, see spec/vv-sync-plan.md), server rewind, snapshots.
  Every device other than d holds the server's version of d's ops,
  because the server is the only place it can get them.

  Read VVSync.tla first; the shared parts are not re-explained.
*)
EXTENDS Naturals, FiniteSets, Sequences, TLC

CONSTANTS Devices,
          MaxOps,      \* a peer's ops are numbered 1..MaxOps
          MaxVer,      \* at most this many Edits in a run (versions 1..MaxVer)
          MaxFaults    \* at most this many Rollbacks in a run

VARIABLES
  doc, known, sv, rows,   \* as in VVSync
  own,     \* own[d]  : versions of d's own ops, as d holds them
  srv,     \* srv[p]  : versions of p's ops, as the server holds them
  depsV,   \* depsV[v]: the version vector op version v was created on
  nextVer,
  online,  \* online[d] : d has a socket and has pulled on it
  cooked,  \* cooked[d] : d has found itself forked and stopped
  faults,
  bad      \* TRUE once ops have been laid over a different run of their peer:
           \* the server stored a push that did not follow from what it
           \* holds, or a device took its own ops back over ones it had made

vars == <<doc, known, sv, rows, own, srv, depsV, nextVer, online, cooked, faults, bad>>

Symmetry == Permutations(Devices)

Counter == 0..MaxOps
Ver     == 1..MaxVer
VV      == [Devices -> Counter]
Zero    == [p \in Devices |-> 0]
Row     == [peer : Devices, start : Counter, end : Counter]

Max(a, b)   == IF a >= b THEN a ELSE b
Min(a, b)   == IF a <= b THEN a ELSE b
Leq(a, b)   == \A p \in Devices : a[p] <= b[p]
Prefix(s, n) == SubSeq(s, 1, n)

\* The version of op c of peer p as device d holds it.
Held(d, p, c) == IF p = d THEN own[d][c] ELSE srv[p][c]

\* vv, as held by d, has everything its ops were created on.
ClosedFor(d, vv) ==
  \A p \in Devices : \A c \in 1..vv[p] : Leq(depsV[Held(d, p, c)], vv)

---------------------------------------------------------------------------
\* Importing the server's rows: the ops are the server's versions.
Ready(vv, p, k) == \A q \in Devices \ {p} : depsV[srv[p][k]][q] <= vv[q]

Import(vv, b) ==
  LET p    == b.peer
      have == vv[p]
      ok   == {c \in (have + 1)..b.end :
                 \A k \in (have + 1)..c : Ready(vv, p, k)}
  IN  IF b.start > have \/ ok = {}
        THEN vv
        ELSE [vv EXCEPT ![p] = CHOOSE c \in ok : \A x \in ok : x <= c]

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
  /\ sv    = Zero
  /\ rows  = {}
  /\ own   = [d \in Devices |-> <<>>]
  /\ srv   = [p \in Devices |-> <<>>]
  /\ depsV = [v \in Ver |-> Zero]
  /\ nextVer = 1
  /\ online = [d \in Devices |-> TRUE]
  /\ cooked = [d \in Devices |-> FALSE]
  /\ faults = 0
  /\ bad = FALSE

\* A local edit, online or not. After a Rollback this is the step that
\* mints an id the peer already used.
Edit(d) ==
  /\ ~cooked[d]
  /\ Len(own[d]) < MaxOps
  /\ nextVer <= MaxVer
  /\ depsV' = [depsV EXCEPT ![nextVer] = doc[d]]
  /\ own'   = [own EXCEPT ![d] = Append(@, nextVer)]
  /\ doc'   = [doc EXCEPT ![d][d] = @ + 1]
  /\ nextVer' = nextVer + 1
  /\ UNCHANGED <<known, sv, rows, srv, online, cooked, faults, bad>>

(* A push of the device's own ops past `known`. SERVER RULE 2: accepted
   only as an exact extension, count and chain value. Refused otherwise,
   and the device must pull before it tries again.                        *)
Push(d, acked) ==
  LET s == known[d][d]
      e == Len(own[d])
      extends == s = sv[d] /\ Prefix(own[d], s) = srv[d]
  IN
  /\ online[d] /\ ~cooked[d]
  /\ s < e
  /\ IF extends
       THEN /\ rows' = rows \cup {[peer |-> d, start |-> s, end |-> e]}
            /\ sv'   = [sv EXCEPT ![d] = e]
            /\ srv'  = [srv EXCEPT ![d] = own[d]]
            /\ bad'  = (bad \/ Prefix(own[d], s) # srv[d])
            /\ known' = IF acked THEN [known EXCEPT ![d][d] = e] ELSE known
            /\ UNCHANGED online
       ELSE /\ online' = [online EXCEPT ![d] = FALSE]
            /\ UNCHANGED <<rows, sv, srv, bad, known>>
  /\ UNCHANGED <<doc, own, depsV, nextVer, cooked, faults>>

\* A broadcast of another peer's row. The server does not echo a
\* device's own ops back to it.
Deliver(d, b) ==
  /\ online[d] /\ ~cooked[d]
  /\ b \in rows
  /\ b.peer # d
  /\ doc'   = [doc EXCEPT ![d] = Import(doc[d], b)]
  /\ known' = [known EXCEPT ![d][b.peer] = Max(@, b.end)]
  /\ UNCHANGED <<sv, rows, own, srv, depsV, nextVer, online, cooked, faults, bad>>

(* A pull, with CLIENT RULE 1. n is where the server stands on my peer,
   m is where I stand.                                                    *)
Pull(d) ==
  LET n == sv[d]
      m == Len(own[d])
      agree == n <= m /\ Prefix(own[d], n) = srv[d]
      heal  == n > m /\ known[d][d] = m     \* lost ops, made none since
      got   == ImportAll(doc[d], Needed(doc[d]))
  IN
  /\ ~cooked[d]
  /\ ~online[d] \/ ~Leq(sv, doc[d]) \/ known[d] # sv
  /\ IF agree \/ heal
       THEN /\ doc'    = [doc EXCEPT ![d] = got]
            /\ own'    = [own EXCEPT ![d] = IF heal THEN Prefix(srv[d], got[d]) ELSE @]
            /\ known'  = [known EXCEPT ![d] = sv]
            /\ online' = [online EXCEPT ![d] = TRUE]
            /\ bad'    = (bad \/ (heal /\ own[d] # Prefix(srv[d], m)))
            /\ UNCHANGED cooked
       ELSE /\ cooked' = [cooked EXCEPT ![d] = TRUE]
            /\ UNCHANGED <<doc, own, known, online, bad>>
  /\ UNCHANGED <<sv, rows, srv, depsV, nextVer, faults>>

(* THE FAULT. d's store falls back to an earlier state of itself: a doc
   w under the one it had (closed, as every real doc is), having lost at
   least one op of its own, and a `known` no newer than that. The
   process restarts, so the socket is gone.                               *)
Rollback(d) ==
  /\ faults < MaxFaults
  /\ ~cooked[d]
  /\ \E w \in VV, k \in VV :
       /\ Leq(w, doc[d]) /\ w[d] < doc[d][d]
       /\ ClosedFor(d, w)
       /\ Leq(k, known[d]) /\ Leq(k, w)
       /\ doc'   = [doc EXCEPT ![d] = w]
       /\ own'   = [own EXCEPT ![d] = Prefix(@, w[d])]
       /\ known' = [known EXCEPT ![d] = k]
  /\ online' = [online EXCEPT ![d] = FALSE]
  /\ faults' = faults + 1
  /\ UNCHANGED <<sv, rows, srv, depsV, nextVer, cooked, bad>>

Next ==
  \E d \in Devices :
    \/ Edit(d)
    \/ \E acked \in BOOLEAN : Push(d, acked)
    \/ \E b \in rows : Deliver(d, b)
    \/ Pull(d)
    \/ Rollback(d)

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
  /\ own \in [Devices -> Seq(Ver)]
  /\ srv \in [Devices -> Seq(Ver)]
  /\ \A d \in Devices : Len(own[d]) = doc[d][d] /\ Len(srv[d]) = sv[d]
  /\ nextVer \in 1..(MaxVer + 1)
  /\ online \in [Devices -> BOOLEAN]
  /\ cooked \in [Devices -> BOOLEAN]
  /\ faults \in 0..MaxFaults
  /\ bad \in BOOLEAN

(* THE POINT. Ops are never laid over a different run of their peer's
   ops: not on the server by a push, not on a device by a pull.           *)
NoForkStored == ~bad

\* A device that is syncing agrees with the server about its own ops,
\* as far as both have them.
Lineage ==
  \A d \in Devices :
    (online[d] /\ ~cooked[d]) =>
      LET n == Min(Len(own[d]), sv[d]) IN Prefix(own[d], n) = Prefix(srv[d], n)

\* Nobody is told they are cooked unless a store really went backwards.
NoFalseAlarm == (\E d \in Devices : cooked[d]) => faults > 0

KnownSound ==
  \A d \in Devices : (online[d] /\ ~cooked[d]) => Leq(known[d], sv)

ServerClosed ==
  \A p \in Devices : \A c \in 1..sv[p] : Leq(depsV[srv[p][c]], sv)

DocClosed == \A d \in Devices : ~cooked[d] => ClosedFor(d, doc[d])

\* Liveness: every device that is not cooked ends up level with the
\* server. (A cooked one has stopped; that is its end state.)
Converged ==
  \A d \in Devices : cooked[d] \/ (doc[d] = sv /\ known[d] = sv /\ online[d])
EventuallyConverged == <>[]Converged

\* Not a property: a claim that is meant to FAIL, to show that a device
\* which lost a pushed op and made none since is healed, not cooked. One
\* edit in the whole run, it is on the server, a store went backwards
\* (so it lost that op after pushing it), and it ends level, not cooked.
NeverHealed ==
  ~(faults > 0 /\ nextVer = 2 /\ sv # Zero /\ Converged /\ \A d \in Devices : ~cooked[d])

=============================================================================
