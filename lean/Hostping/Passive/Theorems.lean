import Hostping.Passive.Liveness
import Hostping.Passive.Instances

/-!
# What is proved of the reports of uncorrectable PCIe link errors

The theorems hold for every size of an instance: any `--idle-interval`, any hold limit, any number of
reports that an event needs, and any number of events. They are about the model. That the daemon
behaves like the model is tested, not proved (`lean/README.md`).

Each theorem has a witness: a state or an execution that satisfies its premises, so that it does not
hold for want of a case. `Counterexamples.lean` proves that no mechanism can be left out.
-/

namespace Hostping.Passive

open TransitionSystem

variable {c : Config}

/-- An event that too few reports named is never forgotten. -/
theorem no_event_forgotten (hc : c.Contract) {s : State} (h : (system c).Reachable s) : NoEventForgotten c s :=
  (inv_reachable hc h).kept

/-- Three events are owed at the same time, one of them not named at all. -/
theorem no_event_forgotten_witness : (system traced).CanReach fun s =>
    (∀ e ≤ 3, 1 ≤ e → s.namedBy e < 2) ∧ s.namedBy 3 = 0 ∧ s.counted = 3 :=
  canReach_of_run [⟨.unchanged, false, .hostIdle, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.counted, false, .hostIdle, false⟩, ⟨.counted, false, .fails, false⟩, ⟨.counted, false, .hostIdle, true⟩]
    (by decide +kernel)

/-- The daemon counts exactly the reports that named an event. -/
theorem counts_are_exact (hc : c.Contract) {s : State} (h : (system c).Reachable s) : CountsAreExact s :=
  ⟨(inv_reachable hc h).count, (inv_reachable hc h).exact⟩

/-- A tracked event and an earlier one have both been named once. -/
theorem counts_are_exact_witness : (system traced).CanReach fun s =>
    s.track.win = 2 ∧ s.track.reports = 1 ∧ s.track.previous = [⟨1, 1⟩] :=
  canReach_of_run [⟨.unchanged, false, .hostIdle, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.counted, false, .fails, false⟩, ⟨.unchanged, false, .fails, false⟩] (by decide +kernel)

/-- A cause that is due waits only for a held report, or for the next poll after a run. -/
theorem nothing_overdue (hc : c.Contract) {s : State} (h : (system c).Reachable s) : NothingOverdue c s :=
  (system c).after_any_step (P := NothingOverdue c) (by simp [NothingOverdue, Due, init])
    (fun _ a _ hs => (step_eq hs).2 ▸ (tick_properties hc _ a).1) h

/-- A cause is due and waits. -/
theorem nothing_overdue_witness : (system traced).CanReach fun s => Due traced s ∧ s.held.held = true :=
  canReach_of_run [⟨.unchanged, false, .hostIdle, false⟩, ⟨.counted, false, .hostIdle, true⟩] (by decide +kernel)

/-- While polls fail, a cause that is due waits no longer than the hold limit. -/
theorem hold_is_limited (hc : c.Contract) {s : State} (h : (system c).Reachable s) : HoldIsLimited c s :=
  (system c).after_any_step (P := HoldIsLimited c) (by simp [HoldIsLimited, Due, init])
    (fun _ a _ hs => (step_eq hs).2 ▸ (tick_properties hc _ a).2.1) h

/-- A failed poll holds the passive report back. -/
theorem hold_is_limited_witness : (system traced).CanReach fun s => Due traced s ∧ s.failed = true :=
  canReach_of_run [⟨.unchanged, false, .hostIdle, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.unchanged, false, .fails, false⟩] (by decide +kernel)

/-- No passive report comes before a held report that can still name its causes. -/
theorem held_report_first (hc : c.Contract) {s : State} (h : (system c).Reachable s) : HeldReportFirst c s :=
  (system c).after_any_step (P := HeldReportFirst c) (by simp [HeldReportFirst, init])
    (fun _ a _ hs => (step_eq hs).2 ▸ (tick_properties hc _ a).2.2) h

