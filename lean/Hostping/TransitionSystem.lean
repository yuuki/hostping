/-!
Executable transition systems, and what it means for a state to be reachable and for an
execution to be fair. All models and theorems of this package are built on these definitions.
-/

namespace Hostping

/-- `step` is `none` when the action is not allowed in the state. -/
structure TransitionSystem where
  /-- The states. -/
  State : Type
  /-- What the environment or the scheduler chooses in one step. -/
  Action : Type
  /-- The initial state. -/
  init : State
  /-- The transition function. The replay of the traces runs the same one. -/
  step : State → Action → Option State

namespace TransitionSystem

variable (sys : TransitionSystem)

/-- One step with some action. -/
def Next (s t : sys.State) : Prop := ∃ a, sys.step s a = some t

/-- The states that finitely many steps reach from the initial one. -/
inductive Reachable : sys.State → Prop where
  /-- The initial state. -/
  | init : Reachable sys.init
  /-- The state after one more step. -/
  | step {s t : sys.State} (a : sys.Action) (reached : Reachable s) (h : sys.step s a = some t) : Reachable t

/-- The state after a list of actions, or `none` if one of them is not allowed. -/
def run (s : sys.State) : List sys.Action → Option sys.State
  | [] => some s
  | a :: as => (sys.step s a).bind fun t => run t as

/-- Every state along an accepted list of actions is reachable, so every safety theorem holds
of it. This is what links the replay of a trace to the theorems. -/
theorem reachable_run {s t : sys.State} {as : List sys.Action} (hs : sys.Reachable s)
    (h : sys.run s as = some t) : sys.Reachable t := by
  induction as generalizing s with
  | nil => simp [run] at h; exact h ▸ hs
  | cons a as ih =>
    simp only [run, Option.bind_eq_some_iff] at h
    obtain ⟨u, hu, h⟩ := h
    exact ih (.step a hs hu) h

/-- The rule of induction over the steps. -/
theorem invariant {I : sys.State → Prop} (init : I sys.init)
    (step : ∀ s a t, I s → sys.step s a = some t → I t) {s : sys.State} (h : sys.Reachable s) : I s := by
  induction h with
  | init => exact init
  | step a _ h ih => exact step _ a _ ih h

/-- A property that every single step establishes. -/
theorem after_any_step {P : sys.State → Prop} (init : P sys.init)
    (step : ∀ s a t, sys.step s a = some t → P t) {s : sys.State} (h : sys.Reachable s) : P s :=
  sys.invariant init (fun s a t _ hs => step s a t hs) h

/-- An infinite execution. It may stutter, as in TLA: an execution that stops is one that
stutters for ever. -/
structure Execution where
  /-- The state at each moment. -/
  state : Nat → sys.State
  /-- It starts in the initial state. -/
  starts : state 0 = sys.init
  /-- It goes on by steps of the system, or stutters. -/
  steps : ∀ n, state (n + 1) = state n ∨ sys.Next (state n) (state (n + 1))

theorem Execution.reachable {sys : TransitionSystem} (e : sys.Execution) (n : Nat) : sys.Reachable (e.state n) := by
  induction n with
  | zero => exact e.starts ▸ .init
  | succ n ih =>
    rcases e.steps n with h | ⟨a, h⟩
    · exact h ▸ ih
    · exact .step a ih h

/-- A kind of step, for the fairness assumptions. -/
abbrev Kind := sys.State → sys.State → Prop

/-- Such a step that changes the state can be taken (TLA: `ENABLED ⟨A⟩_s`). -/
def Enabled {sys : TransitionSystem} (A : sys.Kind) (s : sys.State) : Prop := ∃ t, A s t ∧ t ≠ s

namespace Execution
variable {sys : TransitionSystem} (e : sys.Execution)

/-- The step at `n` is of kind `A` and changes the state (TLA: `⟨A⟩_s`). -/
def Takes (A : sys.Kind) (n : Nat) : Prop := A (e.state n) (e.state (n + 1)) ∧ e.state (n + 1) ≠ e.state n

/-- TLA's `WF_s(A)`: a step that stays possible from some moment on is taken. -/
def WeakFair (A : sys.Kind) : Prop :=
  ∀ n, (∀ m, n ≤ m → Enabled A (e.state m)) → ∃ m, n ≤ m ∧ e.Takes A m

/-- TLA's `SF_s(A)`: a step that is possible again and again is taken again and again. -/
def StrongFair (A : sys.Kind) : Prop :=
  (∀ n, ∃ m, n ≤ m ∧ Enabled A (e.state m)) → ∀ n, ∃ m, n ≤ m ∧ e.Takes A m

/-- TLA's `◇□P`: from some moment on, `P` holds for ever. -/
def EventuallyAlways (P : sys.State → Prop) : Prop := ∃ n, ∀ m, n ≤ m → P (e.state m)

/-- TLA's `□(P ⇒ ◇Q)`. -/
def LeadsTo (P Q : sys.State → Prop) : Prop := ∀ n, P (e.state n) → ∃ m, n ≤ m ∧ Q (e.state m)

end Execution

/-! ### Counterexamples and witnesses -/

