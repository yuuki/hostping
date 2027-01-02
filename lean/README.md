# Formal models and proofs

Three parts of hostping depend on the order in which events happen, and the
number of orders is too large to test by hand. This directory states in
[Lean 4](https://lean-lang.org/) what must hold in every order, and proves it:

| Model | Question | Code |
|-------|----------|------|
| `Passive` | Is every uncorrectable PCIe link error named by two reports? | `internal/agent/passive.go`, `daemon.tick` |
| `IdleRun` | Do only confirmed runs count for a flapping diagnosis, also across discards and restarts? | `internal/agent/idlehold.go`, `persist.go`, `internal/state` |
| `Collective` | Does every stream of a valid collective round sample under the load of all others, and does a round always end? | `zig/src/collective.zig` |

## What is proved, and what is tested

These are two different claims. Do not read one for the other.

1. **The models are proved correct.** The theorems hold for every reachable state or
   fair execution of a model, for every size of it. Lean's kernel checks the
   proofs. They say nothing about the Go and Zig code.
2. **The code is tested against the models.** Tests record what the real code does, and
   the program `replay` runs the same actions through the *same* transition
   function that the theorems are about. It compares the state and the reports
   after every step. This finds differences in the executions that were recorded.
   It does not prove that there are none in others.

For a recorded execution that is accepted, both together say more than a test:
every state in it is a reachable state of the model, so the safety theorems hold
of the recorded fields.

The layout follows the [verification of Microsoft
CCF](https://github.com/microsoft/CCF/tree/main/lean). No DSL and no library outside
the Lean toolchain is used.

| File | Contents |
|------|----------|
| `Hostping/TransitionSystem.lean` | What a transition system, a reachable state and a fair execution are |
| `Hostping/*/Model.lean` | The state and the transition function. Definitions only |
| `Hostping/*/Properties.lean` | The contract, the properties and the fairness assumptions. Definitions only |
| `Hostping/*/Proofs.lean`, `Liveness.lean` | The inductive invariants and the lemmas |
| `Hostping/*/Theorems.lean` | The theorems, each with a `_witness` |
| `Hostping/*/Counterexamples.lean` | What goes wrong without one mechanism or assumption |
| `Hostping/*/Instances.lean` | The small instances |
| `Main/Explore.lean` | Explores the small instances exhaustively |
| `Replay/`, `Main/Replay.lean` | The trace checker |
| `rejected/` | Traces that the checker must refuse |

To review a claim, read `Model.lean`, `Properties.lean` and `Theorems.lean`. The other
files need no trust: Lean checks them.

## Running

None of this needs RDMA hardware. [elan](https://github.com/leanprover/elan) installs
the Lean version in `lean-toolchain`.

```sh
make test-lean                     # the proofs, the axioms, the small instances, the committed traces
make test-traces                   # 1000 new random executions of each part, replayed in the models
make test-traces TRACES=5000
make test-traces TRACE_SEED=<seed> # repeat a run; the log has the seed
make update-traces                 # choose the committed traces anew
```

`make test-lean` takes about three minutes, most of it for building the proofs and
for checking them a second time; `make test-traces` takes about one. `make test`
needs no Lean: it runs the actions of the committed traces again and compares
every line. `models.yml` runs the first two on pull requests that change the
models or the code, every Monday, and when it is started by hand.

`make test-lean` fails on `sorry`, `admit` and `native_decide`, and on every axiom but
`propext`, `Classical.choice` and `Quot.sound`, which Lean's own logic is built on.

## Proved properties

"Contract" means that every mechanism of the design is on. The sizes are free: the
report count and the hold limit, `--flap-window`, the idle interval, the number of
streams, blocks and writes.

### `Passive`: uncorrectable PCIe link errors

The contract is in [docs/design.md](../docs/design.md#what-is-reported). A step is one tick
of the daemon: a poll with its passive PCIe reading, the held idle report that the
poll settles, and an engine run or a passive report.

| Theorem | Meaning |
|---------|---------|
| `no_event_forgotten` | The daemon keeps every error that fewer than two reports have named. |
| `counts_are_exact` | It counts exactly the reports that named an error, also one that was held while a newer error came. |
| `nothing_overdue` | A cause that is due waits only for a held idle report, or for the next poll when this one started a run. |
| `hold_is_limited` | While polls fail, a held report stops a passive one only up to the hold limit. |
| `held_report_first` | No passive report comes before a held report that can still name its causes. |
| `ended_is_dropped` | An error whose finding has ended is dropped after two reports. |
| `every_event_is_named` | Liveness: in the end, two reports name every error. |
| `every_event_is_named_when_polls_fail` | Liveness: so they do when all polls fail from some point on, as for an RNIC that left the bus. |

What they rely on:

- A report that is due is written (`lost_writes`). A passive report that fails to be
  written still counts, and is not retried. The report of an engine run that fails
  to be written does not count; the model does not tell the two apart.
- `every_event_is_named` needs polls that succeed again and again, and clean polls
  that start no run again and again. The cooldowns and `--idle-interval` provide for
  the second (`runs_without_pause`).
- The daemon keeps running. Errors that are still owed a report are not in
  `--state-dir`, so a restart loses them.

### `IdleRun`: streaks across idle runs and restarts

The contract is in [docs/design.md](../docs/design.md#flapping) and in
[docs/operations.md](../docs/operations.md) under `--state-dir`. The model follows one link. A
step is one tick, or the stop, kill or start of the daemon.

| Theorem | Meaning |
|---------|---------|
| `only_confirmed_runs_count` | The streak is that of the confirmed runs. Discards, stops, kills and restarts add and lose none. |
| `no_invented_streak` | The streak is never longer than that. |
| `file_holds_confirmed_runs` | The state file never holds the streak of an unconfirmed run, unless it is too old to be restored. |
| `flapping_is_proven` | A flapping diagnosis rests on `--flap-window` confirmed gray runs in a row. |
| `idle_reports_are_confirmed` | An idle-mode report is written only after a clean poll of an idle host. |
| `restored_is_recent` | The last run in a restored file is no older than `--flap-window` idle intervals. A discarded run counts here, so the last run that counted for the streak can be older. |
| `idle_cadence_kept` | A restart does not pull the next scheduled idle run forward, counted from the last one that measured. |
| `held_is_settled` | Liveness: a held report is confirmed or dropped in the end. |

What they rely on:

- `idle_cadence_kept` needs an orderly stop. A daemon that is killed while it holds a
  report forgets that the run took place, so the next idle run can come early
  (`crash_pulls_run_forward`).
- A scheduled idle run that failed, that the stop interrupted, or that the idle gate
  denied is not in the state file. After a restart the next one can come early.
- The state file can be written. If not, an older file can bring back a streak that
  a clean run has ended since (`failing_saves`).
- `held_is_settled` needs polls that succeed again and again
  (`held_for_ever_when_polls_fail`).

### `Collective`: synchronization of a collective round

The contract is in [docs/design.md](../docs/design.md#collective-stress). A step is what one
thread does between two points that the others can see.

| Theorem | Meaning |
|---------|---------|
| `writes_after_warm_up` | No stream writes before all streams are warm. |
| `samples_after_primers` | No stream samples before every stream has written once. |
| `load_while_sampling` | While a stream samples, no other one has left, unless the round has failed. |
| `valid_round_overlaps` | In a valid round every stream took all its samples, and every other stream completed a write between the snapshot and the end of every block. |
| `round_always_ends` | Liveness: the round ends, also when a write fails or a thread cannot be started. |
| `blocks_positive`, `blocks_cover`, `blocks_not_empty` | The code's division into blocks holds every sample, and no block is empty. |

What they rely on:

- `round_always_ends` needs a scheduler that lets every thread run again and again, and
  every write to end, with or without success (`hanging_write`). The timeout of a work
  request in the probe library provides for the second.
- Atomic operations are sequentially consistent, and a stream reads the progress
  counters of all others at one moment. The code uses acquire and release, and reads
  them one by one.

### No empty claims

A theorem could hold only because its model does nothing. So each theorem has a
`_witness`: a reachable state, or a fair execution, in which the situation that the
theorem is about really occurs. And each mechanism of the contract has a theorem in
`Counterexamples.lean` that shows the violation without it. `waitsSeeFailure` and
`tailSeesFailure`, for example, are needed for the end of a round only, which
`waits_ignore_failure` and `tail_ignores_failure` show with endless executions.

## Trace validation

| | `Passive` | `IdleRun` | `Collective` |
|---|---|---|---|
| Recorder | `internal/agent/passive_trace_test.go` | `internal/agent/idle_run_trace_test.go` | `zig/src/collective_trace.zig` |
| What runs | The real `daemon.tick` on the simulated host of `--sim` | The same, with a real state file and the fake clock of `testing/synctest` | The real `Group.drive` in real threads |
| The test chooses | What the passive reading finds, the poll, when a run is asked for | The poll, the reading of the link, stop, kill, start, reboot | Which thread runs next, which write fails, whether a thread starts |
| Compared | The causes of every report, the daemon's record of each error, the held report, the time since each cause was named | The streak, the held report, the state file on disk, every report | Where the stream is, both barriers, the done count, the failure flag, whether the round is valid |

For every step `replay` checks that the model allows the action in its state, and that
the fields of the next state are those that the code showed. An execution without its
last line is refused, so a recorder that stops early does not pass.

`traceSuite.situations` in each Go test lists what the executions must reach, such as
"killed with a report held". The Zig test requires a valid round, a failed one, and one
without a thread. The executions that are committed
(`internal/agent/testdata/traces/`, `zig/src/testdata/collective.ndjson`) reach them all.

The trace checker was tried on code with a fault put in. It refused all 15: among them the
fault of 0.4.0, a discarded run that stays in the streak, a stop that forgets the
held run, a busy host that confirms a run, and a round without one of its barriers or
without the overlap check. Some of these traces are in `rejected/`, with a few that were
changed by hand, and `make test-lean` checks that they stay refused.

What the traces do not cover:

- The hooks of the Zig recorder let one thread run at a time, from one point of the
  model to the next. So no trace has two threads inside one such part at once, or
  shows an effect of weak memory order. The writes are stand-ins, not RDMA.
- The hooks are empty unless the stream type of a test asks for them: the machine
  code of the released library is the same with and without them. It was not run on
  RDMA hardware for this.
- The monitor is real, but its passive PCIe findings are put in by the test. The
  counting of the windows is not covered.
- The streaks of slow registration and of latency take the same path through the code
  as the gray streak, but no trace compares them.

## Faults and gaps

- **A fault in 0.4.0, in the code.** When an error was counted just as an idle run
  started, and the report of that run was discarded, the next error on the link
  replaced the first one before any report had named it. The daemon then repeated
  the first error in one report only, and dropped it if a third error came first. The
  requirement was right and the code was wrong; it is fixed (#98).
  `replaced_repeated_once` proves that the old behavior breaks the requirement, and
  `rejected/replaced_event_named_once.ndjson` is an execution of it.
- **An open gap, in the requirement.** `valid_round_overlaps` restates what the code
  checks, and that is weaker than "every block was measured under load". A stream can
  be held up between its snapshot and the first write of a block. A write that
  another stream completes in that time satisfies the check, even if that stream then
  stands still for the whole block. `valid_round_is_not_loaded` proves that the
  stronger `ValidRoundIsLoaded` is false. Closing the gap means to take the snapshot
  after the first write of a block in `collective.zig`, which needs a run on RDMA
  hardware.

The move to Lean found no new difference between the code and the models.

## Limits

- The engine runs of `Passive` and `IdleRun` take no time, and each model has one link.
- While the reports of engine runs cannot be written, runs that follow each other
  without a pause leave no room for a passive report, and errors that are still owed
  a report pile up. `RunsPause` excludes this in `every_event_is_named`.
- `Collective` has no time, so it does not cover the check of the start skew.
- Not modelled, and covered by unit tests only: the idle gate, a rise of the CPU load
  after a run, a report that cannot be written, a state file that cannot be written or
  is of another topology, how the monitor counts windows and changes the evidence of a
  finding, and the matching of completions in the mutual probe.
- What has to be trusted: Lean's kernel, that `Model.lean` and `Properties.lean` say
  what the contract means, and, for the traces, Lean's compiler and the recorders.

## Comparison with the earlier Quint models

These models replace three Quint models that TLC checked. Before those were removed,
the complete state graphs of both were compared: every instance has the same
reachable states, field by field, and the same transitions.

| Instances | States, transitions of the contract | Others |
|-----------|------------------------|--------|
| `passive_events`, 10 | 10,310, 143,960 | `small` and 8 without one mechanism or assumption |
| `idle_run`, 11 | 13,771, 78,454 | `with_crashes`, `failing_saves` and 8 without one mechanism |
| `collective_round`, 8 | 4,531, 8,353 | `three_streams` (86,996, 212,220) and 6 without one mechanism |

`explore` still checks each safety property on these instances, with the expected
violations, and the temporal checks of TLC are now theorems and endless
counterexamples. So each of the 48 checks has a counterpart, and what TLC showed for
fixed sizes now holds for every size. Commit
`f87e882` has both versions and the script that compared them
(`scripts/lean/parity.py`).

## Changing the code or a model

- **A trace is refused.** The message names the file, the line and the field. Decide
  first which side is wrong: the code, the model, or the requirement. If it is the
  code, fix it, and add the execution to `rejected/` or a test. Do not weaken a
  property or add an assumption to make a proof pass.
- **The contract changes.** Change `Model.lean` or `Properties.lean`, repair the proofs,
  then run `make test-lean`, `make update-traces` and `make test-traces`.
- **A new mechanism.** Add a switch to the model's `Config`, require it in the contract,
  and prove in `Counterexamples.lean` what breaks without it.
- **The Lean version.** Change `lean-toolchain` and the digest in
  `.github/workflows/models.yml` together.
