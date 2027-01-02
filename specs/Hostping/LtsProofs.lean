import Hostping.Lts

/-! # Rules of proof for invariants, liveness and counterexamples -/

namespace Hostping.Lts

variable {M : Lts}

theorem invariant_of_inductive (I : M.State → Prop) (h0 : I M.init)
    (hs : ∀ s a t, I s → M.next s a = some t → I t) : M.Invariant I := by
  intro s h
  induction h with
  | init => exact h0
  | step _ e ih => exact hs _ _ _ ih e

theorem Invariant.mono {P Q : M.State → Prop} (h : M.Invariant P) (pq : ∀ s, P s → Q s) :
    M.Invariant Q := fun s r => pq s (h s r)

theorem reachable_run {s t : M.State} (as : List M.Action) (hs : M.Reachable s)
    (h : M.run s as = some t) : M.Reachable t := by
  induction as generalizing s with
  | nil => simp [run] at h; exact h ▸ hs
  | cons a as ih =>
    simp only [run, Option.bind_eq_some_iff] at h
    obtain ⟨u, hu, h⟩ := h
    exact ih (.step hs hu) h

/-- The state after `as`, if every action was enabled, satisfies `p`. -/
def after (M : Lts) (as : List M.Action) (p : M.State → Bool) : Bool := (M.run M.init as).any p

/-- A concrete execution that ends in a state with `P`. -/
theorem exists_of_after {P : M.State → Prop} [DecidablePred P] (as : List M.Action)
    (h : M.after as (fun s => decide (P s)) = true) : ∃ s, M.Reachable s ∧ P s := by
  simp only [after, Option.any_eq_true] at h
  obtain ⟨s, hs, hp⟩ := h
  exact ⟨s, reachable_run as .init hs, of_decide_eq_true hp⟩

/-- A concrete execution that violates an invariant. -/
theorem not_invariant_of_after {P : M.State → Prop} [DecidablePred P] (as : List M.Action)
    (h : M.after as (fun s => decide (¬ P s)) = true) : ¬ M.Invariant P := by
  obtain ⟨s, hs, hp⟩ := exists_of_after (P := fun s => ¬ P s) as h
  exact fun inv => hp (inv s hs)

namespace Behaviour

theorem reachable (b : M.Behaviour) (i : Nat) : M.Reachable (b.state i) := by
  induction i with
  | zero => exact b.starts ▸ .init
  | succ i ih =>
    have := b.steps i
    split at this
    · exact this ▸ ih
    · exact .step ih this

/-- A step is no step at all or an enabled action. -/
theorem step_cases (b : M.Behaviour) (i : Nat) :
    (b.label i = none ∧ b.state (i + 1) = b.state i) ∨
    ∃ a, b.label i = some a ∧ M.next (b.state i) a = some (b.state (i + 1)) := by
  have := b.steps i
  split at this
  · exact .inl ⟨‹_›, this⟩
  · exact .inr ⟨_, ‹_›, this⟩

/-- While a goal is not reached, no step raises a rank and the helpful steps, which
come again and again, lower it: so the goal is reached. -/
theorem eventually_of_rank (b : M.Behaviour) (n : Nat) (Goal Inv : M.State → Prop)
    (rank : M.State → Nat) (Helpful : Nat → Prop)
    (often : ∀ n, ∃ i, n ≤ i ∧ Helpful i)
    (start : Inv (b.state n))
    (any : ∀ i, n ≤ i → Inv (b.state i) →
      Goal (b.state (i + 1)) ∨ (Inv (b.state (i + 1)) ∧ rank (b.state (i + 1)) ≤ rank (b.state i)))
    (helpful : ∀ i, n ≤ i → Inv (b.state i) → Helpful i →
      Goal (b.state (i + 1)) ∨ rank (b.state (i + 1)) < rank (b.state i)) :
    ∃ i, n ≤ i ∧ Goal (b.state i) := by
  generalize hr : rank (b.state n) = r
  induction r using Nat.strongRecOn generalizing n with
  | ind r ih =>
    obtain ⟨m, hm, hh⟩ := often n
    -- Up to the helpful step the rank does not grow.
    have upto : ∀ k, (∃ i, n ≤ i ∧ Goal (b.state i)) ∨
        (Inv (b.state (n + k)) ∧ rank (b.state (n + k)) ≤ r) := by
      intro k
      induction k with
      | zero => exact .inr ⟨start, by simp [hr]⟩
      | succ k ihk =>
        rcases ihk with h | ⟨h, le⟩
        · exact .inl h
        · rcases any (n + k) (by omega) h with g | ⟨h', le'⟩
          · exact .inl ⟨n + k + 1, by omega, g⟩
          · exact .inr ⟨h', Nat.le_trans le' le⟩
    rcases upto (m - n) with h | ⟨h, le⟩
    · exact h
    · have e : n + (m - n) = m := by omega
      rw [e] at h le
      rcases helpful m hm h hh with g | lt
      · exact ⟨m + 1, by omega, g⟩
      · rcases any m hm h with g | ⟨h', _⟩
        · exact ⟨m + 1, by omega, g⟩
        · obtain ⟨i, hi, g⟩ := ih (rank (b.state (m + 1))) (by omega) (m + 1) h'
            (fun i hi => any i (by omega)) (fun i hi => helpful i (by omega)) rfl
          exact ⟨i, by omega, g⟩

end Behaviour

/-! ## Infinite behaviours from a stem and a loop -/

