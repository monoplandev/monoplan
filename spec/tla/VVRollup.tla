------------------------------ MODULE VVRollup ------------------------------
(*
  VV-native sync with rollups and compaction. VVSync.tla plus:

    - the ROLLUPS on the server: a list of version vectors. Row k
      of the list is a blob holding every op above row k-1's vector and
      at or under row k's (row 1 holds everything under its vector);
    - COMPACTION: when a rollup lands, the server deletes every stored
      span the new row covers;
    - a pull that answers with rollups as well as spans. There is no
      separate bootstrap.

  Not here: trim (Loro shallow snapshots), crashes, server rewind.

  The question this module exists to answer: WHO NAMES THE CUT. A
  rollup must be cut at a set of ops that is closed (holds
  everything its ops were created on), or nobody can load it. Here the
  server names it: the cut is the server's own vector at the moment it
  asks. The obvious alternative, the producer cutting at what it
  believes the server holds (`known`), is the mutation recorded in
  NOTES.md, and it fails.

  Read VVSync.tla first; the shared parts are not re-explained.
*)
EXTENDS Naturals, FiniteSets, Sequences, TLC

CONSTANTS Devices,
          MaxOps,
          GossipOn   \* TRUE: devices may hand ops to each other directly

VARIABLES
  doc, known, deps, sv, rows,   \* as in VVSync
  rollups,   \* the server's rollups, in order: a sequence of version vectors
  req      \* the rollup request in flight: {} or {the cut asked for}

vars == <<doc, known, deps, sv, rows, rollups, req>>

Symmetry == Permutations(Devices)

Counter == 0..MaxOps
VV      == [Devices -> Counter]
Zero    == [p \in Devices |-> 0]
Row     == [peer : Devices, start : Counter, end : Counter]

Max(a, b)   == IF a >= b THEN a ELSE b
Leq(a, b)   == \A p \in Devices : a[p] <= b[p]
Merge(a, b) == [p \in Devices |-> Max(a[p], b[p])]

\* A set of ops (as a vector) that holds everything its ops were created on.
Closed(vv) == \A p \in Devices : \A c \in 1..vv[p] : Leq(deps[p][c], vv)

LastRollup == IF rollups = <<>> THEN Zero ELSE rollups[Len(rollups)]

---------------------------------------------------------------------------
Ready(vv, p, k) == \A q \in Devices \ {p} : deps[p][k][q] <= vv[q]

Import(vv, b) ==
  LET p    == b.peer
      have == vv[p]
      ok   == {c \in (have + 1)..b.end :
                 \A k \in (have + 1)..c : Ready(vv, p, k)}
  IN  IF b.start > have \/ ok = {}
        THEN vv
        ELSE [vv EXCEPT ![p] = CHOOSE c \in ok : \A x \in ok : x <= c]

\* (The CHOOSE-over-a-singleton shapes below bind a computed value before
\* recursing; see the TLC note in VVSync.tla.)
RECURSIVE ImportAll(_, _)
ImportAll(vv, S) ==
  LET grown == {Import(vv, b) : b \in S} \ {vv} IN
  IF grown = {}
    THEN vv
    ELSE CHOOSE r \in {ImportAll(w, S) : w \in {CHOOSE g \in grown : TRUE}} : TRUE

Needed(vv) == {b \in rows : b.end > vv[b.peer]}

(* Importing the rollups, rows k.. in order. The server sends a row when
   the device's vector does not contain the row's; the device can load it
   when it holds the row's base (the row before). A rollup is one
   blob, so it lands whole: the result is the union.                      *)
RECURSIVE RollupsFrom(_, _)
RollupsFrom(vv, k) ==
  IF k > Len(rollups)
    THEN vv
    ELSE LET base == IF k = 1 THEN Zero ELSE rollups[k - 1]
             nxt  == IF ~Leq(rollups[k], vv) /\ Leq(base, vv)
                       THEN Merge(vv, rollups[k])
                       ELSE vv
         IN  CHOOSE r \in {RollupsFrom(w, k + 1) : w \in {nxt}} : TRUE

(* THE PULL REPLY, applied: the rollups the device lacks, then the
   spans that end past the vector it sent.                                *)
PullResult(vv) ==
  CHOOSE r \in {ImportAll(w, Needed(vv)) : w \in {RollupsFrom(vv, 1)}} : TRUE

---------------------------------------------------------------------------
Init ==
  /\ doc   = [d \in Devices |-> Zero]
  /\ known = [d \in Devices |-> Zero]
  /\ deps  = [p \in Devices |-> [c \in 1..MaxOps |-> Zero]]
  /\ sv    = Zero
  /\ rows  = {}
  /\ rollups = <<>>
  /\ req   = {}

