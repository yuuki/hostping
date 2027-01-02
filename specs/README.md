# Formal models

Three parts of hostping depend on the order in which events happen, and the
number of orders is too large to test by hand. This directory states what must
hold in every order, in [Quint](https://quint-lang.org/):

| Model | Question | Code |
|-------|----------|------|
| `passive_events.qnt` | Is every uncorrectable PCIe link error named by two reports? | `internal/agent/passive.go`, `daemon.tick` |
| `idle_run.qnt` | Do only confirmed runs count for a flapping diagnosis, also across discards and restarts? | `internal/agent/idlehold.go`, `persist.go`, `internal/state` |
| `collective_round.qnt` | Does every stream of a valid collective round sample under the load of all others, and does a round always end? | `zig/src/collective.zig` |

They are checked in two ways:

1. **Model checking** (TLC) shows that the design has the properties below, in
   every reachable state of small instances. It says nothing about the code.
2. **Model-based tests** replay executions of the first two models against the
   real `daemon.tick`, and compare the reports and the main state after every step
   (`Observe` in each test lists it). This is a test, not
   a proof. Nothing replays `collective_round.qnt`: the unit tests of
   `collective.zig` cover that code by hand.

The approach, the script and the test helper come from
[rpingmesh](https://github.com/yuuki/rpingmesh/tree/main/specs).

| File | Contents |
|------|----------|
| `*.qnt` | The models, their properties and their instances |
| `checks.json` | Every model-checking run with its expected outcome |
| `package.json`, `package-lock.json` | The pinned Quint version |
| `../scripts/quint/check.py` | Runs `checks.json` |
| `../internal/agent/*_mbt_test.go` | The model-based tests |
| `../internal/mbttest/` | What they share |
| `../internal/agent/testdata/{passive_events,idle_run}/` | Executions that ordinary `go test` replays, and the digest of their model |

## Running

None of this needs RDMA hardware. The first run downloads Quint and Apalache
(which contains TLC) into `specs/node_modules/` and `.cache/`, at pinned
versions. Their digests are checked, with one exception: the simulator behind
`make test-mbt` and `make update-mbt-traces`, which Quint itself downloads on
platforms other than Linux x86_64, without a check.

```sh
make test-quint                        # all model checks (Node.js 20, Java 21, Python 3.12)
make test-quint QUINT_ONLY=idle_run    # the checks whose label has this text
make test-mbt                          # 1000 new random executions of each replayed model
make test-mbt MBT_TRACES=5000 MBT_STEPS=60
QUINT_SEED=<seed> make test-mbt        # repeat one run of Quint; the test logs its seed
make update-mbt-traces                 # choose the committed executions anew
```

`make test`, and so `make check`, replays the committed executions without
Quint. The workflow `models.yml` runs `make test-quint` and `make test-mbt` on pull
requests that change the models, the tools or the Go code they describe, every
Monday, and when it is started by hand.

## Uncorrectable PCIe link errors

The contract is in
[docs/design.md](../docs/design.md#what-is-reported). A step is one tick of the
daemon: a poll with its passive PCIe reading, the held idle report that the poll
settles, and an engine run or a passive report.

| Property | Meaning |
|----------|---------|
| `NoEventForgotten` | The daemon keeps every error that fewer than two reports have named. |
| `CountsAreExact` | It counts exactly the reports that named an error, also one that was held while a newer error came. So an error that is repeated after a newer one came is named twice, not more often. |
| `NothingOverdue` | A cause that is due waits only for a held idle report, or for the next poll when this one started a run. |
| `HoldIsLimited` | While polls fail, a held report stops a passive one only up to the hold limit. |
| `HeldReportFirst` | No passive report comes before a held report that can still name its causes. |
| `EndedIsDropped` | An error whose finding has ended is dropped after two reports. |
| `EveryEventNamedTwice` | In the end, two reports name every error. |
| `NamedTwiceWhenPollsFail` | So they do when all polls fail from some point on, as for an RNIC that left the bus. |

**This model found a fault in 0.4.0.** When an error was counted just as an idle
run started, and the report of that run was discarded, the next error on the link
replaced the first one before any report had named it. The daemon then repeated the
first error in one report only, and dropped it if a third error came first. The
instance `replaced_repeated_once` describes the old behavior.

What the properties rely on:

- A report that is due is written (`lost_writes`). A passive report that fails to be
  written still counts, and is not retried. The report of an engine run that fails
  to be written does not count; the model does not tell the two apart.
- Clean polls that start no run come again and again. The cooldowns and
  `--idle-interval` provide for this (`NamedTwiceWithoutPause`).
- The daemon keeps running. Errors that are still owed a report are not in
  `--state-dir`, so a restart loses them.

## Streaks across idle runs and restarts

The contract is in [docs/design.md](../docs/design.md#flapping) and in
[docs/operations.md](../docs/operations.md) under `--state-dir`. The model follows
one link. A step is one tick, or the stop, kill or start of the daemon.

| Property | Meaning |
|----------|---------|
| `OnlyConfirmedRunsCount` | The streak is that of the confirmed runs. Discards, stops and restarts add and lose none. |
| `NoInventedStreak` | The streak is never longer than that. |
| `FileHoldsConfirmedRuns` | The state file never holds the streak of an unconfirmed run. |
| `FlappingIsProven` | A flapping diagnosis rests on `--flap-window` confirmed gray runs in a row. |
| `IdleReportsAreConfirmed` | An idle-mode report is written only after a clean poll of an idle host. |
| `RestoredIsRecent` | The last run in a restored file is no older than `--flap-window` idle intervals. A discarded run counts here, so the last run that counted for the streak can be older. |
| `IdleCadenceKept` | A restart does not pull the next scheduled idle run forward, counted from the last one that measured. |
| `HeldIsSettled` | A held report is confirmed or dropped in the end. |

What the properties rely on:

- `IdleCadenceKept` needs an orderly stop. A daemon that is killed while it holds a
  report forgets that the run took place, so the next idle run can come early. The
  other safety properties also hold then (`with_crashes`).
- A scheduled idle run that failed, that the stop interrupted, or that the idle gate
  denied is not in the state file. After a restart the next one can come early.
- The state file can be written. If not, an older file can bring back a streak that
  a clean run has ended since (`failing_saves`).
- `HeldIsSettled` needs polls that succeed again and again.

## Synchronization of a collective round

The contract is in [docs/design.md](../docs/design.md#collective-stress). A step is
what one thread does between two points that the others can see.

| Property | Meaning |
|----------|---------|
| `WritesAfterWarmUp` | No stream writes before all streams are warm. |
| `SamplesAfterPrimers` | No stream samples before every stream has written once. |
| `LoadWhileSampling` | While a stream samples, no other one has left, unless the round has failed. |
| `ValidRoundOverlaps` | In a valid round every stream took all its samples, and every other stream completed a write between the snapshot and the end of every block. |
| `RoundEnds` | The round ends, also when a write fails or a thread cannot be started. |

`RoundEnds` needs every write to end, with or without success (the probe library
has a timeout for that), and a scheduler that lets every thread run again and again.

**A known gap.** `ValidRoundOverlaps` restates what the code checks, and that is weaker
than "every block was measured under load". A stream can be held up between its
snapshot and the first write of a block. A write that another stream completes in
that time satisfies the check, even if that stream then stands still for the whole
block. `ValidRoundIsLoaded` asks for a write after the block has begun, and
`checks.json` expects it to fail. Closing the gap means to take the snapshot after the
first write of a block in `collective.zig`, which needs a run on RDMA hardware.

The model takes atomic operations as sequentially consistent, and the progress
counters of all streams as read at one moment. It has no time, so it does not cover
the check of the start skew.

## Checks that must fail

A property could hold only because a model is too weak. So `checks.json` also has
runs that must fail. Each such instance is the contract without one mechanism or
assumption, for example `no_rollback` or `no_tail_load`; its constant in the model
says what is missing. The `Never…` properties claim that a situation does not
occur; their counterexamples show that the model reaches it.

## Results

All 48 checks end as `checks.json` says. The instances that must pass:

| Instance | Size | States |
|----------|------|--------|
| `passive_events`, `contract` | 3 errors, 3 ticks per interval | 10,310 |
| `passive_events`, `small` (liveness) | 2 errors, 2 ticks per interval | 2,662 |
| `idle_run`, `contract` | flap window 2, 3 ticks per interval | 13,771 |
| `idle_run`, `with_crashes` | the same | 33,735 |
| `collective_round`, `contract` | 2 streams, 2 blocks of 2 writes | 4,531 |
| `collective_round`, `three_streams` | 3 streams, 2 blocks of 1 write | 86,996 |

The results hold for these sizes only. Other limits:

- The engine runs of the first two models take no time, and each model has one link.
- The monitor is real in the model-based tests, but its passive PCIe findings are
  put in by the test. The counting of the windows is not modelled.
- While the reports of engine runs cannot be written, runs that follow each other
  without a pause leave no room for a passive report, and errors that are still owed
  a report pile up. `RunsPause` excludes this in the liveness checks.
- Not modelled, and covered by unit tests only: the idle gate, a rise of the CPU
  load after a run, a report that cannot be written, a state file that cannot be
  written or is of another topology, and how the monitor changes the evidence of a
  finding from window to window.
- `idle_run.qnt` covers the gray streak. The streaks of slow registration and of
  latency take the same path through the code, but no execution compares them.

## The model-based tests

The tests build a daemon on the simulated host of `--sim` and call its `tick`. The
execution chooses what a poll finds, what a run reads, and when the daemon stops or
starts. For `idle_run`, time is the fake clock of `testing/synctest`, and the state
file is a real file. Each test fails unless the executions reach every situation in
a list, such as "killed with a report held".

Six executions of each model are committed. They carry a digest of the model, so a
change of the model without new executions fails.

## Changing the code or a model

- **A test finds a mismatch.** The message names the trace, the step and the field.
  Decide first which side is wrong. If it is the code, fix it. Do not weaken a
  property to make a check pass.
- **The contract changes.** Change the model, then run `make test-quint`,
  `make update-mbt-traces` and `make test-mbt`.
- **A new mechanism.** Add a constant that turns it off, an instance without it, and
  a check in `checks.json` that expects the violation.
- **A new model.** Add it to `checks.json` and to the matrix of the `quint` job in
  `.github/workflows/models.yml`; `make test-scripts` compares the two. If it is
  replayed, add it to `MBT_MODELS` in the `Makefile`.
- **The Quint version.** Change `package.json`, the lock file, `quintVersion` in
  `internal/mbttest` and the evaluator in `scripts/quint/check.py` together.
  `APALACHE_VERSION` and its digest are in the `Makefile`.
