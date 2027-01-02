# Formal models

Three parts of hostping depend on the order in which events happen, and the
number of orders is too large to test by hand. This directory states what must
hold in every order, and proves it, in [Lean 4](https://lean-lang.org/):

| Model | Question | Code |
|-------|----------|------|
| `PassiveEvents` | Is every uncorrectable PCIe link error named by two reports? | `internal/agent/passive.go`, `daemon.tick` |
| `IdleRun` | Do only confirmed runs count for a flapping diagnosis, also across discards and restarts? | `internal/agent/idlehold.go`, `persist.go`, `internal/state` |
| `CollectiveRound` | Does every stream of a valid collective round sample under the load of all others, and does a round always end? | `zig/src/collective.zig` |

There are two kinds of evidence, and they are not the same:

1. **The theorems are about the models.** A property below holds in every state
   that the model can reach, for every size that the theorem allows. They say
   nothing about the Go and Zig code.
2. **The traces compare the code with the models.** Tests drive the real code with
   random choices and write down each step. The transition function of the
   theorems then replays the steps. Each one must be enabled, and the model must
   show what the code showed. This is a test, not a proof: another execution
   could still differ.

So the code is not proved correct. A change that breaks a property breaks the
proof if it is made in the model, and the replay, if the recorded executions
reach it, when it is made in the code only.

The approach follows the
[Lean models of Microsoft CCF](https://github.com/microsoft/CCF/tree/main/lean)
and [Lean Mean Tracing Machines](https://arxiv.org/abs/2612.24719).

## Files

| File | Contents |
|------|----------|
| `Hostping/Lts.lean`, `LtsProofs.lean` | Transition systems, infinite behaviours and fairness; the induction principles |
| `Hostping/<Model>/Model.lean` | The state, the actions and `next`, an executable function. Nothing else decides what the model does. |
| `Hostping/<Model>/Properties.lean` | What must hold, definitions only. Read this file and `Model.lean` to know what is claimed. |
| `Hostping/<Model>/Safety.lean`, `Liveness.lean` | The proofs |
| `Hostping/<Model>/Instances.lean` | Small instances, and instances without one mechanism |
| `Hostping/<Model>/Witnesses.lean` | Executions that show that the theorems are not empty, and what breaks without each mechanism |
| `Hostping/<Model>/Trace.lean` | What a line of a recorded execution means in the model |
| `Hostping/Replay.lean`, `Explore.lean`, `Main.lean` | The replay, the exploration of small instances, and the command `models` |
| `traces/*.ndjson` | The committed executions, and `rejected.ndjson`: executions that the models must refuse |
| `../internal/tracetest/`, `../internal/agent/*_trace_test.go`, `../zig/src/round_trace.zig` | What records the executions |

The models use core Lean only, without Mathlib and without a language for
transition systems on top.

## Running

None of this needs RDMA hardware. Install [elan](https://github.com/leanprover/elan);
it gets the version of Lean that `lean-toolchain` names.

```sh
make test-lean                     # build the proofs, explore, replay the committed executions
make test-traces                   # record 1000 new executions of each part, and replay them
make test-traces TRACES=5000 TRACE_SEED=<seed>
make check-proofs                  # let the kernel of Lean check every proof again
make update-traces                 # record the committed executions anew
```

`make test`, and so `make check`, runs the code with the choices of the committed
executions and compares the result with them, without Lean. The workflow
`models.yml` runs the first, the second and the third command on pull requests that
change the models or the code they describe, every Monday, and when it is started
by hand.

What guards the proofs:

- `warningAsError`: a `sorry` does not build.
- `make check-proofs` exports the proofs and gives them to the kernel again. It
  fails if one rests on anything but the three standard axioms `propext`,
  `Classical.choice` and `Quot.sound`. So `native_decide` is out.
- It also searches the sources for `implemented_by`, `extern` and the like, which could
  make `models` run other code than the theorems are about.

## Uncorrectable PCIe link errors

The contract is in
[docs/design.md](../docs/design.md#what-is-reported). A step is one tick of the
daemon: a poll with its passive PCIe reading, the held idle report that the poll
settles, and an engine run or a passive report.

Proved for any number of errors, any hold limit and any interval of at least one tick:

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

The first six are the theorem `safety`, the others `everyEventNamedTwice` and
`namedTwiceWhenPollsFail`.

**A model of this part found a fault in 0.4.0.** When an error was counted just as an
idle run started, and the report of that run was discarded, the next error on the
link replaced the first one before any report had named it. The daemon then repeated
the first error in one report only, and dropped it if a third error came first. The
code was wrong, not the model or the contract. `replacedRepeatedOnce_forgets`
keeps the counterexample, and `passive_events.ndjson` has executions that the old code
does not follow.

What the theorems rely on:

- A report that is due is written (`lostWrites_forgets`). A passive report that fails
  to be written still counts, and is not retried. The report of an engine run that
  fails to be written does not count; the model does not tell the two apart.
- Clean polls that start no run come again and again. The cooldowns and
  `--idle-interval` provide for this (`needs_pause`).
- The daemon keeps running. Errors that are still owed a report are not in
  `--state-dir`, so a restart loses them.

## Streaks across idle runs and restarts

The contract is in [docs/design.md](../docs/design.md#flapping) and in
[docs/operations.md](../docs/operations.md) under `--state-dir`. The model follows
one link. A step is one tick, or the stop, kill or start of the daemon.

Proved for any `--flap-window` and any idle interval:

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

The first six are the theorem `safety`, also for a daemon that can be killed. The
others are `idleCadenceKept` and `heldIsSettled`.

What the theorems rely on:

- `IdleCadenceKept` needs an orderly stop. A daemon that is killed while it holds a
  report forgets that the run took place, so the next idle run can come early
  (`withCrashes_early`). It also needs a flap window of at least 1.
- A scheduled idle run that failed, that the stop interrupted, or that the idle gate
  denied is not in the state file. After a restart the next one can come early.
- The state file can be written. If not, an older file can bring back a streak that
  a clean run has ended since (`failingSaves_invents`).
- `HeldIsSettled` needs polls that succeed again and again (`needs_polls`).

## Synchronization of a collective round

The contract is in [docs/design.md](../docs/design.md#collective-stress). A step is
what one thread does between two points that the others can see.

Proved for any number of streams, blocks and writes per block:

| Property | Meaning |
|----------|---------|
| `WritesAfterWarmUp` | No stream writes before all streams are warm. |
| `SamplesAfterPrimers` | No stream samples before every stream has written once. |
| `LoadWhileSampling` | While a stream samples, no other one has left, unless the round has failed. |
| `ValidRoundOverlaps` | In a valid round every stream took all its samples, and every other stream completed a write between the snapshot and the end of every block. |
| `RoundEnds` | The round ends, also when a write fails or a thread cannot be started. |

The first four are the theorem `safety`, the last one is `roundEnds`. It needs every
write to end, with or without success (the probe library has a timeout for that;
`needs_writes_to_end`), and a scheduler that lets every thread run again and again.

**A known gap.** `ValidRoundOverlaps` restates what the code checks, and that is weaker
than "every block was measured under load". A stream can be held up between its
snapshot and the first write of a block. A write that another stream completes in
that time satisfies the check, even if that stream then stands still for the whole
block. `ValidRoundIsLoaded` asks for a write after the block has begun. It is false,
and `valid_round_without_load` is the counterexample. Here the requirement that the
code checks is too weak. Closing the gap means to take the snapshot after the first
write of a block in `collective.zig`, which needs a run on RDMA hardware.

## What the replay compares

| Model | What the test chooses | What must be the same after every step |
|-------|-----------------------|-----------------------------------------|
| `PassiveEvents` | the error counts of a sample, the poll, a mutual alarm | the reports written and the errors they name, the daemon's record of the errors, the held report, the time since the last report |
| `IdleRun` | the poll, what a run reads, stop, kill, start, reboot | the reports written and their flapping diagnosis, the streak, the held report, the state file |
| `CollectiveRound` | the order of the threads, failures of a write, of the clock and of a thread's start | every value read from or left in the shared counters and flags, and the result of the round |

The daemon is the real one on the simulated host of `--sim`; its `tick` is called with
a fake clock, and the state file is a real file. In the collective round the real
threads run the real `worker`, `drive` and `run`. Only the atomic values are replaced, by
ones that let one thread run at a time, in a random order that the seed decides. In the
shipped library they are `std.atomic.Value`.

The tests fail unless the executions reach every situation in a list, such as "killed
with a report held", so they cannot pass because nothing happened.

`Recording.replay_explains` and `Explains.reachable` connect the two kinds of
evidence: each state of an accepted execution is a reachable state of the model, so
the theorems hold for it.

`rejected.ndjson` has changed executions, each with the error that it must cause. If
the replay no longer saw a difference, they would be accepted, and `make test-lean`
would fail.

## Limits

- The models leave out the contents of reports, other than which errors and
  diagnoses they name, and everything that no property speaks of.
- The engine runs of the first two models take no time, and each model has one link.
- The passive PCIe findings are put in by the test. The counting of the windows is not
  modelled.
- While the reports of engine runs cannot be written, runs that follow each other
  without a pause leave no room for a passive report, and errors that are still owed
  a report pile up. `RunsPause` excludes this in the liveness theorem.
- Not modelled, and covered by unit tests only: the idle gate, a rise of the CPU
  load after a run, a report that cannot be written, a state file that cannot be
  written or is of another topology, and how the monitor changes the evidence of a
  finding from window to window.
- `IdleRun` covers the gray streak. The streaks of slow registration and of latency
  take the same path through the code, but no execution compares them.
- `CollectiveRound` takes atomic operations as sequentially consistent, and so does
  its recorder. Neither shows that the memory orders in `collective.zig` are strong
  enough.
- A write of the model is one event. The real one in `verbs_linux.zig` is a pair of
  writes that can fail after the first; the recorder uses a fake instead. Nothing here
  replaces a run on RDMA hardware.
- The blocks of the model have equal size. In `collective.zig` they can differ by one
  write, and the recorder uses equal ones.
- The model of the round has no time, so it does not cover the check of the start skew.
- Each theorem trusts the kernel of Lean, and that `Properties.lean` says what we mean.

## From Quint to Lean

These models replace three models in Quint that TLC checked, with the same names of
the properties. Before Quint was removed, the two were compared:

- **States.** `models explore` walks through the instances that TLC checked. With the
  models as they were in Quint, the number of reachable states and the depth were the
  same in all six. `Main.lean` keeps the numbers of today.
- **Transitions.** 1,800 executions that Quint sampled were run on the Lean models,
  and after each step the states were the same. In about 47,000 of the 120,000 steps
  the round was already over and nothing happened.
- **Properties.** All 48 checks have a counterpart. What had to pass is a theorem,
  and now for all sizes. What had to fail, or had to be reachable, is an execution in
  `Witnesses.lean`, which the kernel checks.

| Instance | Size | States in Quint | States in Lean |
|----------|------|-----------------|----------------|
| `PassiveEvents`, `contract` | 3 errors, 3 ticks per interval | 10,310 | 10,310 |
| `PassiveEvents`, `small` | 2 errors, 2 ticks per interval | 2,662 | 2,662 |
| `IdleRun`, `contract` | flap window 2, 3 ticks per interval | 13,771 | 13,771 |
| `IdleRun`, `withCrashes` | the same | 33,735 | 33,735 |
| `CollectiveRound`, `contract` | 2 streams, 2 blocks of 2 writes | 4,531 | 8,734 |
| `CollectiveRound`, `threeStreams` | 3 streams; 2 blocks of 1 write in Quint, 1 block of 1 write in Lean | 86,996 | 97,943 |

The collective round was refined after the comparison. The model in Quint read the
progress of all streams at one moment and had no failing clock. The code reads one
counter after the other, and its clock can fail, so the replay would have refused
correct executions. Here the model was too coarse; the code was right. The refined
model still follows all 800 executions of the two instances that Quint sampled, when
its finer steps are put together.

## Changing the code or a model

- **`make test` says that the code behaves differently.** If that is not meant, fix the
  code. If it is, run `make update-traces` and `make test-lean`.
- **The replay refuses an execution.** The message has the line and what differs.
  Decide first which side is wrong: the code, the model or the contract. Keep the
  execution as a regression test: its seed in the committed file, or a unit test. Do
  not weaken a property or add an assumption to make a check pass.
- **The contract changes.** Change `Model.lean` and, if needed, `Properties.lean`, then
  the proofs. Run `make test-lean test-traces check-proofs`. The numbers in `Main.lean`
  change with the model; look at why before you take the new ones.
- **A new mechanism.** Add a field to `Config` that turns it off, and a witness that
  shows what breaks without it.
- **A new model.** Add its directory, its instances and its replay to `Main.lean`, its
  file to `test-lean` in the `Makefile`, and its code to the paths in
  `.github/workflows/models.yml`.
- **The Lean version.** Change `lean-toolchain` and run all three commands. The version of
  elan and its digest are in `models.yml`.
