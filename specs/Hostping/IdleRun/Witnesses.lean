import Hostping.IdleRun.Liveness
import Hostping.IdleRun.Instances

/-!
# The theorems are not empty

Concrete executions, checked by the kernel: the situations that the properties speak of
occur, the assumptions can be met, and without any one of them or of the mechanisms a
property fails.
-/

namespace Hostping.IdleRun.Witnesses

open Lts

/-- A tick on an idle host: it confirms, takes a baseline, or runs when that is due. -/
def idle (r : Reading := .gray) : Action := .tick .hostIdle false r true
/-- A tick on a busy host whose alarm starts a run, if no baseline is due. -/
def busyRun (r : Reading := .gray) : Action := .tick .hostBusy true r true
def busy : Action := .tick .hostBusy false .gray true

theorem contract_holds : contract.Contract ∧ withCrashes.Contract ∧ replayed.Contract := by decide

/-! ## The contract reaches what the properties speak of -/

/-- `FlappingIsProven`: an idle-mode report diagnoses flapping, -/
theorem idle_flapping : ∃ s, (system contract).Reachable s ∧ s.written = [⟨true, true⟩] :=
  exists_of_after [idle, busyRun, idle, .tick .hostIdle true .gray true, idle, idle] (by decide +kernel)

/-- and so does a busy-mode one. -/
theorem busy_flapping : ∃ s, (system contract).Reachable s ∧ s.written = [⟨false, true⟩] :=
  exists_of_after [idle, busyRun, idle, busyRun] (by decide +kernel)

/-- `OnlyConfirmedRunsCount`: a gray run is dropped with a streak already there. -/
theorem discarded : ∃ s, (system contract).Reachable s ∧
    (s.streak = 1 ∧ s.evidence = 1 ∧ s.held.held = false ∧ s.heldReading = .gray ∧ s.up = true) :=
  exists_of_after [idle, busyRun, idle, .tick .hostIdle true .gray true, idle, busy] (by decide +kernel)

/-- `FileHoldsConfirmedRuns`, `RestoredIsRecent`: a streak comes back from the file, -/
theorem streak_restored : ∃ s, (system contract).Reachable s ∧ (s.restored = some 0 ∧ s.streak = 1) :=
  exists_of_after [idle, busyRun, .stop true, .start false] (by decide +kernel)

/-- also at the greatest age at which one may, -/
theorem restored_at_limit : ∃ s, (system contract).Reachable s ∧
    (s.restored = some contract.maxAge ∧ s.streak = 1) :=
  exists_of_after ([idle, busyRun, .stop true] ++ List.replicate 6 .stayDown ++ [.start false]) (by decide +kernel)

/-- but not a tick later. -/
theorem not_restored_past_limit : ∃ s, (system contract).Reachable s ∧
    (s.up = true ∧ s.restored = none ∧ s.streak = 0 ∧ s.file.streak = 1) :=
  exists_of_after ([idle, busyRun, .stop true] ++ List.replicate 7 .stayDown ++ [.start false]) (by decide +kernel)

/-- `IdleCadenceKept`: the next idle run comes as soon as its interval is over, across a
restart. -/
theorem next_idle_run : ∃ s, (system contract).Reachable s ∧
    (s.held.held = true ∧ s.held.trigger = .idle ∧ s.held.age = 0 ∧ s.file.lastIdle = contract.interval) :=
  exists_of_after [idle, idle, .stop true, .start false, idle, idle, idle] (by decide +kernel)

/-! ## Without a mechanism or an assumption a property fails -/

/-- A killed daemon forgets the run whose report it held. -/
theorem withCrashes_early : ¬ (system withCrashes).Invariant IdleCadenceKept :=
  not_invariant_of_after [idle, idle, .crash, .start false, idle, idle] (by decide +kernel)

/-- An older file brings back a streak that a clean run has ended. -/
theorem failingSaves_invents : ¬ (system failingSaves).Invariant NoInventedStreak :=
  not_invariant_of_after [idle, busyRun, idle, .tick .hostBusy true .clean false, .stop false, .start false]
    (by decide +kernel)

theorem noHold_unconfirmed : ¬ (system noHold).Invariant IdleReportsAreConfirmed :=
  not_invariant_of_after [idle, idle] (by decide +kernel)

