import Hostping.PassiveEvents.Liveness
import Hostping.PassiveEvents.Instances

/-!
# The theorems are not empty

Concrete executions, checked by the kernel: the situations that the properties speak of
occur, the assumptions of the liveness theorems can be met, and without any one
mechanism or assumption a property fails.
-/

namespace Hostping.PassiveEvents.Witnesses

open Lts

/-! ## The contract reaches what the properties speak of -/

theorem contract_holds : contract.Contract ∧ small.Contract ∧ replayed.Contract := by decide

/-- `NoEventForgotten`, `CountsAreExact`: two events are owed at the same time, -/
theorem two_owed : ∃ s, (system contract).Reachable s ∧ 2 ≤ s.track.previous.length :=
  exists_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.counted, false, .hostBusy, false⟩] (by decide +kernel)

/-- and a report is held that names an event which a newer one replaced. -/
theorem stale_held : ∃ s, (system contract).Reachable s ∧
    (s.held.held = true ∧ s.held.win ≠ 0 ∧ s.held.win ≠ s.track.win) :=
  exists_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.counted, false, .hostBusy, false⟩] (by decide +kernel)

/-- `HeldReportFirst`: one tick writes the held report and a passive one, -/
theorem both_kinds : ∃ s, (system contract).Reachable s ∧
    s.written.map (·.kind) = [.engine, .passive] :=
  exists_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, true, .hostIdle, false⟩] (by decide +kernel)

/-- and a passive report is written while another one is held. -/
theorem passive_past_limit : ∃ s, (system contract).Reachable s ∧
    (s.held.held = true ∧ s.written.map (·.kind) = [.passive]) :=
  exists_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

/-- `NothingOverdue`: a cause is due and waits for the next poll, -/
theorem due_after_run : ∃ s, (system contract).Reachable s ∧
    (due contract s = true ∧ s.held.held = false) :=
  exists_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.counted, false, .hostBusy, false⟩, ⟨.ends, false, .hostBusy, true⟩] (by decide +kernel)

/-- `HoldIsLimited`: and one waits while the poll fails. -/
theorem due_while_failing : ∃ s, (system contract).Reachable s ∧
    (due contract s = true ∧ s.failed = true) :=
  exists_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

/-- `EndedIsDropped`: an ended event is still owed a report. -/
theorem ended_owed : ∃ s, (system contract).Reachable s ∧ s.track.ended = true :=
  exists_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.ends, false, .hostBusy, false⟩] (by decide +kernel)

/-- Three events are all named twice. -/
theorem all_named : ∃ s, (system contract).Reachable s ∧ s.named = [2, 2, 2] :=
  exists_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.counted, false, .hostBusy, false⟩,
    ⟨.counted, false, .hostBusy, false⟩, ⟨.ends, true, .hostBusy, false⟩] (by decide +kernel)

/-! ## Without a mechanism or an assumption a property fails -/

theorem lostWrites_forgets : ¬ (system lostWrites).Invariant NoEventForgotten :=
  not_invariant_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.ends, true, .hostBusy, false⟩] (by decide +kernel)

theorem endedDropped_forgets : ¬ (system endedDropped).Invariant NoEventForgotten :=
  not_invariant_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.ends, false, .hostBusy, false⟩] (by decide +kernel)

theorem replacedDropped_forgets : ¬ (system replacedDropped).Invariant NoEventForgotten :=
  not_invariant_of_after [⟨.counted, false, .hostBusy, false⟩, ⟨.counted, false, .hostBusy, false⟩] (by decide +kernel)

/-- The fault of 0.4.0. `TestPassiveWatchOwesReplacedErrorsTwoReports` and the
traces cover the code. -/
theorem replacedRepeatedOnce_forgets : ¬ (system replacedRepeatedOnce).Invariant NoEventForgotten :=
  not_invariant_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.counted, false, .hostBusy, false⟩, ⟨.counted, false, .hostBusy, false⟩] (by decide +kernel)

theorem anyWindow_miscounts : ¬ (system anyWindow).Invariant CountsAreExact :=
  not_invariant_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.ends, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, false⟩] (by decide +kernel)

/-- An event would be named three times. -/
theorem heldNotCounted_miscounts : ¬ (system heldNotCounted).Invariant CountsAreExact :=
  not_invariant_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, true⟩,
    ⟨.ends, false, .hostBusy, false⟩, ⟨.counted, false, .hostIdle, false⟩] (by decide +kernel)

theorem endlessHold_holds_on : ¬ (system endlessHold).Invariant (HoldIsLimited endlessHold) :=
  not_invariant_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, true, .fails, false⟩] (by decide +kernel)

theorem passiveFirst_overtakes : ¬ (system passiveFirst).Invariant (HeldReportFirst passiveFirst) :=
  not_invariant_of_after [⟨.unchanged, false, .hostBusy, false⟩, ⟨.unchanged, false, .hostIdle, true⟩,
    ⟨.unchanged, true, .hostBusy, false⟩] (by decide +kernel)

/-- The theorems ask for an interval of at least one tick, and need it. The daemon has one:
it never repeats a cause faster than once a minute (`passiveMinPace`). -/
theorem no_interval_is_overdue :
    ¬ (system { small with every := 0 }).Invariant (NothingOverdue { small with every := 0 }) :=
  not_invariant_of_after [⟨.counted, false, .hostBusy, false⟩] (by decide +kernel)

/-! ## Liveness: the assumptions can be met, and are needed -/