/-- A passive report is written past the hold limit, while the other one is still held. -/
theorem held_report_first_witness : (system traced).CanReach fun s =>
    (∃ r ∈ s.written, r.kind = .passive) ∧ s.held.held = true :=
  canReach_of_run [⟨.unchanged, false, .hostIdle, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.unchanged, false, .fails, false⟩, ⟨.unchanged, false, .fails, false⟩] (by decide +kernel)

/-- An error whose finding has ended is dropped once enough reports named it. -/
theorem ended_is_dropped (hc : c.Contract) {s : State} (h : (system c).Reachable s) : EndedIsDropped c s :=
  (inv_reachable hc h).ended

/-- A finding ended while the event is owed a report. -/
theorem ended_is_dropped_witness : (system traced).CanReach fun s => s.track.ended = true ∧ s.track.reports = 1 :=
  canReach_of_run [⟨.counted, false, .hostIdle, false⟩, ⟨.ends, false, .hostIdle, false⟩] (by decide +kernel)

/-- In the end, enough reports name every event, if polls succeed again and again and the engine runs
leave room for a passive report again and again. -/
theorem every_event_is_named (hc : c.Contract) (x : (system c).Execution) (h1 : PollsSucceed x) (h2 : RunsPause x) :
    EveryEventNamed x := every_event_named hc x h1 h2

/-- An event is counted, and then quiet ticks follow for ever. -/
theorem every_event_is_named_witness :
    ∃ x : (system traced).Execution, PollsSucceed x ∧ RunsPause x ∧ ∃ n, 1 ≤ (x.state n).counted := by
  let path : List (system traced).Action := [⟨.counted, false, .hostIdle, false⟩, ⟨.ends, false, .hostIdle, false⟩,
    ⟨.unchanged, false, .hostIdle, false⟩, ⟨.unchanged, false, .hostIdle, false⟩, ⟨.unchanged, false, .hostIdle, false⟩,
    ⟨.unchanged, false, .hostIdle, false⟩]
  let on : Action := ⟨.unchanged, true, .hostIdle, false⟩
  let off : Action := ⟨.unchanged, false, .hostIdle, false⟩
  let cycle : List (system traced).Action := [on, off, off, off, off]
  have hc : Closes path cycle := by decide +kernel
  have hquiet := fun n => lasso_often hc (by decide +kernel) (P := fun s t => QuietTick traced s t ∧ t ≠ s) 0
    ⟨⟨on, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel⟩, by decide +kernel⟩ n
  refine ⟨lasso path cycle, fun n _ => ?_, fun _ => hquiet, 1, by decide +kernel⟩
  obtain ⟨m, hm, ⟨a, -, h1, -, h2⟩, h3⟩ := hquiet n
  exact ⟨m, hm, ⟨a, h1, h2⟩, h3⟩

/-- So they do if every poll fails from some moment on, as for an RNIC that left the bus. -/
theorem every_event_is_named_when_polls_fail (hc : c.Contract) (x : (system c).Execution) (h1 : LoopRuns x)
    (h2 : PollsFail x) : EveryEventNamed x := named_when_polls_fail hc x h1 h2

/-- A run is held, an event is counted, and every poll fails from then on. -/
theorem every_event_is_named_when_polls_fail_witness :
    ∃ x : (system traced).Execution, LoopRuns x ∧ PollsFail x ∧ ∃ n, 1 ≤ (x.state n).counted := by
  let on : Action := ⟨.unchanged, true, .fails, false⟩
  let off : Action := ⟨.unchanged, false, .fails, false⟩
  let path : List (system traced).Action := [⟨.unchanged, false, .hostIdle, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.counted, false, .fails, false⟩, ⟨.ends, false, .fails, false⟩, off, off, off, off, off]
  let cycle : List (system traced).Action := [on, off, off, off, off]
  have hc : Closes path cycle := by decide +kernel
  refine ⟨lasso path cycle, fun n _ => ?_, ⟨path.length, fun m hm => ?_⟩, 3, by decide +kernel⟩
  · exact lasso_often hc (by decide +kernel) (P := fun s t => (system traced).Next s t ∧ t ≠ s) 0
      ⟨⟨on, by decide +kernel⟩, by decide +kernel⟩ n
  · exact lasso_always hc (by decide +kernel) (P := fun s => s.failed = true) (by decide +kernel) hm

end Hostping.Passive
