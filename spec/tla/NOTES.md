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
- Still out of scope, as the module header says: compaction, snapshots,
  trim, crashes, server rewind. The concurrent-push ack / broadcast
  ordering issue in the current seq engine has no counterpart here
  (no seqs, no ordered channel).
