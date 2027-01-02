import Hostping.Collective.Schedules

/-!
No mechanism and no assumption of the contract can be left out: without it, a property fails. The
last theorem of the first part is a gap of the contract itself.
-/

namespace Hostping.Collective

open TransitionSystem

/-- Without the first barrier, a stream writes while another one still warms up. -/
theorem no_ready_barrier : (system noReadyBarrier).CanReach fun s => ¬ WritesAfterWarmUp s :=
  canReach_of_run ([.spawn true] ++ steps _ 0 2) (by decide +kernel)

/-- Without the second one, a stream samples although another one has not written yet. -/
theorem no_primed_barrier : (system noPrimedBarrier).CanReach fun s => ¬ SamplesAfterPrimers s :=
  canReach_of_run ([.spawn true, .spawn true] ++ steps _ 0 1 ++ steps _ 1 1 ++ steps _ 0 3) (by decide +kernel)

/-- Without the check of each block, a round counts although one stream sampled alone. -/
theorem no_overlap_check : (system noOverlapCheck).CanReach fun s => ¬ ValidRoundOverlaps s :=
  canReach_of_run (begun _ ++ steps _ 0 12 ++ steps _ 1 12 ++ steps _ 0 1 ++ steps _ 1 1) (by decide +kernel)

/-- A stream that leaves when it is done takes its load away from the others. -/
theorem no_tail_load : (system noTailLoad).CanReach fun s => ¬ LoadWhileSampling s :=
  canReach_of_run (begun _ ++ steps _ 0 5 ++ steps _ 1 3 ++ steps _ 0 6 ++ steps _ 1 2 ++ steps _ 0 1) (by decide +kernel)

/-- The gap of the contract. A stream notes the progress of the others, is held up, and then samples a
block without any other write: the writes between its note and its first sample hide that. -/
theorem valid_round_is_not_loaded : (system contract).CanReach fun s => ¬ ValidRoundIsLoaded s :=
  canReach_of_run (validRound _) (by decide +kernel)

/-! ## Liveness -/

/-- A stream that waits has to see a failure. Here the second thread cannot be started, and the first
one waits for it for ever. -/
theorem waits_ignore_failure : ∃ x : (system waitsIgnoreFailure).Execution, Scheduled x ∧ ¬ Ends x := by
  let path : List (Action waitsIgnoreFailure) := [.spawn true, .spawn false] ++ steps _ 0 1
  have hc : Closes (sys := system waitsIgnoreFailure) path [.spawn true] := by decide +kernel
  have h : ∀ m, path.length ≤ m → Stuck ((lasso (sys := system waitsIgnoreFailure) path [.spawn true]).state m) :=
    fun m hm => lasso_always hc (by decide) (P := Stuck) (by decide +kernel) hm
  exact ⟨_, scheduled_of_stuck h, not_ends hc (by decide) (by decide +kernel) (by decide +kernel)⟩

/-- So has one that only keeps writing. Here the other stream's write fails, and this one goes on for
ever. -/
theorem tail_ignores_failure : ∃ x : (system tailIgnoresFailure).Execution, Scheduled x ∧ ¬ Ends x := by
  let path : List (Action tailIgnoresFailure) := begun _ ++ steps _ 0 5 ++ steps _ 1 3 ++ steps _ 0 5 ++
    steps _ 1 4 ++ steps _ 0 2 ++ steps _ 1 1 ++ [.stream ⟨1, by decide⟩ false] ++ steps _ 1 1 ++ steps _ 0 2
  let cycle : List (Action tailIgnoresFailure) := steps _ 0 2
  have hc : Closes (sys := system tailIgnoresFailure) path cycle := by decide +kernel
  have h1 : ∀ n, ∃ m, n ≤ m ∧ StreamStep _ ⟨0, by decide⟩ ((lasso (sys := system tailIgnoresFailure) path cycle).state m)
      ((lasso (sys := system tailIgnoresFailure) path cycle).state (m + 1)) ∧
      (lasso (sys := system tailIgnoresFailure) path cycle).state (m + 1) ≠
        (lasso (sys := system tailIgnoresFailure) path cycle).state m :=
    lasso_often hc (by decide) (P := fun s t => StreamStep _ ⟨0, by decide⟩ s t ∧ t ≠ s) 0
      ⟨⟨true, by decide +kernel⟩, by decide +kernel⟩
  have h2 : ∀ m, path.length ≤ m →
      ¬ CanStep ((lasso (sys := system tailIgnoresFailure) path cycle).state m) ⟨1, by decide⟩ :=
    fun m hm => lasso_always hc (by decide) (P := fun s => ¬ CanStep s ⟨1, by decide⟩) (by decide +kernel) hm
  refine ⟨_, ⟨fun n _ => ?_, fun id => ?_⟩, not_ends hc (by decide) (by decide +kernel) (by decide +kernel)⟩
  · obtain ⟨m, hm, ⟨ok, h⟩, hne⟩ := h1 n
    exact ⟨m, hm, ⟨_, h⟩, hne⟩
  · obtain ⟨i, hi⟩ := id
    match i, hi with
    | 0, _ => exact fun n _ => h1 n
    | 1, _ =>
      refine fair_of_never (n := path.length) fun m hm t ⟨ok, h⟩ => ?_
      simp only [step, h2 m hm, ite_false] at h
      cases h
    | i + 2, h => exact absurd h (by simp [tailIgnoresFailure, contract])

/-- Even in the contract, every write has to end: with one that hangs, so does the round. A work
request's timeout gives that in `zig/src/verbs_linux.zig`. -/
theorem hanging_write : ∃ x : (system contract).Execution, WritesCanHang x ∧ ¬ Ends x := by
  let path : List (Action contract) := [.spawn true, .spawn true] ++ steps _ 0 1 ++ steps _ 1 1 ++ steps _ 0 2 ++ steps _ 1 1
  let cycle : List (Action contract) := [.spawn true]
  have hc : Closes (sys := system contract) path cycle := by decide +kernel
  have h : ∀ m, path.length ≤ m → let s := (lasso (sys := system contract) path cycle).state m
      s.spawned = 2 ∧ (s.stream ⟨1, by decide⟩).pc = .priming ∧ ¬ CanStep s ⟨0, by decide⟩ :=
    fun m hm => lasso_always hc (by decide) (P := fun s : State contract => s.spawned = 2 ∧
      (s.stream ⟨1, by decide⟩).pc = .priming ∧ ¬ CanStep s ⟨0, by decide⟩) (by decide +kernel) hm
  refine ⟨_, ⟨?_, fun id => ?_⟩, not_ends hc (by decide) (by decide +kernel) (by decide +kernel)⟩
  · refine fair_of_never (n := path.length) fun m hm t ⟨ok, h1⟩ => ?_
    have h2 : ¬ ((lasso (sys := system contract) path cycle).state m).spawned < contract.streams := by
      rw [(h m hm).1]; decide
    simp only [step, h2] at h1
    cases h1
  · refine fair_of_never (n := path.length) fun m hm t h1 => ?_
    obtain ⟨i, hi⟩ := id
    match i, hi with
    | 0, _ => obtain ⟨-, -, -, ok, h1⟩ := h1; simp only [step, (h m hm).2.2, ite_false] at h1; cases h1
    | 1, _ => exact h1.1 (h m hm).2.1
    | i + 2, h => exact absurd h (by simp [contract])

end Hostping.Collective
