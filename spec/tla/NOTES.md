# VVSync model: run log

Notes from getting `VVSync.tla` through TLC. Newest decisions are folded
into the spec's comments; this is the why and the numbers.

## 2026-12-05: first runs

TLC 2.19 (`local/tla2tools.jar`), Temurin 27, 8 cores.

### Result

All four configs pass on the spec as it now stands.

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVSyncDeps.cfg` | 3 devices, 1 op | invariants | 1,010 | 1 s |
| `VVSyncSmall.cfg` | 2 devices, 3 ops | invariants | 167,222 | 4 s |
| `VVSyncLiveness.cfg` | 2 devices, 2 ops | `EventuallyConverged` | 4,101 | 1 s |
| `VVSyncSafety.cfg` | 3 devices, 2 ops | invariants | 16,364,130 | 12 min 39 s |

### What had to change, in order

1. **"Deadlock reached" on the first run.** Not a bug in the protocol:
   TLC calls any state with no next step a deadlock, and this model has
   one by design (every op spent, everyone converged). Added
   `CHECK_DEADLOCK FALSE` to every config.

2. **Liveness ran at about 20 states a second** (safety did hundreds of
   thousands). Stopped after 10 minutes, took a thread dump: all the
   time was under `Tool.enabled`, i.e. evaluating `ENABLED Pull(d)` for
   the fairness conditions. TLC passes operator arguments unevaluated
   and, inside `ENABLED`, does not cache them, so
   `ImportAll(Import(vv, b), S)` re-evaluated its first argument at
   every use, at every recursion level. Rewrote `ImportAll` so the next
   vector is bound to a value by a set comprehension before recursing.
   Same meaning. Liveness then took 17 s.

3. **Three devices x two ops did not finish.** Stopped at 14 minutes:
   25.5M distinct states, queue still growing by about 1M a minute,
   3.4 GB of disc. The bulk was `inbox`: every device's set of in-flight
   broadcasts multiplies every other state. Rethink: broadcasts are
   unordered and lossy, so the inbox carries no guarantee the safety
   properties lean on. Removed the variable, the `to` parameter on
   `Push` and the `Drop` action; `Deliver(d, b)` now takes any stored
   row of another peer at any time. That allows strictly more than a
   real socket does (redelivery of old rows), so it is sound for
   safety: every behaviour of the old model is a behaviour of the new
   one. Liveness never depended on broadcasts (no fairness on
   `Deliver`). Small config went from 2,985,076 distinct states to
   167,222; the three-device run finished.

   What this gives up: nothing can now be said about broadcasts as
   such (for instance "a row is broadcast at most once"). If a later
   module needs ordered delivery (seq-style), it needs a real channel.

### Do the properties bite?

A model that passes everything proves little until it has been seen to
fail. Four deliberately broken copies, each run against the config named:

| Break | Caught by |
|---|---|
| `Pull` asks by `known` instead of `doc` | `EventuallyConverged` (Liveness) |
| `Ready == TRUE` (imports ignore dependencies) | `DocClosed` (Deps) |
| `Pull` does not merge the server's vv into `known` | `EventuallyConverged` (Liveness) |
| Server acks a push it did not store | `KnownSound` (Small) |

The second one is why `VVSyncDeps.cfg` exists. With two devices the
dependency-blind import passed every check with the identical state
count: an op from `a` can only depend on ops of `b`, which `b` already
holds, so `Ready` is never false. **Two-device configs do not test the
dependency logic at all.** Three devices with one op each is the
smallest that does.

### Open

- `PullSufficient` passes in the pull-by-known mutation, because it is
  stated over `doc`. It checks the negotiation rule, not that `Pull`
  uses it; only liveness ties the two together.
- 3 devices x 3 ops was not tried; from the growth so far it is out of
  reach for exhaustive checking on this machine (simulation mode, or a
  smaller invariant set, would be the way).
- Still out of scope, as the module header says: compaction, rollups,
  trim, crashes, server rewind. The concurrent-push ack / broadcast
  ordering issue in the current seq engine has no counterpart here
  (no seqs, no ordered channel).

## 2026-12-07: general push and direct hand-off (plan phase 0a)

Phase 0a of the vv-sync plan (the plan is in git history; the design it
became is `spec/sync-protocol.md`). Two changes to the model:

- **Push holds ops of any peer.** It was "my own ops past what the
  server is known to hold"; it is now "every op I hold past what the
  server is known to hold, whoever wrote it", landing whole or not at
  all. A header is a list of spans, one per peer at most.
- **`Gossip(d, e)`**: device `d` takes straight from device `e`
  everything `e` holds that `d` lacks. The server sees nothing. No such
  transport exists; the action is there so the protocol is known not to
  lean on a star.

Without `Gossip` the two push rules are the same thing: the only ops a
device can hold that the server lacks are its own.

### Result

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVSyncDeps.cfg` | 3 devices, 1 op | invariants | 15,962 | 1 s |
| `VVSyncSmall.cfg` | 2 devices, 3 ops | invariants | 6,002,085 | 2 min 19 s |
| `VVSyncLiveness.cfg` | 2 devices, 2 ops | `EventuallyConverged` | 37,189 | 10 s |
| `VVSyncSafety.cfg` | 3 devices, 2 ops | invariants | did not finish (below) | |

