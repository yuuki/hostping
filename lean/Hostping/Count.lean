/-!
Sums over the streams of a round, for any number of them.
-/

namespace Hostping

/-- The sum of `f` over `Fin n`. -/
def total : (n : Nat) → (Fin n → Nat) → Nat
  | 0, _ => 0
  | n + 1, f => f 0 + total n fun i => f i.succ

/-- How many have `p`. -/
def count {n : Nat} (p : Fin n → Bool) : Nat := total n fun i => (p i).toNat

theorem total_congr {n : Nat} {f g : Fin n → Nat} (h : ∀ i, f i = g i) : total n f = total n g := by
  rw [funext h]

theorem total_le {n : Nat} {f g : Fin n → Nat} (h : ∀ i, f i ≤ g i) : total n f ≤ total n g := by
  induction n with
  | zero => exact Nat.le_refl _
  | succ n ih => exact Nat.add_le_add (h 0) (ih fun i => h i.succ)

theorem total_lt {n : Nat} {f g : Fin n → Nat} (h : ∀ i, f i ≤ g i) (i : Fin n) (hi : f i < g i) :
    total n f < total n g := by
  induction n with
  | zero => exact i.elim0
  | succ n ih =>
    have h1 := h 0
    have h2 := total_le fun i : Fin n => h i.succ
    simp only [total]
    cases i using Fin.cases with
    | zero => omega
    | succ i => have := ih (fun i => h i.succ) i hi; omega

/-- One of them got one more. -/
theorem total_add_one {n : Nat} {f g : Fin n → Nat} (i : Fin n) (h : ∀ j, j ≠ i → g j = f j) (hi : g i = f i + 1) :
    total n g = total n f + 1 := by
  induction n with
  | zero => exact i.elim0
  | succ n ih =>
    simp only [total]
    cases i using Fin.cases with
    | zero => rw [hi, total_congr fun j : Fin n => h j.succ (Fin.succ_ne_zero j)]; omega
    | succ i =>
      rw [h 0 (Fin.succ_ne_zero i).symm, ih (f := fun i => f i.succ) (g := fun i => g i.succ) i
        (fun j hj => h j.succ fun e => hj (Fin.succ_inj.1 e)) hi]
      omega

theorem count_le {n : Nat} (p : Fin n → Bool) : count p ≤ n := by
  unfold count
  induction n with
  | zero => exact Nat.le_refl _
  | succ n ih =>
    have := ih fun i => p i.succ
    have := Bool.toNat_le (p 0)
    simp only [total]; omega

theorem count_eq {n : Nat} {p : Fin n → Bool} : count p = n ↔ ∀ i, p i = true := by
  unfold count
  induction n with
  | zero => exact ⟨fun _ i => i.elim0, fun _ => rfl⟩
  | succ n ih =>
    have h1 := ih (p := fun i => p i.succ)
    have h2 := count_le fun i => p i.succ
    have h3 := Bool.toNat_le (p 0)
    unfold count at h2
    simp only [total]
    dsimp only at h2
    refine ⟨fun h i => ?_, fun h => ?_⟩
    · have h4 : (p 0).toNat = 1 := by omega
      cases i using Fin.cases with
      | zero => simpa using h4
      | succ i => exact h1.1 (by omega) i
    · rw [h1.2 fun i => h i.succ, h 0]; simp [Nat.add_comm]

theorem count_congr {n : Nat} {p q : Fin n → Bool} (h : ∀ i, q i = p i) : count q = count p := by
  rw [funext h]

/-- One more of them has the property. -/
theorem count_add_one {n : Nat} {p q : Fin n → Bool} (i : Fin n) (h : ∀ j, j ≠ i → q j = p j) (h1 : p i = false)
    (h2 : q i = true) : count q = count p + 1 :=
  total_add_one i (fun j hj => by rw [h j hj]) (by simp [h1, h2])

end Hostping
