import Replay.Common
import Hostping.Passive.Model

/-! The traces of `internal/agent/passive_trace_test.go`. -/

open Lean (Json)

namespace Replay.Passive

open Hostping.Passive

/-- What the Go test observes. -/
def view (s : State) : Json := Json.mkObj [
  ("written", .arr (s.written.toArray.map fun r => Json.mkObj [
    ("kind", match r.kind with | .passive => "passive" | .engine => "engine"), ("events", Lean.toJson r.events),
    ("rate", r.rate)])),
  ("track", Json.mkObj [("win", s.track.win), ("reports", s.track.reports), ("ended", s.track.ended),
    ("previous", .arr (s.track.previous.toArray.map fun o => Json.mkObj [("win", o.win), ("reports", o.reports)]))]),
  ("held", Json.mkObj [("held", s.held.held), ("win", s.held.win), ("rate", s.held.rate), ("age", s.held.age)]),
  ("since_event", s.sinceEvent), ("since_rate", s.sinceRate)]

/-- The action. `alarm` is what the test asked for, `starts` what the daemon did: a run that was asked
for and did not start must be one that the model does not allow. -/
def action (c : Config) (s : State) (j : Json) : Except String Action := do
  let act : Action := {
    sample := ← oneOf j "sample" [("counted", .counted), ("unchanged", .unchanged), ("ends", .ends)]
    rate := ← j.getObjValAs? Bool "rate"
    poll := ← oneOf j "poll" [("fails", .fails), ("host_idle", .hostIdle), ("host_busy", .hostBusy)]
    starts := ← j.getObjValAs? Bool "starts" }
  let alarm ← j.getObjValAs? Bool "alarm"
  if act.starts && !alarm then .error "a run started that nothing asked for"
  if alarm && !act.starts && decide (Allowed c s { act with starts := true }) then
    .error "no run started although the model allows the one that was asked for"
  return act

/-- The sizes in the header. -/
def config (header : Json) : Except String Config := do
  return { every := ← header.getObjValAs? Nat "every", holdLimit := ← header.getObjValAs? Nat "hold_limit",
           reports := ← header.getObjValAs? Nat "reports" }

/-- The adapter. -/
def adapter (c : Config) : Adapter := { sys := system c, action := action c, view := fun s _ => view s }

end Replay.Passive
