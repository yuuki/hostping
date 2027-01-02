import Replay.Common
import Hostping.IdleRun.Model

/-! The traces of `internal/agent/idle_run_trace_test.go`. -/

open Lean (Json)

namespace Replay.IdleRun

open Hostping.IdleRun

/-- What the Go test observes. -/
def view (s : State) : Json := Json.mkObj [
  ("up", s.up), ("streak", s.streak),
  ("held", Json.mkObj [("held", s.held.held), ("trigger", match s.held.trigger with | .idle => "idle" | .alarm => "alarm"),
    ("before", s.held.before), ("flapping", s.held.flapping), ("age", s.held.age)]),
  ("file", Json.mkObj [("exists", s.file.exist), ("this_boot", s.file.thisBoot), ("streak", s.file.streak),
    ("updated", s.file.updated), ("last_idle", s.file.lastIdle)]),
  ("written", .arr (s.written.toArray.map fun r => Json.mkObj [("idle", r.idle), ("flapping", r.flapping)]))]

/-- The action. The state file of the tests can always be written. -/
def action (j : Json) : Except String Action := do
  match ← j.getObjValAs? String "kind" with
  | "tick" =>
    let poll ← oneOf j "poll" [("fails", Poll.pollFails), ("host_idle", .hostIdle), ("host_busy", .hostBusy),
      ("host_unknown", .hostUnknown)]
    let reading ← oneOf j "reading" [("gray", Reading.gray), ("clean", .clean), ("untested", .untested),
      ("run_fails", .runFails)]
    return .tick poll (← j.getObjValAs? Bool "alarm") reading true
  | "stop" => return .stop true
  | "crash" => return .crash
  | "start" => return .start (← j.getObjValAs? Bool "reboot")
  | "down" => return .down
  | kind => .error s!"unknown kind {kind}"

/-- The sizes in the header. -/
def config (header : Json) : Except String Config := do
  return { flap := ← header.getObjValAs? Nat "flap", interval := ← header.getObjValAs? Nat "interval", crashes := true }

/-- The adapter. -/
def adapter (c : Config) : Adapter := { sys := system c, action := fun _ => action, view := fun s _ => view s }

end Replay.IdleRun
