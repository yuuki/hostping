import Replay.Common
import Hostping.Collective.Properties

/-! The traces of `zig/src/collective_trace.zig`. -/

open Lean (Json)

namespace Replay.Collective

open Hostping.Collective

variable {c : Config}

/-- The name of a place in the Zig code (`At`). -/
def name : Pc → String
  | .notStarted => "not_started"
  | .warming => "warming"
  | .atReady => "at_ready"
  | .priming => "priming"
  | .atPrimed => "at_primed"
  | .snapshot => "snapshot"
  | .sampling => "sampling"
  | .writing => "writing"
  | .checking => "checking"
  | .tail => "tail"
  | .tailWriting => "tail_writing"
  | .failing => "failing"
  | .exited => "exited"

/-- What the Zig test observes: the counters, and where the stream is that took the step. -/
def view (s : State c) (a : Option (Action c)) : Json :=
  let counters : List (String × Json) := [("ready", s.ready), ("primed", s.primed), ("done", s.done), ("failed", s.failed)]
  Json.mkObj <| match a with
    | some (.stream id _) => ("at", .str (name (s.stream id).pc)) :: counters
    | _ => counters

/-- The action. -/
def action (c : Config) (j : Json) : Except String (Action c) :=
  match j.getObjVal? "spawn" with
  | .ok ok => return .spawn (← ok.getBool?)
  | .error _ => do
    let id ← j.getObjValAs? Nat "stream"
    if h : id < c.streams then return .stream ⟨id, h⟩ (← j.getObjValAs? Bool "write") else .error s!"no stream {id}"

/-- `collective.run` returns when every thread has ended, without an error if the round is valid. -/
def finish (s : State c) (j : Json) : Except String Unit := do
  let valid ← j.getObjValAs? Bool "valid"
  if ¬ Joined s then .error "the code returned although the round of the model goes on"
  if valid != decide (Valid s) then .error s!"valid: the model has {decide (Valid s)}, the code {valid}"

/-- A function, with its values computed once. Without this, each step would make the next one slower. -/
def table {n : Nat} {α : Type} (f : Fin n → α) : { g : Fin n → α // g = f } :=
  let v := Vector.ofFn f
  ⟨fun i => v[i], by funext i; simp [v]⟩

/-- The same for a state. -/
def tidy (s : State c) : { t : State c // t = s } :=
  let stream := table fun i =>
    let w := s.stream i
    let moved := table w.moved
    let fresh := table w.fresh
    ({ w with moved := moved.1, fresh := fresh.1 } : Stream c)
  ⟨{ s with stream := stream.1 }, by simp [stream, (table _).2]⟩

/-- The sizes in the header. -/
def config (header : Json) : Except String Config := do
  return Config.ofIters (← header.getObjValAs? Nat "streams") (← header.getObjValAs? Nat "iters")

/-- The adapter. -/
def adapter (c : Config) : Adapter := { sys := system c, action := fun _ => action c, view, finish, tidy }

end Replay.Collective
