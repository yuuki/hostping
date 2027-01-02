import Hostping.Collective.Schedules
import Hostping.Collective.Liveness

/-!
What is proved of a round of the collective stress, for any number of streams, blocks and writes per
block, and for every order in which the threads run.

These are theorems about the model. `lean/README.md` says what links it to the code. Each theorem
has a witness: an execution that is not a trivial case of it.
-/

namespace Hostping.Collective

open TransitionSystem

variable {c : Config} {s : State c}

/-- The first write of any stream comes after the warm-up of all. -/
theorem writes_after_warm_up (hc : c.Contract) (h : (system c).Reachable s) : WritesAfterWarmUp s :=
  (inv_reachable hc h).allWarm

/-- No stream samples before every stream has written. -/
theorem samples_after_primers (hc : c.Contract) (h : (system c).Reachable s) : SamplesAfterPrimers s :=
  fun i hi => (inv_reachable hc h).allPrimed i (.inl hi)

/-- While a stream samples, no other one has left, unless the round has failed. -/
theorem load_while_sampling (hc : c.Contract) (h : (system c).Reachable s) : LoadWhileSampling s :=
  (inv_reachable hc h).loadWhileSampling

/-- In a valid round every stream took all samples, each block of them under the writes of all
others. -/
theorem valid_round_overlaps (hc : c.Contract) (h : (system c).Reachable s) : ValidRoundOverlaps s :=
  (inv_reachable hc h).validRoundOverlaps

/-- If no thread is stopped for ever and every write ends, the round ends, also when threads cannot be
started and writes fail. -/
theorem round_always_ends (hc : c.Contract) (h : 0 < c.blocks) (x : (system c).Execution) (hf : Scheduled x) : Ends x :=
  round_ends hc h x hf

/-! ## The blocks of a round -/

/-- `Config.ofIters` cuts a round into at least one block. -/
theorem blocks_positive (streams iters : Nat) : 0 < (Config.ofIters streams iters).blocks := by
  simp only [Config.ofIters]; omega

/-- The blocks hold every sample. -/
theorem blocks_cover (streams iters : Nat) :
    ((List.range (Config.ofIters streams iters).blocks).map (Config.ofIters streams iters).writes).sum = iters := by
  have h0 := blocks_positive streams iters
  have key : ∀ n, ((List.range n).map (Config.ofIters streams iters).writes).sum =
      n * iters / (Config.ofIters streams iters).blocks := by
    intro n
    induction n with
    | zero => simp
    | succ n ih =>
      have : n * iters / (Config.ofIters streams iters).blocks ≤ (n + 1) * iters / (Config.ofIters streams iters).blocks :=
        Nat.div_le_div_right (Nat.mul_le_mul_right _ (Nat.le_succ n))
      rw [List.range_succ, List.map_append, List.sum_append, ih]
      simp only [Config.ofIters, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil] at this ⊢
      omega
  rw [key, Nat.mul_div_cancel_left _ h0]

/-- And none of them is empty, so the model's one write at least per block is the code's. -/
theorem blocks_not_empty (streams iters b : Nat) (h : 0 < iters) : 0 < (Config.ofIters streams iters).writes b := by
  have h0 := blocks_positive streams iters
  have h1 : (Config.ofIters streams iters).blocks ≤ iters := by simp only [Config.ofIters]; omega
  have h2 : b * iters / (Config.ofIters streams iters).blocks + 1 ≤ (b + 1) * iters / (Config.ofIters streams iters).blocks := by
    rw [← Nat.add_div_right _ h0, Nat.add_mul, Nat.one_mul]
    exact Nat.div_le_div_right (Nat.add_le_add_left h1 _)
  simp only [Config.ofIters] at h2 ⊢
  omega

/-! ## Witnesses -/

/-- A stream samples while the other one has done its first write and waits. -/
theorem writes_after_warm_up_witness : (system contract).CanReach fun s => ∃ i, (s.stream i).primed = true :=
  canReach_of_run (begun contract) (by decide +kernel)

/-- A stream samples. -/
theorem samples_after_primers_witness : (system contract).CanReach fun s => ∃ i, Samples (s.stream i) :=
  canReach_of_run (begun contract ++ steps _ 0 1) (by decide +kernel)

/-- A stream samples while another one is done and keeps writing for it. -/
theorem load_while_sampling_witness : (system contract).CanReach fun s =>
    (∃ i, Samples (s.stream i)) ∧ (∃ j, (s.stream j).pc = .tailWriting) ∧ s.failed = false :=
  canReach_of_run (begun contract ++ steps _ 0 5 ++ steps _ 1 3 ++ steps _ 0 5 ++ steps _ 1 4 ++ steps _ 0 3) (by decide +kernel)

/-- There is a valid round. -/
theorem valid_round_overlaps_witness : (system contract).CanReach Valid :=
  canReach_of_run (validRound contract) (by decide +kernel)

/-- The valid round is an execution that the assumption of `round_always_ends` allows. -/
theorem round_always_ends_witness : ∃ x : (system contract).Execution, Scheduled x ∧ ∃ n, Valid (x.state n) := by
  have hc : Closes (sys := system contract) (validRound contract) [.spawn true] := by decide +kernel
  have hs : ∀ m, (validRound contract).length ≤ m → Stuck ((lasso (sys := system contract) (validRound contract) [.spawn true]).state m) :=
    fun m hm => lasso_always hc (by decide) (P := Stuck) (by decide +kernel) hm
  exact ⟨lasso (sys := system contract) (validRound contract) [.spawn true], scheduled_of_stuck hs, (validRound contract).length, by decide +kernel⟩

end Hostping.Collective
