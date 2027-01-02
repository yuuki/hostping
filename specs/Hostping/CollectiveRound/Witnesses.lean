import Hostping.CollectiveRound.Liveness
import Hostping.CollectiveRound.Instances

/-!
# The theorems are not empty

Concrete executions, checked by the kernel: a round can be valid and can have too little
overlap, the assumptions can be met, and without any one of them or of the mechanisms a
property fails.
-/

namespace Hostping.CollectiveRound.Witnesses

open Lts

/-- Both threads start. Then, for each pair, a stream takes that many steps. -/
def both (steps : List (Nat × Nat)) : List Action :=
  [.spawn true, .spawn true] ++ steps.flatMap fun (id, n) => List.replicate n (.stream id true)

/-- Both are warm and have written once. -/
def primed : List (Nat × Nat) := [(0, 1), (1, 1), (0, 2), (1, 2)]

theorem contract_holds : contract.Contract ∧ threeStreams.Contract := by decide

/-! ## The contract reaches what the properties speak of -/

def validRound : List Action :=
  both (primed ++ [(0, 8), (1, 5), (0, 6), (1, 5), (0, 4), (1, 8), (0, 1), (1, 1)])

theorem valid_round : ∃ s, (system contract).Reachable s ∧ valid contract s :=
  exists_of_after validRound (by decide +kernel)

/-- A stream saw another one stand still. -/
theorem too_little_overlap : ∃ s, (system contract).Reachable s ∧
    (joined contract s ∧ s.spawnFailed = false ∧ ∃ w ∈ s.streams, w.covered = false) :=
  exists_of_after (both (primed ++ [(1, 9), (0, 1)])) (by decide +kernel)

/-! ## Without a mechanism a property fails -/

theorem noReadyBarrier_writes_early : ¬ (system noReadyBarrier).Invariant WritesAfterWarmUp :=
  not_invariant_of_after [.spawn true, .stream 0 true, .stream 0 true] (by decide +kernel)

theorem noPrimedBarrier_samples_early : ¬ (system noPrimedBarrier).Invariant SamplesAfterPrimers :=
  not_invariant_of_after (both [(0, 1), (1, 1), (0, 3)]) (by decide +kernel)

theorem noOverlapCheck_stands_still : ¬ (system noOverlapCheck).Invariant (ValidRoundOverlaps noOverlapCheck) :=
  not_invariant_of_after (both (primed ++ [(0, 18), (1, 18), (0, 1), (1, 1)])) (by decide +kernel)

theorem noTailLoad_leaves : ¬ (system noTailLoad).Invariant LoadWhileSampling :=
  not_invariant_of_after (both (primed ++ [(0, 8), (1, 5), (0, 8), (1, 2), (0, 2)])) (by decide +kernel)

/-! ## A known gap: overlap is not load

A stream can be held up between its snapshot and its first write of the block. The write of
the other stream that the overlap check then sees came before that first write. -/

theorem valid_round_without_load : ¬ (system contract).Invariant (ValidRoundIsLoaded contract) :=
  not_invariant_of_after validRound (by decide +kernel)

/-! ## Liveness -/

/-- Neither the caller nor a stream can take a step. -/
def quiet (c : Config) (s : State) : Bool :=
  !(s.spawned < c.streams && !s.spawnFailed) && s.streams.all fun w => !canStep c s w