theorem baselinePollDecides_unconfirmed : ¬ (system baselinePollDecides).Invariant IdleReportsAreConfirmed :=
  not_invariant_of_after [idle, idle, idle] (by decide +kernel)

theorem noRollback_invents : ¬ (system noRollback).Invariant NoInventedStreak :=
  not_invariant_of_after [idle, idle, idle, busy] (by decide +kernel)

theorem noRollback_flaps : ¬ (system noRollback).Invariant (FlappingIsProven noRollback) :=
  not_invariant_of_after [idle, idle, idle, busyRun] (by decide +kernel)

theorem stopKeepsHeldStreak_invents : ¬ (system stopKeepsHeldStreak).Invariant NoInventedStreak :=
  not_invariant_of_after [idle, idle, .stop true, .start false] (by decide +kernel)

theorem stopForgetsHeldRun_early : ¬ (system stopForgetsHeldRun).Invariant IdleCadenceKept :=
  not_invariant_of_after [idle, idle, .stop true, .start false, idle, idle] (by decide +kernel)

theorem anyHost_unconfirmed : ¬ (system anyHost).Invariant IdleReportsAreConfirmed :=
  not_invariant_of_after [idle, idle, idle, busy] (by decide +kernel)

theorem anyHost_invents : ¬ (system anyHost).Invariant NoInventedStreak :=
  not_invariant_of_after [idle, idle, idle, busy] (by decide +kernel)

theorem anyBoot_invents : ¬ (system anyBoot).Invariant NoInventedStreak :=
  not_invariant_of_after [idle, busyRun, .stop true, .start true] (by decide +kernel)

theorem anyAge_restores_old : ¬ (system anyAge).Invariant (RestoredIsRecent anyAge) :=
  not_invariant_of_after ([idle, busyRun, .stop true] ++ List.replicate 7 .stayDown ++ [.start false])
    (by decide +kernel)

/-- `idleCadenceKept` asks for a window of at least one run, and needs it: without one a file is
too old at once. -/
theorem no_window_early : ¬ (system { contract with flap := 0, interval := 4 }).Invariant IdleCadenceKept :=
  not_invariant_of_after [idle, idle, .stop true, .stayDown, .start false, idle, idle] (by decide +kernel)

/-! ## Liveness: the assumption can be met, and is needed -/

/-- An idle run is held, and every later poll fails. -/
def failStem : List (Option Action) :=
  [some idle, some idle] ++ List.replicate 7 (some (.tick .pollFails false .gray true))
def failLoop : List (Option Action) := [some (.tick .pollFails false .gray true)]
def failing : (system contract).Behaviour :=
  lasso _ failStem failLoop (by decide) (by decide +kernel) (by decide +kernel)

/-- Nothing is settled without polls that succeed. -/
theorem needs_polls : ¬ AlwaysSettled contract := by
  intro h
  obtain ⟨i, hi, x⟩ := h failing 3 (by decide +kernel)
  have late : (failing.state i).held.held = true ∧ (failing.state i).held.age ≠ 0 := by
    by_cases lt : i < failStem.length
    · have all : ∀ i < failStem.length, 3 ≤ i →
          (failing.state i).held.held = true ∧ (failing.state i).held.age ≠ 0 := by decide +kernel
      exact all i lt hi
    · exact lasso_loop (M := system contract) failStem failLoop (by decide) (by decide +kernel)
        (P := fun _ s => s.held.held = true ∧ s.held.age ≠ 0) (by decide +kernel) i (by omega)
  rcases x with x | x
  · exact x late.1
  · exact late.2 x

/-- A daemon that goes round: an idle run, its baseline and its confirmation. -/
def roundStem : List (Option Action) := List.replicate 13 (some idle)
def roundLoop : List (Option Action) := [some idle, some idle, some idle]
def round : (system contract).Behaviour :=
  lasso _ roundStem roundLoop (by decide) (by decide +kernel) (by decide +kernel)

theorem assumption_met : PollsSucceed round ∧ (round.state 2).held.held = true := by
  refine ⟨fun _ n => ?_, by decide +kernel⟩
  obtain ⟨i, hi, h⟩ := lasso_often (M := system contract) roundStem roundLoop (by decide) (by decide +kernel)
    (P := fun l _ => l = some idle) 0 (by decide +kernel) n
  exact ⟨i, hi, _, h, by simp [idle, CleanTick]⟩

end Hostping.IdleRun.Witnesses
