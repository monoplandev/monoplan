------------------------------ MODULE VVSync ------------------------------
(*
  VV-native sync, the bare necessities. No compaction, no snapshots, no
  trim, no crashes, no server rewind. Those come as later modules.

  First checked with TLC 2.19 on 2026-12-05; generalised on 2026-12-07
  (a push holds ops of any peer, devices may hand ops to each other
  directly). Sizes, times and what was changed are in NOTES.md. To check
  (from spec/tla; the jar is local/tla2tools.jar, not in the repo):
    java -XX:+UseParallelGC -jar ../../local/tla2tools.jar -workers auto -metadir ../../local/tlc -config VVSyncDeps.cfg VVSync.tla
  and the same with VVSyncSmall.cfg (about 2.5 minutes) and
  VVSyncLiveness.cfg (seconds). VVSyncSafety.cfg no longer finishes
  exhaustively; its header gives the simulation command.

  What is modelled
  ----------------
  Devices sync through one server. Each device is one Loro peer. The
  server never reads a blob. It sees, per blob, a plaintext header: a
  list of spans

      [peer, start, end]      the blob holds ops start+1 .. end of `peer`

  at most one per peer. The model stores the spans, not the blobs: see
  Push for why that loses nothing. Devices may also
  hand each other ops directly, behind the server's back (Gossip): no
  such transport is built, the model allows it so that the protocol is
  known not to depend on its absence.

  (Counters here are "how many ops", so a device holding 3 ops of p has
  vv[p] = 3 and the next op is number 4. Loro counts from 0; same thing.)

  Reading TLA+: a spec is a set of variables, an initial condition, and
  a list of actions. An action is a formula over the current state (x)
  and the next state (x'). TLC explores every interleaving of actions
  and checks that the invariants hold in every state it can reach.
*)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Devices,   \* e.g. {a, b, c}
          MaxOps     \* each device creates at most this many ops

VARIABLES
  doc,     \* doc[d]   : version vector of the ops device d's Loro doc holds
  known,   \* known[d] : what d believes the server holds (server_known_vv)
  deps,    \* deps[p][c] : the version vector op c of peer p was created on
  sv,      \* the server's version vector (max `end` per peer)
  rows     \* the server's stored blobs, as headers

vars == <<doc, known, deps, sv, rows>>

\* Devices are interchangeable. The safety configs hand this to TLC so it
\* explores one state per mirror image. Not valid for liveness checking.
Symmetry == Permutations(Devices)

Counter == 0..MaxOps
VV      == [Devices -> Counter]
Zero    == [p \in Devices |-> 0]
Row     == [peer : Devices, start : Counter, end : Counter]   \* one span

Max(a, b)   == IF a >= b THEN a ELSE b
Leq(a, b)   == \A p \in Devices : a[p] <= b[p]         \* a is contained in b
Merge(a, b) == [p \in Devices |-> Max(a[p], b[p])]

---------------------------------------------------------------------------
(* What Loro does with a blob, seen from outside.

   Op k of peer p can be applied to a doc at `vv` when the doc holds op
   k-1 of p and everything else the op was created on. Ready checks the
   "everything else" half; Import walks one span's ops in order and stops
   at the first one that is not ready (Loro parks the rest as pending; the
   model drops them, they are fetched again by the next pull). A blob of
   several spans is imported as the set of them, to a fixpoint
   (ImportAll), so one span can unlock another.                           *)

Ready(vv, p, k) == \A q \in Devices \ {p} : deps[p][k][q] <= vv[q]

Import(vv, b) ==
  LET p    == b.peer
      have == vv[p]
      ok   == {c \in (have + 1)..b.end :
                 \A k \in (have + 1)..c : Ready(vv, p, k)}
  IN  IF b.start > have \/ ok = {}
        THEN vv                       \* gap before the blob, or nothing ready
        ELSE [vv EXCEPT ![p] = CHOOSE c \in ok : \A x \in ok : x <= c]

\* Import a set of blobs until nothing more applies. Import only ever
\* grows vv, so the order of picking does not change the result.
\*
\* TLC note: the odd `CHOOSE r \in {... : w \in {...}}` shape is there to
\* bind the next vector to a computed VALUE (w) before recursing. Written
\* the plain way, ImportAll(Import(vv, b), S), TLC passes the argument
\* unevaluated and, inside ENABLED (which the fairness conditions need),
\* re-evaluates it at every use: exponential in the recursion depth. The
\* liveness run did about 20 states a second that way.
RECURSIVE ImportAll(_, _)
ImportAll(vv, S) ==
  LET grown == {Import(vv, b) : b \in S} \ {vv} IN
  IF grown = {}
    THEN vv
    ELSE CHOOSE r \in {ImportAll(w, S) : w \in {CHOOSE g \in grown : TRUE}} : TRUE

(* THE NEGOTIATION. The whole server-side answer to "here is my version
   vector, what am I missing": every span that ends past it. (The real
   server sends the whole blob such a span sits in: more, never less.)    *)