/-- The labels of a stem that is followed by a loop for ever. -/
def lassoLabel {A : Type} (stem loop : List (Option A)) (i : Nat) : Option A :=
  if i < stem.length then stem.getD i none
  else loop.getD ((i - stem.length) % loop.length) none

def follow (M : Lts) (label : Nat → Option M.Action) : Nat → M.State
  | 0 => M.init
  | i + 1 =>
    let s := follow M label i
    match label i with
    | none => s
    | some a => (M.next s a).getD s

/-- The finite check behind a lasso: every action up to the end of the loop is enabled. -/
def lassoEnabled (M : Lts) (stem loop : List (Option M.Action)) : Bool :=
  (List.range (stem.length + loop.length)).all fun i =>
    match lassoLabel stem loop i with
    | none => true
    | some a => (M.next (follow M (lassoLabel stem loop) i) a).isSome

section
variable (stem loop : List (Option M.Action)) (pos : 0 < loop.length)
  (closes : follow M (lassoLabel stem loop) (stem.length + loop.length)
    = follow M (lassoLabel stem loop) stem.length)
include pos

theorem lassoLabel_period (i : Nat) (h : stem.length ≤ i) :
    lassoLabel stem loop (i + loop.length) = lassoLabel stem loop i := by
  unfold lassoLabel
  rw [ite_eq_right (by omega), ite_eq_right (by omega), show i + loop.length - stem.length = i - stem.length + loop.length by omega,
    Nat.add_mod_right]

include closes

theorem follow_period (i : Nat) (h : stem.length ≤ i) :
    follow M (lassoLabel stem loop) (i + loop.length) = follow M (lassoLabel stem loop) i := by
  induction i with
  | zero =>
    have e : stem.length = 0 := by omega
    rw [e] at closes; exact closes
  | succ i ih =>
    by_cases e : stem.length = i + 1
    · rw [e] at closes; exact closes
    · have ih := ih (by omega)
      rw [show i + 1 + loop.length = i + loop.length + 1 by omega]
      simp only [follow, ih, lassoLabel_period stem loop pos i (by omega)]

/-- What holds for the stem and one round of the loop holds for ever. -/
theorem lasso_all {P : Option M.Action → M.State → Prop}
    (h : ∀ i < stem.length + loop.length, P (lassoLabel stem loop i) (follow M (lassoLabel stem loop) i))
    (i : Nat) : P (lassoLabel stem loop i) (follow M (lassoLabel stem loop) i) := by
  induction i using Nat.strongRecOn with
  | ind i ih =>
    by_cases lt : i < stem.length + loop.length
    · exact h i lt
    · have := ih (i - loop.length) (by omega)
      rwa [← lassoLabel_period stem loop pos _ (by omega), ← follow_period stem loop pos closes _ (by omega),
        show i - loop.length + loop.length = i by omega] at this

/-- What holds in one round of the loop holds from the stem on. -/
theorem lasso_loop {P : Option M.Action → M.State → Prop}
    (h : ∀ k < loop.length, P (lassoLabel stem loop (stem.length + k))
      (follow M (lassoLabel stem loop) (stem.length + k)))
    (i : Nat) (hi : stem.length ≤ i) :
    P (lassoLabel stem loop i) (follow M (lassoLabel stem loop) i) := by
  induction i using Nat.strongRecOn with
  | ind i ih =>
    by_cases lt : i < stem.length + loop.length
    · have := h (i - stem.length) (by omega)
      rwa [show stem.length + (i - stem.length) = i by omega] at this
    · have := ih (i - loop.length) (by omega) (by omega)
      rwa [← lassoLabel_period stem loop pos _ (by omega), ← follow_period stem loop pos closes _ (by omega),
        show i - loop.length + loop.length = i by omega] at this

/-- What happens at step `k` of the loop happens again and again. -/
theorem lasso_often {P : Option M.Action → M.State → Prop} (k : Nat) 
    (h : P (lassoLabel stem loop (stem.length + k)) (follow M (lassoLabel stem loop) (stem.length + k)))
    (n : Nat) : ∃ i, n ≤ i ∧ P (lassoLabel stem loop i) (follow M (lassoLabel stem loop) i) := by
  refine ⟨stem.length + k + n * loop.length, ?_, ?_⟩
  · have := Nat.le_mul_of_pos_right n pos; omega
  · induction n with
    | zero => simpa using h
    | succ n ih =>
      rw [show stem.length + k + (n + 1) * loop.length = stem.length + k + n * loop.length + loop.length by
        rw [Nat.succ_mul]; omega,
        lassoLabel_period stem loop pos _ (by omega), follow_period stem loop pos closes _ (by omega)]
      exact ih

end

/-- The stem and then the loop for ever, as a behaviour. -/
def lasso (M : Lts) (stem loop : List (Option M.Action)) (pos : 0 < loop.length)
    (closes : follow M (lassoLabel stem loop) (stem.length + loop.length)
      = follow M (lassoLabel stem loop) stem.length)
    (ok : lassoEnabled M stem loop = true) : M.Behaviour where
  state := follow M (lassoLabel stem loop)
  label := lassoLabel stem loop
  starts := rfl
  steps i := by
    have := lasso_all stem loop pos closes
      (P := fun l s => match l with | none => True | some a => (M.next s a).isSome) (by
        intro i hi
        have := (List.all_eq_true.mp ok) i (List.mem_range.mpr hi)
        revert this; split <;> simp_all) i
    revert this
    split
    · intro _; simp [follow, *]
    · intro h; simp only [follow, *]
      obtain ⟨t, ht⟩ := Option.isSome_iff_exists.mp h
      simp [ht]

end Hostping.Lts
