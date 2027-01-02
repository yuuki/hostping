import Replay.Passive
import Replay.IdleRun
import Replay.Collective

/-!
`lake exe replay FILE…`: every execution in the files must be one of its model.
`lake exe replay --reject FILE…`: no file may be; the tests of the replay itself.
-/

open Lean (Json)

set_option linter.missingDocs false

namespace Replay

/-- A model and the sizes that a header gives it. -/
inductive Model where
  | passive (c : Hostping.Passive.Config)
  | idleRun (c : Hostping.IdleRun.Config)
  | collective (c : Hostping.Collective.Config)

def Model.adapter : Model → Adapter
  | .passive c => Passive.adapter c
  | .idleRun c => IdleRun.adapter c
  | .collective c => Collective.adapter c

def model (header : Json) : Except String Model := do
  match ← header.getObjValAs? String "model" with
  | "passive" => return .passive (← Passive.config header)
  | "idle_run" => return .idleRun (← IdleRun.config header)
  | "collective" => return .collective (← Collective.config header)
  | name => .error s!"unknown model {name}"

/-- Where the replay of a file is. -/
inductive Place where
  /-- Between two executions. -/
  | outside
  /-- After a header. -/
  | opened (m : Model)
  /-- In an execution. -/
  | inside (m : Model) (r : Replaying m.adapter)

structure Totals where
  executions : Nat := 0
  steps : Nat := 0

def line (place : Place) (n : Totals) (text : String) : Except String (Place × Totals) := do
  let j ← Json.parse text
  match place with
  | .outside => return (.opened (← model j), n)
  | .opened m =>
    -- The collective trace starts with the first step: before it there is nothing to see.
    match j.getObjVal? "action", j.getObjVal? "state" with
    | .ok _, _ => return (.inside m (← advance ⟨m.adapter.sys.init, .init⟩ j), { n with steps := n.steps + 1 })
    | _, .ok s => return (.inside m (← start m.adapter s), n)
    | _, _ => .error "want a state or a step"
  | .inside m r =>
    match j.getObjVal? "end" with
    | .ok e => m.adapter.finish r.state e; return (.outside, { n with executions := n.executions + 1 })
    | .error _ => return (.inside m (← advance r j), { n with steps := n.steps + 1 })

/-- Replays a file, or says at which line the code and the model part. -/
def file (path : System.FilePath) : IO (Except String Totals) := do
  let h ← IO.FS.Handle.mk path .read
  let mut place := Place.outside
  let mut n : Totals := {}
  let mut number := 0
  repeat
    let text ← h.getLine
    if text.isEmpty then break
    number := number + 1
    match line place n text with
    | .ok (p, m) => place := p; n := m
    | .error e => return .error s!"{path}:{number}: execution {n.executions + 1}: {e}"
  match place with
  | .outside => if n.executions == 0 then return .error s!"{path}: no execution" else return .ok n
  | _ => return .error s!"{path}: the last execution has no end"

end Replay

def main (args : List String) : IO UInt32 := do
  let (reject, files) := match args with
    | "--reject" :: files => (true, files)
    | files => (false, files)
  if files.isEmpty then
    IO.eprintln "usage: replay [--reject] FILE…"
    return 2
  let mut ok := true
  for path in files do
    match ← Replay.file path with
    | .ok n =>
      ok := ok && !reject
      IO.println s!"{if reject then "FAIL" else "ok  "} {path}: {n.executions} executions, {n.steps} steps, all as in the model"
    | .error e =>
      ok := ok && reject
      IO.println s!"{if reject then "ok   rejected" else "FAIL"} {e}"
  return if ok then 0 else 1