Needed(vv) == {b \in rows : b.end > vv[b.peer]}

---------------------------------------------------------------------------
Init ==
  /\ doc   = [d \in Devices |-> Zero]
  /\ known = [d \in Devices |-> Zero]
  /\ deps  = [p \in Devices |-> [c \in 1..MaxOps |-> Zero]]
  /\ sv    = Zero
  /\ rows  = {}

\* A local edit: one new op, created on everything the device holds.
Edit(d) ==
  /\ doc[d][d] < MaxOps
  /\ LET c == doc[d][d] + 1 IN
       /\ deps' = [deps EXCEPT ![d][c] = doc[d]]
       /\ doc'  = [doc EXCEPT ![d][d] = c]
  /\ UNCHANGED <<known, sv, rows>>

(* A push: every op the device holds that the server is not known to
   hold, WHOEVER wrote it. Without Gossip that is only ever the device's
   own ops; with it, a device may be the first to bring another peer's
   ops to the server. There is no push id and no in-flight record.

   The server's whole rule is two comparisons per span of the header:
     from >  sv[p] for some span   a gap, refuse the whole push
                                   (guard below; KnownSound says it never fires)
     to   <= sv[p] for every span  a duplicate, store nothing, ack anyway
     otherwise                     store the blob whole, advance sv, broadcast

   The push is atomic: the server never takes one span and not another.
   That is what keeps ServerClosed true when the pushed ops depend on
   each other across peers.

   What the model keeps of a stored blob is its spans that end past
   sv, as separate rows. Two simplifications, both safe. Spans the
   server already covered are left out: the real server holds more rows
   than the model, and more rows never make an import do less. And the
   blob's identity is forgotten: every use of rows below (Needed,
   Deliver) works span by span, and delivering a blob's spans one at a
   time passes through every state that delivering them together
   reaches. Keeping whole blobs as rows checked the same properties at
   many times the cost (2 devices x 3 ops did not finish in 10 minutes).

   `acked` = FALSE is the lost ack: the server stored the row, the device
   never hears. The broadcast is not an effect of this action: see Deliver. *)
Push(d, acked) ==
  LET live  == {p \in Devices : known[d][p] < doc[d][p]}
      spans == {[peer |-> p, start |-> known[d][p], end |-> doc[d][p]] : p \in live}
      fresh == {b \in spans : b.end > sv[b.peer]}
  IN
  /\ live # {}
  /\ \A b \in spans : b.start <= sv[b.peer]
  /\ rows' = rows \cup fresh
  /\ sv'   = [p \in Devices |-> IF p \in live THEN Max(sv[p], doc[d][p]) ELSE sv[p]]
  /\ known' = IF acked
                THEN [known EXCEPT ![d] = [p \in Devices |->
                        IF p \in live THEN doc[d][p] ELSE known[d][p]]]
                ELSE known
  /\ UNCHANGED <<doc, deps>>