/-- An error is counted and ends, and quiet polls follow for ever. -/
def quietStem : List (Option Action) :=
  [some ⟨.counted, false, .hostBusy, false⟩, some ⟨.ends, false, .hostBusy, false⟩,
    some ⟨.unchanged, false, .hostBusy, false⟩, some ⟨.unchanged, false, .hostBusy, false⟩,
    some ⟨.unchanged, false, .hostBusy, false⟩]
def quietLoop : List (Option Action) := [some ⟨.unchanged, false, .hostBusy, false⟩]
def quietly : (system small).Behaviour :=
  lasso _ quietStem quietLoop (by decide +kernel) (by decide +kernel) (by decide +kernel)

theorem assumptions_met : PollsSucceed quietly ∧ RunsPause quietly ∧ 1 ≤ (quietly.state 1).counted := by
  refine ⟨fun n _ => ?_, fun _ n => ?_, by decide +kernel⟩
  all_goals
    obtain ⟨i, hi, h⟩ := lasso_often (M := system small) quietStem quietLoop (by decide +kernel) (by decide +kernel)
      (P := fun l s => l = some ⟨.unchanged, false, .hostBusy, false⟩ ∧ s.rebaseline = false) 0 (by decide +kernel) n
  · exact ⟨i, hi, _, h.1, by simp [GoodTick]⟩
  · exact ⟨i, hi, _, h.1, by simp, rfl, h.2⟩

/-- An error is counted just as an idle run starts, and then all polls fail. -/
def failingStem : List (Option Action) :=
  [some ⟨.unchanged, false, .hostBusy, false⟩, some ⟨.counted, false, .hostIdle, true⟩,
    some ⟨.ends, false, .fails, false⟩] ++ List.replicate 5 (some ⟨.unchanged, false, .fails, false⟩)
def failingLoop : List (Option Action) := [some ⟨.unchanged, false, .fails, false⟩]

def failing : (system small).Behaviour :=
  lasso _ failingStem failingLoop (by decide +kernel) (by decide +kernel) (by decide +kernel)
def failingEndlessHold : (system endlessHold).Behaviour :=
  lasso _ failingStem failingLoop (by decide +kernel) (by decide +kernel) (by decide +kernel)

theorem failing_assumptions_met :
    LoopRuns failing ∧ PollsFailForEver failing ∧ 1 ≤ (failing.state 2).counted := by
  refine ⟨fun n _ => ?_, ⟨8, ?_⟩, by decide +kernel⟩
  · obtain ⟨i, hi, h⟩ := lasso_often (M := system small) failingStem failingLoop (by decide +kernel) (by decide +kernel)
      (P := fun l _ => l = some ⟨.unchanged, false, .fails, false⟩) 0 (by decide +kernel) n
    exact ⟨i, hi, _, h, trivial⟩
  · exact lasso_loop (M := system small) failingStem failingLoop (by decide +kernel) (by decide +kernel)
      (P := fun _ s => s.failed = true) (by decide +kernel)

/-- Without the limit of a held report, an RNIC that left the bus keeps the error unnamed. -/
theorem endlessHold_never_names : ¬ NamedTwiceWhenPollsFail endlessHold := by
  intro h
  obtain ⟨i, _, x⟩ := h failingEndlessHold
    (fun n _ => by
      obtain ⟨i, hi, h⟩ := lasso_often (M := system endlessHold) failingStem failingLoop (by decide +kernel) (by decide +kernel)
        (P := fun l _ => l = some ⟨.unchanged, false, .fails, false⟩) 0 (by decide +kernel) n
      exact ⟨i, hi, _, h, trivial⟩)
    ⟨8, lasso_loop (M := system endlessHold) failingStem failingLoop (by decide +kernel) (by decide +kernel)
      (P := fun _ s => s.failed = true) (by decide +kernel)⟩
    1 (by decide +kernel) 2 (by decide +kernel)
  have := lasso_all (M := system endlessHold) failingStem failingLoop (by decide +kernel) (by decide +kernel)
    (P := fun _ s => s.namedBy 1 < REPORTS) (by decide +kernel) i
  exact absurd x (Nat.not_le_of_lt this)

/-- Every clean poll starts a run. -/
def busyStem : List (Option Action) :=
  [some ⟨.unchanged, false, .hostBusy, false⟩, some ⟨.counted, false, .hostIdle, true⟩,
    some ⟨.ends, false, .hostIdle, false⟩] ++
    (List.replicate 2 [some ⟨.unchanged, false, .hostIdle, true⟩, some ⟨.unchanged, false, .hostIdle, false⟩]).flatten
def busyLoop : List (Option Action) :=
  [some ⟨.unchanged, false, .hostIdle, true⟩, some ⟨.unchanged, false, .hostIdle, false⟩]
def busy : (system small).Behaviour :=
  lasso _ busyStem busyLoop (by decide +kernel) (by decide +kernel) (by decide +kernel)

/-- Runs on every clean poll leave no room for the passive report. -/
theorem needs_pause : ¬ NamedTwiceWithoutPause small := by
  intro h
  obtain ⟨i, _, x⟩ := h busy
    (fun n _ => by
      obtain ⟨i, hi, h⟩ := lasso_often (M := system small) busyStem busyLoop (by decide +kernel) (by decide +kernel)
        (P := fun l _ => l = some ⟨.unchanged, false, .hostIdle, true⟩) 0 (by decide +kernel) n
      exact ⟨i, hi, _, h, by simp [GoodTick]⟩)
    1 (by decide +kernel) 2 (by decide +kernel)
  have := lasso_all (M := system small) busyStem busyLoop (by decide +kernel) (by decide +kernel)
    (P := fun _ s => s.namedBy 1 < REPORTS) (by decide +kernel) i
  exact absurd x (Nat.not_le_of_lt this)

end Hostping.PassiveEvents.Witnesses