/-- Some reachable state has the property. -/
def CanReach (P : sys.State → Prop) : Prop := ∃ s, sys.Reachable s ∧ P s

/-- A list of actions that leads to such a state proves it. -/
theorem canReach_of_run {sys : TransitionSystem} {P : sys.State → Prop} [DecidablePred P] (as : List sys.Action)
    (h : (sys.run sys.init as).any (fun s => decide (P s)) = true) : sys.CanReach P := by
  cases hr : sys.run sys.init as with
  | none => simp [hr] at h
  | some s => exact ⟨s, sys.reachable_run .init hr, by simpa [hr] using h⟩

/-- The `n`-th action of a schedule that runs through `path` and then repeats `cycle` for ever. -/
def scheduled {sys : TransitionSystem} (path cycle : List sys.Action) (n : Nat) : Option sys.Action :=
  if n < path.length then path[n]? else cycle[(n - path.length) % cycle.length]?

/-- The states of such a schedule. An action that is not allowed stutters. -/
def lassoState {sys : TransitionSystem} (path cycle : List sys.Action) : Nat → sys.State
  | 0 => sys.init
  | n + 1 => (((scheduled path cycle n).bind (sys.step (lassoState path cycle n))).getD (lassoState path cycle n))

/-- The execution of a schedule that repeats itself: the shape of a counterexample to a liveness
property. -/
def lasso {sys : TransitionSystem} (path cycle : List sys.Action) : sys.Execution where
  state := lassoState path cycle
  starts := rfl
  steps n := by
    cases h : (scheduled path cycle n).bind (sys.step (lassoState path cycle n)) with
    | none => left; simp [lassoState, h]
    | some t =>
      right
      obtain ⟨a, -, ha⟩ := Option.bind_eq_some_iff.1 h
      exact ⟨a, by simpa [lassoState, h] using ha⟩

section
variable {sys : TransitionSystem} {path cycle : List sys.Action}

/-- The cycle leads back to where it began. -/
def Closes (path cycle : List sys.Action) : Prop :=
  lassoState path cycle (path.length + cycle.length) = lassoState path cycle path.length

instance [DecidableEq sys.State] : Decidable (Closes path cycle) := by unfold Closes; infer_instance

theorem lasso_periodic (hc : Closes path cycle) (n : Nat) :
    (lasso path cycle).state (path.length + n + cycle.length) = (lasso path cycle).state (path.length + n) := by
  induction n with
  | zero => exact hc
  | succ n ih =>
    have h1 : scheduled path cycle (path.length + n + cycle.length) = scheduled path cycle (path.length + n) := by
      have h2 : path.length + n + cycle.length - path.length = n + cycle.length := by omega
      have h3 : path.length + n - path.length = n := by omega
      simp [scheduled, h2, h3, show ¬ path.length + n + cycle.length < path.length by omega,
        show ¬ path.length + n < path.length by omega]
    have h4 : path.length + (n + 1) + cycle.length = path.length + n + cycle.length + 1 := by omega
    simp only [lasso] at ih ⊢
    rw [h4, ← Nat.add_assoc]
    simp only [lassoState, h1, ih]

theorem lasso_periodic' (hc : Closes path cycle) (n k : Nat) :
    (lasso path cycle).state (path.length + n + cycle.length * k) = (lasso path cycle).state (path.length + n) := by
  induction k with
  | zero => rfl
  | succ k ih =>
    rw [← ih, show path.length + n + cycle.length * (k + 1) = path.length + (n + cycle.length * k) + cycle.length by
      rw [Nat.mul_succ]; omega, lasso_periodic hc, Nat.add_assoc]

/-- What the cycle does once it does again and again. -/
theorem lasso_often (hc : Closes path cycle) (hne : 0 < cycle.length) {P : sys.State → sys.State → Prop} (i : Nat)
    (h : P (lassoState path cycle (path.length + i)) (lassoState path cycle (path.length + i + 1))) (n : Nat) :
    ∃ m, n ≤ m ∧ P ((lasso path cycle).state m) ((lasso path cycle).state (m + 1)) := by
  refine ⟨path.length + i + cycle.length * n, ?_, ?_⟩
  · have := Nat.le_mul_of_pos_left n hne; omega
  · rw [lasso_periodic' hc, show path.length + i + cycle.length * n + 1 = path.length + (i + 1) + cycle.length * n by omega,
      lasso_periodic' hc]
    exact h

/-- What holds all around the cycle holds for ever. -/
theorem lasso_always (hc : Closes path cycle) (hne : 0 < cycle.length) {P : sys.State → Prop}
    (h : ∀ i < cycle.length, P (lassoState path cycle (path.length + i))) {m : Nat} (hm : path.length ≤ m) :
    P ((lasso path cycle).state m) := by
  have h1 : m = path.length + (m - path.length) % cycle.length + cycle.length * ((m - path.length) / cycle.length) := by
    have := Nat.mod_add_div (m - path.length) cycle.length; omega
  rw [h1, lasso_periodic' hc]
  exact h _ (Nat.mod_lt _ hne)

end

end TransitionSystem
end Hostping