(* A live broadcast arrives. The device imports what it can. Whether or
   not anything applied, the header proves the server holds those ops, so
   `known` advances.

   Broadcasts are unordered and lossy, and there is no queue of them in
   the model: ANY stored row may arrive at ANY time, any
   number of times, or never. That is more than a real socket does (it
   never redelivers an old row), so every real behaviour is in here and
   a safety property that holds here holds for the real thing. The first
   version kept a per-device inbox set and a Drop action; it said the
   same thing about safety at many times the state count (3 devices x 2
   ops did not finish: 25M distinct states and climbing after 14 min).    *)
Deliver(d, b) ==
  /\ b \in rows
  /\ doc'   = [doc EXCEPT ![d] = Import(doc[d], b)]
  /\ known' = [known EXCEPT ![d][b.peer] = Max(@, b.end)]
  /\ UNCHANGED <<deps, sv, rows>>

(* A completed catch-up. The cursor is the DOC's version vector (what I
   hold), not `known` (what the server holds): the two are different
   vectors with different jobs. The reply also carries the server's own
   version vector, which is how a device recovers from a lost ack.        *)
Pull(d) ==
  /\ ~Leq(sv, doc[d]) \/ ~Leq(sv, known[d])
  /\ doc'   = [doc EXCEPT ![d] = ImportAll(doc[d], Needed(doc[d]))]
  /\ known' = [known EXCEPT ![d] = Merge(known[d], sv)]
  /\ UNCHANGED <<deps, sv, rows>>

(* Device d takes, straight from device e, everything e holds that d
   lacks. The server is not involved and learns nothing, so `known` does
   not move: d now holds ops the server may never have seen, and it is
   d's next Push that has to cope. A transfer that is cut short is a
   transfer that did not happen (the blob is imported whole or not).      *)
Gossip(d, e) ==
  /\ d # e
  /\ ~Leq(doc[e], doc[d])
  /\ doc' = [doc EXCEPT ![d] = Merge(doc[d], doc[e])]
  /\ UNCHANGED <<known, deps, sv, rows>>

Next ==
  \E d \in Devices :
    \/ Edit(d)
    \/ \E acked \in BOOLEAN : Push(d, acked)
    \/ \E b \in rows : Deliver(d, b)
    \/ Pull(d)
    \/ \E e \in Devices : Gossip(d, e)

(* Fairness, needed only for the liveness property: every device
   eventually gets a push acked and a catch-up completed. Nothing is
   promised about broadcasts or gossip.                                           *)
Fairness ==
  \A d \in Devices :
    /\ WF_vars(Pull(d))
    /\ WF_vars(Push(d, TRUE))

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Safety: must hold in every reachable state. *)

TypeOK ==
  /\ doc \in [Devices -> VV]
  /\ known \in [Devices -> VV]
  /\ sv \in VV
  /\ rows \subseteq Row

\* Nobody holds an op that was never created.
NoInvention ==
  /\ \A d, p \in Devices : doc[d][p] <= doc[p][p]
  /\ \A p \in Devices : sv[p] <= doc[p][p]

\* What a device believes the server holds, the server holds.
\* Also means the server's gap check never fires (start = known <= sv).
KnownSound == \A d \in Devices : Leq(known[d], sv)

\* The server's version vector is honest: no holes under it.
NoHoles ==
  \A p \in Devices : \A c \in 1..sv[p] :
    \E b \in rows : b.peer = p /\ b.start < c /\ c <= b.end

\* Everything the server holds, it also holds the dependencies of.
\* The server cannot check this; the atomic push of everything the
\* server lacks has to give it.
ServerClosed ==
  \A p \in Devices : \A c \in 1..sv[p] : Leq(deps[p][c], sv)

\* Same for every device's doc.
DocClosed ==
  \A d, p \in Devices : \A c \in 1..doc[d][p] : Leq(deps[p][c], doc[d])

(* The point of the exercise: at any moment, for any device, the rows
   picked from headers alone bring that device level with the server.     *)
PullSufficient ==
  \A d \in Devices : Leq(sv, ImportAll(doc[d], Needed(doc[d])))

(* Liveness: once edits stop, everyone ends up with the same ops and
   knows the server has them.                                             *)
Converged == \A d \in Devices : doc[d] = sv /\ known[d] = sv
EventuallyConverged == <>[]Converged

=============================================================================