theorem quiet_disables {c : Config} {s : State} (h : quiet c s = true) (A : State → Action → Prop) :
    ¬ (system c).Enabled A s := by
  rintro ⟨a, _, h'⟩
  simp only [quiet, Bool.and_eq_true, Bool.not_eq_true'] at h
  cases a with
  | spawn ok => simp [next, h.1] at h'
  | stream id ok =>
    simp only [next] at h'
    split at h'
    · rename_i w hw
      have := List.all_eq_true.mp h.2 w (List.mem_of_getElem? hw)
      simp_all
    · simp at h'

theorem halt_closes (M : Lts) (stem : List (Option M.Action)) :
    follow M (lassoLabel stem [none]) (stem.length + [(none : Option M.Action)].length)
      = follow M (lassoLabel stem [none]) stem.length := by
  simp [follow, lassoLabel]

/-- Runs the actions and stays where they end. -/
abbrev halt (c : Config) (as : List Action)
    (ok : lassoEnabled (system c) (as.map some) [none] = true) : (system c).Behaviour :=
  lasso _ (as.map some) [none] Nat.one_pos (halt_closes _ _) ok

/-- The state after `i` of the actions. -/
abbrev upTo (c : Config) (as : List Action) (i : Nat) : State :=
  follow (system c) (lassoLabel (as.map some) [none]) i

theorem halt_state {c : Config} {as : List Action} (ok) (P : State → Prop) (h : P (upTo c as as.length))
    (i : Nat) (hi : as.length ≤ i) : P ((halt c as ok).state i) :=
  lasso_loop (M := system c) (as.map some) [none] Nat.one_pos (halt_closes _ _) (P := fun _ s => P s)
    (by intro k hk
        have : k = 0 := by simpa using hk
        subst this; simpa using h) i (by simpa using hi)

/-- It is fair to stop for ever where the class is not enabled. -/
theorem halt_fair {c : Config} {as : List Action} (ok) {A : State → Action → Prop}
    (h : ¬ (system c).Enabled A (upTo c as as.length)) : (halt c as ok).WeakFair A := by
  intro n en
  exact absurd (en _ (by omega)) (halt_state ok (fun s => ¬ (system c).Enabled A s) h (max n as.length) (by omega))

/-- Where the round stops for ever before it is over. -/
theorem halt_never_ends {c : Config} {as : List Action} (ok)
    (h : ∀ i < as.length, ¬ joined c (upTo c as i)) (h' : ¬ joined c (upTo c as as.length)) :
    ¬ Ends (halt c as ok) := by
  rintro ⟨i, hi⟩
  by_cases lt : i < as.length
  · exact h i lt hi
  · exact halt_state ok (fun s => ¬ joined c s) h' i (by omega) hi

theorem halt_reaches {c : Config} {as : List Action} {P : State → Prop}
    (ok : lassoEnabled (system c) (as.map some) [none] = true)
    (h : P (upTo c as as.length) ∧ quiet c (upTo c as as.length) = true) :
    ∃ b : (system c).Behaviour, Scheduled b ∧ ∃ i, P (b.state i) :=
  have q := quiet_disables h.2
  ⟨halt c as ok, ⟨halt_fair _ (q _), fun _ _ => halt_fair _ (q _)⟩, _, h.1⟩

/-- The assumptions of `roundEnds` can be met, by a round that is valid. -/
theorem assumptions_met : ∃ b : (system contract).Behaviour, Scheduled b ∧ ∃ i, valid contract (b.state i) :=
  halt_reaches (as := validRound) (by decide +kernel) (by decide +kernel)

/-- The second stream fails at its first write, and the first one waits for it. -/
def waiting : List Action := both [(0, 1), (1, 1), (0, 2), (1, 1)] ++ [.stream 1 false, .stream 1 true]

theorem waitsIgnoreFailure_never_ends : ¬ RoundEnds waitsIgnoreFailure := fun h =>
  have q : quiet waitsIgnoreFailure (upTo waitsIgnoreFailure waiting waiting.length) = true := by decide +kernel
  halt_never_ends (as := waiting) (by decide +kernel) (by decide +kernel) (by decide +kernel)
    (h _ ⟨halt_fair _ (quiet_disables q _), fun _ _ => halt_fair _ (quiet_disables q _)⟩)

/-- The first stream is done, the second one fails in its second block. -/
def tailStem : List (Option Action) :=
  (both (primed ++ [(0, 8), (1, 5), (0, 8), (1, 2), (0, 2), (1, 5)])
    ++ [.stream 1 false, .stream 1 true, .stream 0 true, .stream 0 true] : List Action).map some
def tailLoop : List (Option Action) := [some (.stream 0 true), some (.stream 0 true)]
theorem tailLoop_closes : follow (system tailIgnoresFailure) (lassoLabel tailStem tailLoop)
    (tailStem.length + tailLoop.length) = follow (system tailIgnoresFailure) (lassoLabel tailStem tailLoop)
    tailStem.length := by decide +kernel
def tailForEver : (system tailIgnoresFailure).Behaviour :=
  lasso _ tailStem tailLoop Nat.two_pos tailLoop_closes (by decide +kernel)

theorem tailIgnoresFailure_never_ends : ¬ RoundEnds tailIgnoresFailure := by
  intro h
  have often := lasso_often (M := system tailIgnoresFailure) tailStem tailLoop Nat.two_pos tailLoop_closes
    (P := fun l _ => l = some (.stream 0 true)) 0 (by decide +kernel)
  have late := lasso_loop (M := system tailIgnoresFailure) tailStem tailLoop Nat.two_pos tailLoop_closes
    (P := fun _ s => ¬ joined tailIgnoresFailure s ∧ s.streams[1]?.any (·.pc == .exited)) (by decide +kernel)
  have early : ∀ i < tailStem.length, ¬ joined tailIgnoresFailure
      (follow (system tailIgnoresFailure) (lassoLabel tailStem tailLoop) i) := by decide +kernel
  suffices fair : Scheduled tailForEver by
    obtain ⟨i, hi⟩ := h tailForEver fair
    by_cases lt : i < tailStem.length
    · exact early i lt hi
    · exact (late i (by omega)).1 hi
  refine ⟨fun n _ => ?_, fun id lt n en => ?_⟩
  · obtain ⟨i, hi, l⟩ := often n
    exact ⟨i, hi, _, l, trivial⟩
  · have : id = 0 ∨ id = 1 := by have : id < 2 := lt; omega
    rcases this with rfl | rfl
    · obtain ⟨i, hi, l⟩ := often n
      exact ⟨i, hi, _, l, true, rfl⟩
    · -- The second stream has left.
      obtain ⟨_, ⟨ok, rfl⟩, e⟩ := en (max n tailStem.length) (by omega)
      have := (late (max n tailStem.length) (by omega)).2
      simp only [Option.any_eq_true, beq_iff_eq] at this
      obtain ⟨w, hw, x⟩ := this
      have hw : (tailForEver.state (max n tailStem.length)).streams[1]? = some w := hw
      simp [next, hw, canStep, x] at e

/-- The first write of the first stream never ends, and holds up the other one. -/
def hung : List Action := both [(0, 1), (1, 1), (0, 1), (1, 2)]

/-- `roundEnds` needs writes that end. The time limit of each write is what sees to that. -/
theorem needs_writes_to_end : ¬ RoundEndsWithoutWrites contract := by
  intro h
  refine halt_never_ends (as := hung) (by decide +kernel) (by decide +kernel) (by decide +kernel)
    (h _ ⟨halt_fair _ ?_, fun id lt => halt_fair _ ?_⟩)
  · rintro ⟨_, ⟨ok, rfl⟩, e⟩
    revert e; cases ok <;> decide +kernel
  · have : id = 0 ∨ id = 1 := by have : id < 2 := lt; omega
    rintro ⟨_, ⟨⟨ok, rfl⟩, nw⟩, e⟩
    rcases this with rfl | rfl
    · exact nw (by unfold writes; decide +kernel)
    · revert e; cases ok <;> decide +kernel

end Hostping.CollectiveRound.Witnesses
