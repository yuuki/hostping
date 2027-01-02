import Lean.Data.Json
import Hostping.LtsProofs

/-!
# Replay of recorded executions

A test of the implementation writes down what it did and what it saw. The replay takes each
line as a step of the model, with the transition function of the proofs. It fails at the
first line whose action is not enabled, or after which the model does not show what the
implementation showed.

An execution that is accepted is evidence that the implementation follows the model. It is
no proof of that: other executions can differ.
-/

namespace Hostping

open Lean

/-- How the lines of a recorded execution relate to the model. -/
structure Recording (M : Lts) where
  Line : Type
  /-- The step that a line tells of; `none` if it only tells what was seen. -/
  action : Line → Option M.Action
  /-- Compares the line with the model, before and after the step. -/
  agrees : M.State → Line → M.State → Except String Unit

namespace Recording

variable {M : Lts} (R : Recording M)

/-- The model explains the lines: it goes from `s` to `t` with an enabled step for each, and
agrees with each. -/
inductive Explains : M.State → List R.Line → M.State → Prop where
  | nil (s) : Explains s [] s
  | step {s t u l ls a} : R.action l = some a → M.next s a = some t → R.agrees s l t = .ok () →
      Explains t ls u → Explains s (l :: ls) u
  | look {s u l ls} : R.action l = none → R.agrees s l s = .ok () → Explains s ls u → Explains s (l :: ls) u

/-- Replays the lines. An error has the number of its line, where the first has the number `n`. -/
def replay (n : Nat) (s : M.State) : List R.Line → Except (Nat × String) M.State
  | [] => .ok s
  | l :: ls =>
    match R.action l with
    | none => match R.agrees s l s with
      | .ok () => replay (n + 1) s ls
      | .error e => .error (n, e)
    | some a => match M.next s a with
      | none => .error (n, "this step is not enabled in the model")
      | some t => match R.agrees s l t with
        | .ok () => replay (n + 1) t ls
        | .error e => .error (n, e)

/-- What the replay accepts, the model explains. -/
theorem replay_explains {n : Nat} {s t : M.State} {ls : List R.Line} (h : R.replay n s ls = .ok t) :
    R.Explains s ls t := by
  induction ls generalizing n s with
  | nil => simp only [replay, Except.ok.injEq] at h; exact h ▸ .nil s
  | cons l ls ih =>
    unfold replay at h
    split at h
    · rename_i a
      split at h
      · rename_i g; exact .look a g (ih h)
      · cases h
    · rename_i a
      split at h
      · cases h
      · rename_i e
        split at h
        · rename_i g; exact .step a e g (ih h)
        · cases h

/-- So its states are states of the model, for which the theorems hold. -/
theorem Explains.reachable {R : Recording M} {s t : M.State} {ls : List R.Line} (h : R.Explains s ls t)
    (r : M.Reachable s) : M.Reachable t := by
  induction h with
  | nil => exact r
  | step _ e _ _ ih => exact ih (.step r e)
  | look _ _ _ ih => exact ih r

end Recording

/-- Compares what the model shows with what was seen. -/
def same {α : Type} [BEq α] [ToJson α] (what : String) (model seen : α) : Except String Unit :=
  if model == seen then .ok () else .error s!"{what}: {(toJson seen).compress}, in the model {(toJson model).compress}"

def require (ok : Bool) (what : String) : Except String Unit := if ok then .ok () else .error what

end Hostping