Edit(d) ==
  /\ doc[d][d] < MaxOps
  /\ LET c == doc[d][d] + 1 IN
       /\ deps' = [deps EXCEPT ![d][c] = doc[d]]
       /\ doc'  = [doc EXCEPT ![d][d] = c]
  /\ UNCHANGED <<known, sv, rows, rollups, req>>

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
  /\ UNCHANGED <<doc, deps, rollups, req>>

(* A broadcast arrives. In VVSync this was "any stored row, at any
   time". With compaction a row can be deleted while its broadcast is
   still on the wire, so the allowance here is wider: ANY span of ops the
   server holds, stored now or not. Rollups are never broadcast.          *)
Deliver(d, b) ==
  /\ b.start < b.end
  /\ b.end <= sv[b.peer]
  /\ doc'   = [doc EXCEPT ![d] = Import(doc[d], b)]
  /\ known' = [known EXCEPT ![d][b.peer] = Max(@, b.end)]
  /\ UNCHANGED <<deps, sv, rows, rollups, req>>

Pull(d) ==
  /\ ~Leq(sv, doc[d]) \/ ~Leq(sv, known[d])
  /\ doc'   = [doc EXCEPT ![d] = PullResult(doc[d])]
  /\ known' = [known EXCEPT ![d] = Merge(known[d], sv)]
  /\ UNCHANGED <<deps, sv, rows, rollups, req>>

Gossip(d, e) ==
  /\ GossipOn
  /\ d # e
  /\ ~Leq(doc[e], doc[d])
  /\ doc' = [doc EXCEPT ![d] = Merge(doc[d], doc[e])]
  /\ UNCHANGED <<known, deps, sv, rows, rollups, req>>

(* The server asks for a rollup. THE SERVER NAMES THE CUT: its own
   vector, now. One request at a time. (The real trigger is a count of
   stored rows; the model lets it ask whenever there is anything new.)    *)
Request ==
  /\ req = {}
  /\ sv # LastRollup
  /\ req' = {sv}
  /\ UNCHANGED <<doc, known, deps, sv, rows, rollups>>

(* A device answers. It may only if its doc holds all of the cut: it
   exports exactly the cut, not whatever else it has. The server accepts
   (the request is the one in flight, so the new row starts where the
   last one ends) and in the same step compacts: every span it covers goes.
   Pushes may have landed since the request; their spans end past the
   cut and stay.                                                          *)
Produce(d) ==
  /\ \E cut \in req :
       /\ Leq(cut, doc[d])
       /\ rollups' = Append(rollups, cut)
       /\ rows'  = {b \in rows : b.end > cut[b.peer]}
  /\ req' = {}
  /\ UNCHANGED <<doc, known, deps, sv>>

\* The request times out or its device goes away. Nothing is stored.
Abandon ==
  /\ req # {}
  /\ req' = {}
  /\ UNCHANGED <<doc, known, deps, sv, rows, rollups>>

Next ==
  \/ Request
  \/ Abandon
  \/ \E d \in Devices :
       \/ Edit(d)
       \/ \E acked \in BOOLEAN : Push(d, acked)
       \/ \E p \in Devices, s, e \in Counter :
            Deliver(d, [peer |-> p, start |-> s, end |-> e])
       \/ Pull(d)
       \/ Produce(d)
       \/ \E e \in Devices : Gossip(d, e)

\* As in VVSync. Nothing is promised about rollups: sync must converge
\* whether or not one is ever taken.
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
  /\ rollups \in Seq(VV)
  /\ req \subseteq VV /\ Cardinality(req) <= 1

NoInvention ==
  /\ \A d, p \in Devices : doc[d][p] <= doc[p][p]
  /\ \A p \in Devices : sv[p] <= doc[p][p]

KnownSound == \A d \in Devices : Leq(known[d], sv)

ServerClosed == Closed(sv)

DocClosed == \A d \in Devices : Closed(doc[d])

\* Every rollup was cut at a closed set: it can be loaded.
RollupsClosed == \A k \in 1..Len(rollups) : Closed(rollups[k])

\* Each row starts where the one before ended, and none claims more
\* than the server holds.
RollupsLinked ==
  /\ \A k \in 2..Len(rollups) : Leq(rollups[k - 1], rollups[k])
  /\ Leq(LastRollup, sv)

\* NoHoles, after compaction: every op under the server's vector is
\* either under the rollups or in a stored span.
Covered ==
  \A p \in Devices : \A c \in 1..sv[p] :
    \/ c <= LastRollup[p]
    \/ \E b \in rows : b.peer = p /\ b.start < c /\ c <= b.end

(* The point: whatever has been compacted away, one pull reply brings
   any device level with the server.                                      *)
PullSufficient == \A d \in Devices : Leq(sv, PullResult(doc[d]))

Converged == \A d \in Devices : doc[d] = sv /\ known[d] = sv
EventuallyConverged == <>[]Converged

=============================================================================