Gossip is what the growth is: it multiplies the docs a device can hold.

**Three devices x two ops is out of reach exhaustively.** Stopped by a
disc cap (6 GB of TLC scratch) after 28 minutes: 66.0M distinct states,
no violation, 45.1M still on the queue and the queue growing by about
1.4M a minute. It was 16.4M states and 13 minutes before Gossip.

In its place, TLC's simulation mode (random walks, not exhaustive) on
the same config for 5 minutes: about 32M states checked along random
behaviours of up to 60 steps, no violation.

    java -XX:+UseParallelGC -jar ../../local/tla2tools.jar -workers auto -simulate -depth 60 -metadir ../../local/tlc -config VVSyncSafety.cfg VVSync.tla

It runs until stopped. So what is known at three devices: exhaustive at
one op each (`VVSyncDeps.cfg`), sampled at two.

### What had to change

**Rows are spans, not blobs.** The first cut stored each pushed blob as
one row, `[from : VV, to : VV]`. Correct, and 2 devices x 3 ops did not
finish in 10 minutes (it had taken 4 seconds): every stale `known` a
device pushes from makes a distinct blob, and `rows` is a set of them.
The model now stores a blob's spans as separate rows and leaves out the
spans the server already covered. Both are safe for the properties
here, and `Push` says why in its comment: more rows never make an
import do less, and delivering spans one at a time passes through every
state delivering them together reaches. The atomicity that matters is
in `Push` itself (all the spans land in one step), not in how the rows
are filed afterwards.

### Does it bite?

| Break | Caught by |
|---|---|
| `Push` sends only the device's own ops (the old rule) with `Gossip` on | `ServerClosed` (Deps), within 176 states |

That is the case for the general push in one line: with any path
between devices other than the server, an own-ops-only push puts ops on
the server without what they were built on.

The four breaks from 2026-12-05 were not re-run against the new module.

## 2026-12-07: rollups and compaction (plan phase 0b)

