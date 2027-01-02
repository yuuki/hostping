import Hostping.Explore
import Hostping.PassiveEvents.Instances
import Hostping.PassiveEvents.Properties
import Hostping.PassiveEvents.Trace
import Hostping.IdleRun.Instances
import Hostping.IdleRun.Properties
import Hostping.IdleRun.Trace
import Hostping.CollectiveRound.Instances
import Hostping.CollectiveRound.Trace

/-!
# The command `models`

`models explore` visits every state of the small instances. `models replay FILE...` replays
recorded executions. `models reject FILE...` does the same with executions that must not be
accepted. README.md explains them.
-/

open Lean Hostping

/-- Explores an instance: its properties hold, and it has as many states, enabled steps and
steps to the farthest state as when README.md was written. -/
def check (name : String) (M : Lts) [BEq M.State] [Hashable M.State] (actions : List M.Action)
    (safe : M.State → Bool) (states steps depth : Nat) : IO Bool := do
  let e := explore M actions (!safe ·)
  let ok := e.found.isNone && e.states == states && e.steps == steps && e.depth == depth
  IO.println s!"{if ok then "ok  " else "FAIL"} {name}: {e.states} states, {e.steps} steps, depth {e.depth}"
  if let some path := e.found then IO.println s!"  a property is violated after {path.length} steps"
  else if !ok then IO.println s!"  expected {states} states, {steps} steps, depth {depth}"
  return ok

def exploreAll : IO Bool := do
  let results ← [
    check "passive_events contract" (PassiveEvents.system PassiveEvents.contract) PassiveEvents.actions
      (fun s => decide (PassiveEvents.Safety PassiveEvents.contract s)) 10310 166858 10,
    check "passive_events small" (PassiveEvents.system PassiveEvents.small) PassiveEvents.actions
      (fun s => decide (PassiveEvents.Safety PassiveEvents.small s)) 2662 39350 8,
    check "idle_run contract" (IdleRun.system IdleRun.contract) IdleRun.actions
      (fun s => decide (IdleRun.Safety IdleRun.contract s ∧ IdleRun.IdleCadenceKept s)) 13771 427233 23,
    check "idle_run withCrashes" (IdleRun.system IdleRun.withCrashes) IdleRun.actions
      (fun s => decide (IdleRun.Safety IdleRun.withCrashes s)) 33735 1031484 25,
    check "collective_round contract" (CollectiveRound.system CollectiveRound.contract) (CollectiveRound.actions 2)
      (fun s => decide (CollectiveRound.Safety CollectiveRound.contract s)) 8734 25430 49,
    check "collective_round threeStreams" (CollectiveRound.system CollectiveRound.threeStreams) (CollectiveRound.actions 3)
      (fun s => decide (CollectiveRound.Safety CollectiveRound.threeStreams s)) 97943 428290 51].mapM id
  return results.all id

/-- Parses the lines of one execution and replays them. `n` is the number of its first line. -/
def replayLines {M : Lts} (R : Recording M) (parse : Json → Except String R.Line) (n : Nat) (lines : List Json) :
    Except (Nat × String) Unit := do
  let parsed ← lines.zipIdx.mapM fun (l, i) => (parse l).mapError (n + i, ·)
  discard <| R.replay n M.init parsed

/-- The first line of an execution names the model and its parameters. -/
def replayExecution (header : Json) (n : Nat) (lines : List Json) : Except (Nat × String) Unit := do
  let at' {α} (e : Except String α) := e.mapError (n - 1, ·)
  if lines.isEmpty then throw (n - 1, "an execution without a step")
  match ← at' (header.getObjValAs? String "model") with
  | "passive_events" =>
    let p : PassiveEvents.Params ← at' (fromJson? header)
    at' (require (p.every > 0) "every is 0")
    replayLines (PassiveEvents.recording p.config) (fun j => return (← fromJson? j, ← fromJson? j)) n lines
  | "idle_run" =>
    let p : IdleRun.Params ← at' (fromJson? header)
    replayLines (IdleRun.recording p.config) (fun j => return (← fromJson? j, ← fromJson? j)) n lines
  | "collective_round" =>
    let p : CollectiveRound.Params ← at' (fromJson? header)
    at' (require (p.blocks > 0 && p.writes > 0) "a round without a write")
    replayLines (CollectiveRound.recording p.config) (fromJson? (α := CollectiveRound.Line)) n lines
  | other => throw (n - 1, s!"unknown model {other}")

/-- Whether an execution ends as it should, or what is wrong with it. With `reject` that is an
error with the text that its first line names, and without it no error. -/
def judge (reject : Bool) (header : Json) (n : Nat) (lines : List Json) : Except (Nat × String) Unit :=
  match reject, replayExecution header n lines with
  | false, result => result
  | true, .ok () => .error (n - 1, "the model accepts this execution")
  | true, .error (i, e) => match header.getObjValAs? String "rejected" with
    | .ok text => if (e.splitOn text).length > 1 then .ok () else .error (i, s!"rejected, but not for {text}: {e}")
    | .error e => .error (n - 1, e)

/-- Replays every execution in a file. -/
def replayFile (reject : Bool) (file : System.FilePath) : IO Bool := do
  -- The executions, each with its first line and the number of the next, latest first.
  let mut executions : List (Json × Nat × List Json) := []
  let mut steps := 0
  for line in ← IO.FS.lines file, i in [1 : 1 <<< 62] do
    let json ← match Json.parse line with
      | .ok json => pure json
      | .error e => IO.println s!"FAIL {file}:{i}: {e}"; return false
    match json.getObjVal? "model", executions with
    | .ok _, _ => executions := (json, i + 1, []) :: executions
    | .error _, (header, n, lines) :: rest => executions := (header, n, json :: lines) :: rest; steps := steps + 1
    | .error _, [] => IO.println s!"FAIL {file}:{i}: no model"; return false
  if executions.isEmpty then IO.println s!"FAIL {file}: no execution"; return false
  for (header, n, lines) in executions.reverse do
    if let .error (at', e) := judge reject header n lines.reverse then
      IO.println s!"FAIL {file}:{at'}: {e}"
      return false
  IO.println s!"ok   {file}: {executions.length} executions, {steps} steps{if reject then ", all rejected" else ""}"
  return true

def main : List String → IO UInt32
  | ["explore"] => return if ← exploreAll then 0 else 1
  | command :: file :: files => do
    if command != "replay" && command != "reject" then usage else
      let results ← (file :: files).mapM fun f => replayFile (command == "reject") ⟨f⟩
      return if results.all id then 0 else 1
  | _ => usage
where
  usage := do
    IO.eprintln "usage: models explore | models replay FILE... | models reject FILE..."
    return 2
