import Hostping.Passive.Instances

/-!
No mechanism and no assumption of the contract can be left out: without it, a property fails. Each
theorem has the shortest counterexample (`lake exe explore --trace`), which the kernel runs through
the transition function.
-/

namespace Hostping.Passive

open TransitionSystem

/-- The fault of hostping 0.4.0. A run starts on an error, a second error comes, and the report of
the run does not come: the second error's report repeats the first one once and then forgets it. -/
theorem replaced_repeated_once :
    (system replacedRepeatedOnce).CanReach fun s => ¬ NoEventForgotten replacedRepeatedOnce s :=
  canReach_of_run [⟨.unchanged, true, .hostIdle, false⟩, ⟨.counted, true, .hostIdle, true⟩,
    ⟨.counted, true, .fails, false⟩, ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

/-- Reports that are due have to be written. -/
theorem lost_writes : (system lostWrites).CanReach fun s => ¬ NoEventForgotten lostWrites s :=
  canReach_of_run [⟨.counted, true, .fails, false⟩, ⟨.counted, true, .fails, false⟩] (by decide +kernel)

/-- An event has to stay after its finding ended. -/
theorem ended_dropped : (system endedDropped).CanReach fun s => ¬ NoEventForgotten endedDropped s :=
  canReach_of_run [⟨.counted, true, .fails, false⟩, ⟨.ends, true, .fails, false⟩] (by decide +kernel)

/-- And after a newer one replaced it. -/
theorem replaced_dropped : (system replacedDropped).CanReach fun s => ¬ NoEventForgotten replacedDropped s :=
  canReach_of_run [⟨.counted, true, .fails, false⟩, ⟨.counted, true, .fails, false⟩] (by decide +kernel)

/-- An engine report must not count for an event that it was not handed. -/
theorem any_window : (system anyWindow).CanReach fun s => ¬ CountsAreExact s :=
  canReach_of_run [⟨.counted, true, .hostIdle, false⟩, ⟨.unchanged, true, .hostIdle, true⟩,
    ⟨.counted, true, .hostIdle, false⟩, ⟨.unchanged, true, .hostIdle, true⟩] (by decide +kernel)

/-- And it must count for the one it was handed: else that event is named more often than needed. -/
theorem held_not_counted : (system heldNotCounted).CanReach fun s => ¬ CountsAreExact s :=
  canReach_of_run [⟨.counted, true, .hostIdle, false⟩, ⟨.unchanged, true, .hostIdle, true⟩,
    ⟨.counted, true, .hostIdle, false⟩, ⟨.unchanged, true, .hostIdle, true⟩] (by decide +kernel)

/-- A held report must not stop the passive ones for ever. -/
theorem endless_hold : (system endlessHold).CanReach fun s => ¬ HoldIsLimited endlessHold s :=
  canReach_of_run [⟨.counted, true, .hostIdle, false⟩, ⟨.counted, true, .hostIdle, true⟩,
    ⟨.unchanged, true, .fails, false⟩, ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

/-- But it has to stop them for a while. -/
theorem passive_first : (system passiveFirst).CanReach fun s => ¬ HeldReportFirst passiveFirst s :=
  canReach_of_run [⟨.counted, true, .hostIdle, false⟩, ⟨.counted, true, .hostIdle, true⟩,
    ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

/-- Event 1 is counted at some moment and never named by two reports. -/
theorem not_named {c : Config} {x : (system c).Execution} {n : Nat} (h1 : 1 ≤ (x.state n).counted)
    (h2 : ∀ m, n ≤ m → (x.state m).namedBy 1 < c.reports) : ¬ EveryEventNamed x := fun h => by
  obtain ⟨m, h3, h4⟩ := h 1 (Nat.le_refl _) n h1
  have := h2 m h3
  omega

/-- Without the hold limit, an error is never reported when the RNIC leaves the bus while a report is
held. -/
theorem endless_hold_when_polls_fail :
    ∃ x : (system endlessHold).Execution, LoopRuns x ∧ PollsFail x ∧ ¬ EveryEventNamed x := by
  let on : Action := ⟨.unchanged, true, .fails, false⟩
  let off : Action := ⟨.unchanged, false, .fails, false⟩
  let path : List (system endlessHold).Action := [⟨.unchanged, false, .hostIdle, false⟩,
    ⟨.unchanged, false, .hostIdle, true⟩, ⟨.counted, false, .fails, false⟩, off, off]
  let cycle : List (system endlessHold).Action := [on, off]
  have hc : Closes path cycle := by decide +kernel
  refine ⟨lasso path cycle, fun n _ => ?_, ⟨path.length, fun m hm => ?_⟩, not_named (n := path.length) (by decide +kernel) fun m hm => ?_⟩
  · exact lasso_often hc (by decide +kernel) (P := fun s t => (system endlessHold).Next s t ∧ t ≠ s) 0
      ⟨⟨on, by decide +kernel⟩, by decide +kernel⟩ n
  · exact lasso_always hc (by decide +kernel) (P := fun s => s.failed = true) (by decide +kernel) hm
  · exact lasso_always hc (by decide +kernel) (P := fun s => s.namedBy 1 < endlessHold.reports) (by decide +kernel) hm

/-- Engine runs on every clean poll leave no room for the passive report, so `RunsPause` is needed. -/
theorem runs_without_pause : ∃ x : (system small).Execution, PollsSucceed x ∧ ¬ EveryEventNamed x := by
  let run : Action := ⟨.unchanged, false, .hostIdle, true⟩
  let baseline : Action := ⟨.unchanged, false, .hostIdle, false⟩
  let path : List (system small).Action := [⟨.counted, false, .hostIdle, false⟩, ⟨.ends, false, .hostIdle, true⟩,
    baseline, run, baseline, run]
  let cycle : List (system small).Action := [baseline, run]
  have hc : Closes path cycle := by decide +kernel
  refine ⟨lasso path cycle, fun n _ => ?_, not_named (n := path.length) (by decide +kernel) fun m hm => ?_⟩
  · exact lasso_often hc (by decide +kernel) (P := fun s t => GoodTick small s t ∧ t ≠ s) 0
      ⟨⟨baseline, by decide +kernel, by decide +kernel⟩, by decide +kernel⟩ n
  · exact lasso_always hc (by decide +kernel) (P := fun s => s.namedBy 1 < small.reports) (by decide +kernel) hm

end Hostping.Passive
