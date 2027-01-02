import Hostping.TransitionSystem
import Lean.Data.Json

/-!
Replays what the implementation did through the transition function of a model.

An execution is a few lines of JSON: a header with the model and its sizes, the observed state at
the start, one line for each step with the action and the observed state after it, and an end. The
replay checks that the model allows each action, and that it then shows the same state and the same
output. The states that it goes through carry a proof that they are reachable, so the theorems of
the model hold of each of them.
-/

open Lean (Json)

namespace Replay

open Hostping

/-- What the replay needs to know of a model. -/
structure Adapter where
  /-- The transition system that the theorems are about. -/
  sys : TransitionSystem
  /-- The action of a line. It can also check what the line says of an action that did not happen. -/
  action : sys.State → Json → Except String sys.Action
  /-- What a trace shows of a state, after an action or at the start. -/
  view : sys.State → Option sys.Action → Json
  /-- Checks the end of the execution. -/
  finish : sys.State → Json → Except String Unit := fun _ _ => .ok ()
  /-- The same state, computed once and for all. -/
  tidy : (s : sys.State) → { t : sys.State // t = s } := fun s => ⟨s, rfl⟩

/-- An execution that is being replayed. -/
structure Replaying (a : Adapter) where
  /-- The state of the model. -/
  state : a.sys.State
  /-- It is one that the theorems are about. -/
  reachable : a.sys.Reachable state

/-- The values of a JSON object that differ. -/
partial def differences (path : String) (model code : Json) : List String :=
  if model == code then [] else
  match model, code with
  | .obj m, .obj k =>
    let names := (m.toList.map (·.1) ++ k.toList.map (·.1)).eraseDups
    names.flatMap fun n =>
      differences (if path.isEmpty then n else s!"{path}.{n}") ((m.get? n).getD .null) ((k.get? n).getD .null)
  | _, _ => [s!"{path}: the model has {model.compress}, the code {code.compress}"]

/-- The observed states must be the same. -/
def same (model code : Json) : Except String Unit :=
  match differences "" model code with
  | [] => .ok ()
  | ds => .error ("the states differ: " ++ "; ".intercalate ds)

variable {a : Adapter}

/-- The initial state. -/
def start (a : Adapter) (observed : Json) : Except String (Replaying a) := do
  same (a.view a.sys.init none) observed
  return ⟨a.sys.init, .init⟩

/-- One step. -/
def advance (r : Replaying a) (line : Json) : Except String (Replaying a) := do
  let act ← a.action r.state (← line.getObjVal? "action")
  match h : a.sys.step r.state act with
  | none => .error s!"the model does not allow this action here: {(← line.getObjVal? "action").compress}"
  | some t =>
    same (a.view t (some act)) (← line.getObjVal? "state")
    let t' := a.tidy t
    return ⟨t'.1, by rw [t'.2]; exact .step act r.reachable h⟩

/-- A value of one of a few names. -/
def oneOf {α : Type} (j : Json) (field : String) (names : List (String × α)) : Except String α := do
  let name ← j.getObjValAs? String field
  match names.lookup name with
  | some x => .ok x
  | none => .error s!"unknown {field} {name}"

end Replay
