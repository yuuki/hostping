import Hostping.Collective.Instances

/-! Schedules of two streams, for the witnesses and the counterexamples. -/

namespace Hostping.Collective

open TransitionSystem

variable (c : Config)

/-- `n` steps of a stream whose writes succeed. -/
def steps (id n : Nat) : List (Action c) :=
  if h : id < c.streams then List.replicate n (.stream ⟨id, h⟩ true) else []

/-- Both streams do their first write and pass the second barrier. -/
def begun : List (Action c) :=
  [.spawn true, .spawn true] ++ steps c 0 1 ++ steps c 1 1 ++ steps c 0 2 ++ steps c 1 2 ++ steps c 0 1 ++ steps c 1 1

/-- And then a round in which every block of both streams has a write of the other one. Stream 0 is held
up between its last snapshot and the first write of that block. -/
def validRound : List (Action c) :=
  begun c ++ steps c 0 5 ++ steps c 1 3 ++ steps c 0 5 ++ steps c 1 4 ++ steps c 0 2 ++ steps c 1 5 ++ steps c 0 1 ++
    steps c 1 1

variable {c}

/-- No thread can take a step. -/
def Stuck (s : State c) : Prop := (s.spawned = c.streams ∨ s.spawnFailed = true) ∧ ∀ i, ¬ CanStep s i

instance (s : State c) : Decidable (Stuck s) := by unfold Stuck; infer_instance

theorem stuck_step {s : State c} (h : Stuck s) (a : Action c) : step c s a = none := by
  cases a with
  | spawn ok =>
    simp only [step]
    rcases h.1 with h1 | h1
    · simp [h1]
    · simp [h1]
  | stream id ok => simp [step, h.2 id]

/-- When no step is possible, every step that stays possible is taken. -/
theorem fair_of_never {x : (system c).Execution} {A : (system c).Kind} {n : Nat}
    (h : ∀ m, n ≤ m → ∀ t, ¬ A (x.state m) t) : x.WeakFair A := fun k hk => by
  obtain ⟨t, ht, -⟩ := hk (max k n) (by omega)
  exact absurd ht (h _ (by omega) t)

theorem scheduled_of_stuck {x : (system c).Execution} {n : Nat} (h : ∀ m, n ≤ m → Stuck (x.state m)) : Scheduled x :=
  ⟨fair_of_never (n := n) fun m hm t ⟨a, ha⟩ => by simp [stuck_step (h m hm) a] at ha,
   fun _ => fair_of_never (n := n) fun m hm t ⟨ok, ha⟩ => by simp [stuck_step (h m hm)] at ha⟩

theorem not_ends {path cycle : List (Action c)} (hc : Closes (sys := system c) path cycle) (hne : 0 < cycle.length)
    (h1 : ∀ i < path.length, ¬ Joined (lassoState (sys := system c) path cycle i))
    (h2 : ∀ i < cycle.length, ¬ Joined (lassoState (sys := system c) path cycle (path.length + i))) :
    ¬ Ends (lasso (sys := system c) path cycle) := fun ⟨n, hn⟩ =>
  if h : n < path.length then h1 n h hn
  else lasso_always hc hne (P := fun s => ¬ Joined s) h2 (by omega) hn

/-- Functions of a stream number can be compared. -/
instance {n : Nat} {α : Type} [DecidableEq α] : DecidableEq (Fin n → α) := fun _ _ => decidable_of_iff _ funext_iff.symm

-- Not derived: the derived instances rewrite with `funext`, which the kernel cannot evaluate.
instance : DecidableEq (Stream c) := fun v w => decidable_of_iff
  (v.pc = w.pc ∧ v.block = w.block ∧ v.writes = w.writes ∧ v.moved = w.moved ∧ v.fresh = w.fresh ∧ v.warm = w.warm ∧
    v.primed = w.primed ∧ v.sampled = w.sampled ∧ v.covered = w.covered ∧ v.loaded = w.loaded)
  (by cases v; cases w; simp)

instance : DecidableEq (State c) := fun s t => decidable_of_iff
  (s.stream = t.stream ∧ s.spawned = t.spawned ∧ s.spawnFailed = t.spawnFailed ∧ s.ready = t.ready ∧
    s.primed = t.primed ∧ s.done = t.done ∧ s.failed = t.failed)
  (by cases s; cases t; simp)

end Hostping.Collective
