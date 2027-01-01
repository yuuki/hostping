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
   real `daemon.tick`, and compare the state after every step. This is a test, not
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
versions and with a check of their digests.

```sh
make test-quint                        # all model checks (Node.js 20, Java 21, Python 3.12)
make test-quint QUINT_ONLY=idle_run    # the checks whose label has this text
make test-mbt                          # 1000 new random executions of each replayed model
make test-mbt MBT_TRACES=5000 MBT_STEPS=60
QUINT_SEED=<seed> make test-mbt        # repeat one run of Quint; the test logs its seed
make update-mbt-traces                 # choose the committed executions anew
```

`make test`, and so `make check`, replays the committed executions without
Quint. CI runs `make test-quint` and `make test-mbt` every Monday and when the CI
workflow is started by hand, not on pull requests.

## Uncorrectable PCIe link errors

The contract is in
[docs/design.md](../docs/design.md#what-is-reported). A step is one tick of the
daemon: a poll with its passive PCIe reading, the held idle report that the poll
settles, and an engine run or a passive report.

| Property | Meaning |
|----------|---------|
| `NoEventForgotten` | The daemon keeps every error that fewer than two reports have named. |
| `CountsAreHonest` | It counts no report for an error that the report did not name. |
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

- A report that is due is written. A report that fails to be written still counts,
  and is not retried (`lost_writes`).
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
| `RestoredIsRecent` | No restored streak is older than `--flap-window` idle intervals. |
| `IdleCadenceKept` | A restart does not pull the next scheduled idle run forward. |
| `HeldIsSettled` | A held report is confirmed or dropped in the end. |

What the properties rely on:

- `IdleCadenceKept` needs an orderly stop. A daemon that is killed while it holds a
  report forgets that the run took place, so the next idle run can come early. The
  other safety properties also hold then (`with_crashes`).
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
| `LoadWhileSampling` | While a stream samples, no other one has stopped, unless the round has failed. |
| `ValidRoundIsLoaded` | In a valid round every stream took all its samples, and in every block of them every other stream completed a write. |
| `RoundEnds` | The round ends, also when a write fails or a thread cannot be started. |

`RoundEnds` needs every write to end, with or without success (the probe library
has a timeout for that), and a scheduler that lets every thread run again and again.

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

All 44 checks end as `checks.json` says. The instances that must pass:

| Instance | Size | States |
|----------|------|--------|
| `passive_events`, `contract` | 3 errors, 3 ticks per interval | 15,020 |
| `passive_events`, `small` (liveness) | 2 errors, 2 ticks per interval | 3,126 |
| `idle_run`, `contract` | flap window 2, 3 ticks per interval | 13,771 |
| `idle_run`, `with_crashes` | the same | 33,735 |
| `collective_round`, `contract` | 2 streams, 2 blocks of 2 writes | 1,332 |
| `collective_round`, `three_streams` | 3 streams, 2 blocks of 1 write | 11,177 |

The results hold for these sizes only. Other limits:

- The engine runs of the first two models take no time, and each model has one link.
- The monitor is real in the model-based tests, but its passive PCIe findings are
  put in by the test. The counting of the windows is not modelled.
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
  `.github/workflows/ci.yml`; `make test-scripts` compares the two. If it is
  replayed, add it to `MBT_MODELS` in the `Makefile`.
- **The Quint version.** Change `package.json`, the lock file, `quintVersion` in
  `internal/mbttest` and the evaluator in `scripts/quint/check.py` together.
  `APALACHE_VERSION` and its digest are in the `Makefile`.
