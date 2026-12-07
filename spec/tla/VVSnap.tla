------------------------------ MODULE VVSnap ------------------------------
(*
  VV-native sync with snapshots and compaction. VVSync.tla plus:

    - a snapshot CHAIN on the server: a list of version vectors. Row k
      of the chain is a blob holding every op above row k-1's vector and
      at or under row k's (row 1 holds everything under its vector);
    - COMPACTION: when a snapshot lands, the server deletes every stored
      span the new row covers;
    - a pull that answers with chain rows as well as spans. There is no
      separate bootstrap.

  Not here: trim (shallow snapshots), crashes, server rewind.

  The question this module exists to answer: WHO NAMES THE CUT. A
  snapshot must be taken at a set of ops that is closed (holds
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
  chain,   \* the server's snapshot chain: a sequence of version vectors
  req      \* the snapshot request in flight: {} or {the cut asked for}

vars == <<doc, known, deps, sv, rows, chain, req>>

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

LastChain == IF chain = <<>> THEN Zero ELSE chain[Len(chain)]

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

(* Importing the chain, rows k.. in order. The server sends a row when
   the device's vector does not contain the row's; the device can load it
   when it holds the row's base (the row before). A snapshot row is one
   blob, so it lands whole: the result is the union.                      *)
RECURSIVE ChainFrom(_, _)
ChainFrom(vv, k) ==
  IF k > Len(chain)
    THEN vv
    ELSE LET base == IF k = 1 THEN Zero ELSE chain[k - 1]
             nxt  == IF ~Leq(chain[k], vv) /\ Leq(base, vv)
                       THEN Merge(vv, chain[k])
                       ELSE vv
         IN  CHOOSE r \in {ChainFrom(w, k + 1) : w \in {nxt}} : TRUE

(* THE PULL REPLY, applied: the chain rows the device lacks, then the
   spans that end past the vector it sent.                                *)
PullResult(vv) ==
  CHOOSE r \in {ImportAll(w, Needed(vv)) : w \in {ChainFrom(vv, 1)}} : TRUE

---------------------------------------------------------------------------
Init ==
  /\ doc   = [d \in Devices |-> Zero]
  /\ known = [d \in Devices |-> Zero]
  /\ deps  = [p \in Devices |-> [c \in 1..MaxOps |-> Zero]]
  /\ sv    = Zero
  /\ rows  = {}
  /\ chain = <<>>
  /\ req   = {}

Edit(d) ==
  /\ doc[d][d] < MaxOps
  /\ LET c == doc[d][d] + 1 IN
       /\ deps' = [deps EXCEPT ![d][c] = doc[d]]
       /\ doc'  = [doc EXCEPT ![d][d] = c]
  /\ UNCHANGED <<known, sv, rows, chain, req>>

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
  /\ UNCHANGED <<doc, deps, chain, req>>

(* A broadcast arrives. In VVSync this was "any stored row, at any
   time". With compaction a row can be deleted while its broadcast is
   still on the wire, so the allowance here is wider: ANY span of ops the
   server holds, stored now or not. Snapshot rows are never broadcast.    *)
Deliver(d, b) ==
  /\ b.start < b.end
  /\ b.end <= sv[b.peer]
  /\ doc'   = [doc EXCEPT ![d] = Import(doc[d], b)]
  /\ known' = [known EXCEPT ![d][b.peer] = Max(@, b.end)]
  /\ UNCHANGED <<deps, sv, rows, chain, req>>

Pull(d) ==
  /\ ~Leq(sv, doc[d]) \/ ~Leq(sv, known[d])
  /\ doc'   = [doc EXCEPT ![d] = PullResult(doc[d])]
  /\ known' = [known EXCEPT ![d] = Merge(known[d], sv)]
  /\ UNCHANGED <<deps, sv, rows, chain, req>>

Gossip(d, e) ==
  /\ GossipOn
  /\ d # e
  /\ ~Leq(doc[e], doc[d])
  /\ doc' = [doc EXCEPT ![d] = Merge(doc[d], doc[e])]
  /\ UNCHANGED <<known, deps, sv, rows, chain, req>>

(* The server asks for a snapshot. THE SERVER NAMES THE CUT: its own
   vector, now. One request at a time. (The real trigger is a count of
   stored rows; the model lets it ask whenever there is anything new.)    *)
Request ==
  /\ req = {}
  /\ sv # LastChain
  /\ req' = {sv}
  /\ UNCHANGED <<doc, known, deps, sv, rows, chain>>

(* A device answers. It may only if its doc holds all of the cut: it
   exports exactly the cut, not whatever else it has. The server accepts
   (the request is the one in flight, so the new row chains onto the
   last) and in the same step compacts: every span the row covers goes.
   Pushes may have landed since the request; their spans end past the
   cut and stay.                                                          *)
Produce(d) ==
  /\ \E cut \in req :
       /\ Leq(cut, doc[d])
       /\ chain' = Append(chain, cut)
       /\ rows'  = {b \in rows : b.end > cut[b.peer]}
  /\ req' = {}
  /\ UNCHANGED <<doc, known, deps, sv>>

\* The request times out or its device goes away. Nothing is stored.
Abandon ==
  /\ req # {}
  /\ req' = {}
  /\ UNCHANGED <<doc, known, deps, sv, rows, chain>>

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

\* As in VVSync. Nothing is promised about snapshots: sync must converge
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
  /\ chain \in Seq(VV)
  /\ req \subseteq VV /\ Cardinality(req) <= 1

NoInvention ==
  /\ \A d, p \in Devices : doc[d][p] <= doc[p][p]
  /\ \A p \in Devices : sv[p] <= doc[p][p]

KnownSound == \A d \in Devices : Leq(known[d], sv)

ServerClosed == Closed(sv)

DocClosed == \A d \in Devices : Closed(doc[d])

\* Every snapshot row was cut at a closed set: it can be loaded.
ChainClosed == \A k \in 1..Len(chain) : Closed(chain[k])

\* Each row starts where the one before ended, and none claims more
\* than the server holds.
ChainLinked ==
  /\ \A k \in 2..Len(chain) : Leq(chain[k - 1], chain[k])
  /\ Leq(LastChain, sv)

\* NoHoles, after compaction: every op under the server's vector is
\* either under the chain or in a stored span.
Covered ==
  \A p \in Devices : \A c \in 1..sv[p] :
    \/ c <= LastChain[p]
    \/ \E b \in rows : b.peer = p /\ b.start < c /\ c <= b.end

(* The point: whatever has been compacted away, one pull reply brings
   any device level with the server.                                      *)
PullSufficient == \A d \in Devices : Leq(sv, PullResult(doc[d]))

Converged == \A d \in Devices : doc[d] = sv /\ known[d] = sv
EventuallyConverged == <>[]Converged

=============================================================================
