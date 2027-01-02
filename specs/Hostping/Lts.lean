/-!
# Transition systems

What the three models share: a system with a partial transition function,
reachability, and infinite behaviours with their fairness. A model is an
executable function; the proofs, the exploration of small instances and the
replay of recorded traces all use that one function.
-/

namespace Hostping

/-- A labelled transition system. `next s a = none` means that `a` is not enabled. -/
structure Lts where
  State : Type
  Action : Type
  init : State
  next : State → Action → Option State

namespace Lts

variable (M : Lts)

/-- The states that a finite execution reaches. -/
inductive Reachable : M.State → Prop where
  | init : Reachable M.init
  | step {s t : M.State} {a : M.Action} : Reachable s → M.next s a = some t → Reachable t

/-- `P` holds in every state that the system can reach. -/
def Invariant (P : M.State → Prop) : Prop := ∀ s, M.Reachable s → P s

/-- Runs a list of actions; `none` if one of them is not enabled. -/
def run : M.State → List M.Action → Option M.State
  | s, [] => some s
  | s, a :: as => (M.next s a).bind fun t => run t as

/-- Some action of the class `A` is enabled. A class can depend on the state. -/
def Enabled (A : M.State → M.Action → Prop) (s : M.State) : Prop :=
  ∃ a, A s a ∧ (M.next s a).isSome

/-- An infinite behaviour. `label i = none` is a step in which nothing happens, so
a behaviour can also stop: only fairness makes the system go on. -/
structure Behaviour where
  state : Nat → M.State
  label : Nat → Option M.Action
  starts : state 0 = M.init
  steps : ∀ i, match label i with
    | none => state (i + 1) = state i
    | some a => M.next (state i) a = some (state (i + 1))

namespace Behaviour

variable {M} (b : M.Behaviour)

/-- Step `i` is an action of the class `A`. -/
def Takes (A : M.State → M.Action → Prop) (i : Nat) : Prop :=
  ∃ a, b.label i = some a ∧ A (b.state i) a

/-- `P` holds again and again. -/
def InfinitelyOften (P : Nat → Prop) : Prop := ∀ n, ∃ i, n ≤ i ∧ P i

/-- Weak fairness: a class that stays enabled is taken. -/
def WeakFair (A : M.State → M.Action → Prop) : Prop :=
  ∀ n, (∀ i, n ≤ i → M.Enabled A (b.state i)) → ∃ i, n ≤ i ∧ b.Takes A i

/-- Strong fairness: a class that is enabled again and again is taken again and again. -/
def StrongFair (A : M.State → M.Action → Prop) : Prop :=
  InfinitelyOften (fun i => M.Enabled A (b.state i)) → InfinitelyOften (b.Takes A)

end Behaviour
end Lts
end Hostping