Renamed 2026-12-08: this module was `VVSnap.tla`, its rows "snapshots"
and their list the "snapshot chain" (`chain`, `ChainClosed`,
`ChainLinked`). They are rollups now (`spec/sync-protocol.md` "Blobs,
and what is done to them"); the text below uses the new names. Re-run
after the rename: same state counts on all three configs.

New module `VVRollup.tla`: `VVSync.tla` plus the server's list of
rollups, compaction when a rollup lands, and a pull that answers with
rollups as well as spans (no separate bootstrap). `GossipOn` switches
direct hand-off, so the liveness config can leave it out.

The design it checks (`spec/sync-protocol.md`): the server asks for a
rollup at its own vector; a device answers only if its doc holds all
of that vector; on acceptance the server deletes every stored span the
new row covers; a pull reply is the rollups whose vector the device's
does not contain, then the spans ending past the vector it sent.

### Result

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVRollupDeps.cfg` | 3 devices, 1 op, hand-off on | invariants | 321,235 | 18 s |
| `VVRollupSmall.cfg` | 2 devices, 2 ops, hand-off on | invariants | 487,979 | 15 s |
| `VVRollupLiveness.cfg` | 2 devices, 2 ops, hand-off off | `EventuallyConverged` | 216,952 | 1 min 15 s |

Not tried: 2 devices x 3 ops, 3 devices x 2 ops.

One modelling change against `VVSync`: `Deliver` takes any span of ops
the server holds, not any stored row. A row can be compacted away while
its broadcast is still on the wire, so "any stored row" would no longer
cover every real delivery.

### Does it bite?

All against `VVRollupSmall.cfg`:

| Break | Caught by |
|---|---|
| The producer cuts at its own `known` instead of the server's vector | `RollupsClosed` |
| The pull reply leaves out the rollups | `PullSufficient` |
| Compaction deletes every span that starts under the cut (not: ends under it) | `Covered` |

The first is the one the module was written for. `known` is advanced by
headers, one peer at a time, so it can name an op without naming what
that op was created on. Shortest trace found with hand-off off (8
steps):

1. `a` makes op a1 and pushes it; the ack is lost, so `a` still
   believes the server has none of its ops.
2. `b` receives a1 by broadcast, makes b1 on top of it, pushes.
3. `a` receives b1 by broadcast. `a` now knows the server has b1, and
   still does not know it has a1: `known[a]` = {b1}.
4. `a` cuts a rollup at {b1}. b1 was created on a1, which the cut leaves
   out. Nobody can load that rollup.

(With hand-off on there is a second route to the same state: `b` gets
a1 from `a` directly and is the one to push both.)

The server's own vector cannot be in that state: a push lands whole,
and a pusher holds everything its ops were created on.

## 2026-12-07: forgetting and server rewind (plan phase 0c)

New module `VVRewind.tla`: `VVSync.tla` plus two faults, `Forget(d)` (a
device's `known` falls back to any older value) and `Rewind` (the
server's vector and rows fall back to an earlier state of the server,
and every socket drops). `MaxFaults` bounds how many happen in a run.
Two rules are meant to make both harmless: a device that lost its
socket pulls before it pushes, and a completed pull TAKES the server's
vector as `known` where `VVSync` merged it.

`KnownSound` is stated for devices with a live socket only; after a
rewind it is false for everyone until they pull.

Assumed, not modelled: a device never loses ops of its own that it has
pushed (`doc` never shrinks). Rollups and compaction are not in this
module, so rewind and compaction are not checked together.

### Result

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVRewindDeps.cfg` | 3 devices, 1 op, 1 fault, hand-off on | invariants | 192,371 | 5 s |
| `VVRewindSmall.cfg` | 2 devices, 2 ops, 2 faults, hand-off on | invariants | 206,615 | 4 s |
| `VVRewindLiveness.cfg` | 2 devices, 2 ops, 1 fault, hand-off off | `EventuallyConverged` | 59,157 | 12 s |

Liveness here says more than it did: docs never shrink, so converging
after a rewind means everything the server lost was uploaded again.

### Does it bite?

| Break | Caught by |
|---|---|
| Pull merges the server's vector into `known` (the `VVSync` rule) | `KnownSound` (Small); `EventuallyConverged` (Liveness) |
| A device may push after a rewind without pulling first | `ServerClosed` (Small), 6 steps |

The second is worth spelling out, because the server's per-span gap
check does NOT save it:

1. `a` makes a1 and pushes it. `b` receives it.
2. The server rewinds and loses a1.
3. `b` makes b1 on top of a1 and pushes without pulling first.
4. `b` believes the server has a1, so the push holds only b1, starting
   at 0, which is no gap for peer `b`. The server stores b1 without a1.

The gap check compares each span's start with the server's vector for
that span's peer. It says nothing about peers the push leaves out
because the device wrongly thinks the server has them. Pull-before-push
is what closes it: a rewind drops every socket, and the pull's reply
corrects `known` before anything is sent.

`Forget` needed no rule of its own: with the faults on and both rules
in place, every invariant holds.

## 2026-12-08: a device's store goes backwards (plan phase 0d)

New module `VVFork.tla`. The fault the other modules assume away:
`Rollback(d)`, a device's doc and `known` fall back to an earlier state
of that device, losing at least one op of its own, and it carries on.
What it makes next reuses op ids its peer already used. `VVSync`'s
"duplicate, ack anyway" rule would swallow such a push in silence.

To say "a different op under the same id" the model gives every op a
version (a fresh number per `Edit`): `own[d]` is the versions of `d`'s
ops as `d` holds them, `srv[p]` as the server holds them. A chain value
at op n is modelled as what it stands for, the run of versions 1..n.

The design checked (`spec/sync-protocol.md` "Fork check"): on a
completed pull the device compares the server's standing on its own
peer with its own (agree, heal, or cooked); on a push the server takes
only an exact extension, count and chain value. A cooked device stops.
No direct hand-off, no rewind, no rollups in this module.

### Result

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVForkDeps.cfg` | 3 devices, 1 op id, 4 edits, 1 rollback | invariants | 121,629 | 3 s |
| `VVForkSmall.cfg` | 2 devices, 2 op ids, 5 edits, 2 rollbacks | invariants | 972,405 | 16 s |
| `VVForkLiveness.cfg` | 2 devices, 2 op ids, 4 edits, 1 rollback | `EventuallyConverged` | 123,768 | 32 s |

The invariant that matters is `NoForkStored`: ops are never laid over a
different run of their peer's ops, on the server by a push or on a
device by a pull. `NoFalseAlarm` says nobody is cooked unless a store
really went backwards.

### Does it bite?

| Break | Outcome |
|---|---|
| No client check (never cooked; takes its own ops back whenever the server is ahead) | `NoForkStored` fails (Small); `EventuallyConverged` fails (Liveness) |
| No client check and no chain comparison on the server | `NoForkStored` fails (Small) |
| Heal even when the device has made ops since the loss | `NoForkStored` fails (Small) |
| No chain comparison on the server, client check kept | **passes**, identical state count |
| The claim "a device that lost a pushed op never ends up healed" (`NeverHealed`) | fails, as it should: 5 steps |

Two things to take from the table.

The shortest trace for the first break: `a` makes two ops and pushes
them; its store falls back to one op; it makes a different second op;
it pulls and nothing stops it. The device now holds a second op the
server has a different version of.

The fourth row is not a break. In this model the client check alone is
enough, and the server's chain comparison never decides anything: a
device always pulls before it pushes, and the pull catches every
rollback. The server's check is kept in the plan for what this model
has no action for (two live copies of one device, a client that skips
the check), and that reason is an argument, not a result.

### Open

- Nothing checks the fork check together with server rewind or
  compaction. The plan's answer for rewind (a device keeps the chain
  value at every push end, so it can match wherever the server lands)
  is unmodelled.
- `Rollback` takes any closed doc under the current one. That is a
  superset of the device's real earlier states, so it is safe for the
  safety properties.

## 2026-12-08: server rewind with the chain (plan phase 0e)

New module `VVRewindChain.tla`: `VVRewind`'s server rewind under
`VVFork`'s push rule (exact extension, a chain value at both ends of
every span). It closes the first "Open" item of phase 0d, and it covers
the one case in this build where a device uploads another device's ops:
after a rewind.

No device's own store goes backwards here, so no two ops share an id
and a chain value is described by its position. The model tracks which
positions each device has a value for: `ends[d]` for its own peer
(every push end it ever made), `seen[d][p]` for others (the end of every
row header it received, the server's standing at every completed pull).

Assumed, and said in the module: a row's span is imported whole or not
at all.

### Result

| Config | Size | Checks | Distinct states | Time |
|---|---|---|---|---|
| `VVRewindChainDeps.cfg` | 3 devices, 1 op, 1 rewind | invariants | 2,103,119 | 1 min 2 s |
| `VVRewindChainSmall.cfg` | 2 devices, 2 ops, 2 rewinds | invariants | 2,045,276 | 27 s |
| `VVRewindChainLiveness.cfg` | 2 devices, 2 ops, 1 rewind | `EventuallyConverged` | 1,102,865 | 2 min 29 s |

What that says: after a rewind every device can still state the chain
values its push needs (`ServerAtAnEnd`, `HoldingsSeen`), nobody is told
they forked (`NoFalseAlarm`), the server never holds an op without what
it was built on, and everything the server lost comes back.

### Does it bite?

| Break | Caught by |
|---|---|
| A device keeps only its latest chain value, not one per push end | `ServerAtAnEnd` (Small), 4 steps, **no rewind needed** |
| A push holds only the device's own ops | `ServerClosed` (Deps), after a rewind |

The first is stronger than expected. The trace has no rewind in it: a
device pushes, the ack is lost, it edits and pushes again. The second
push records a new value and, if the old one is dropped, the device no
longer has the value at the position the server actually stands at. Its
next pull would call that a fork. So "keep the value at every push end"
is needed for an ordinary lost ack, not only for rewinds. (Dropping
values below a position the server has confirmed would survive lost
acks; it is rewind that needs them all.)

The second is the case for the general push with direct hand-off out of
the picture.

### Still not checked together

A device's store going backwards (`VVFork`) with a server rewind or
with compaction; two live copies of one device.
