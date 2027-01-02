import Hostping.Explore
import Hostping.Passive.Instances
import Hostping.IdleRun.Instances
import Hostping.Collective.Instances

/-!
`lake exe parity INSTANCE`: prints the state graph of an instance for `scripts/lean/parity.py`, which
compares it with the graph that TLC makes of the Quint model. Goes away with Quint.
-/

set_option linter.missingDocs false

open Hostping

def obj (fields : List (String × String)) : String :=
  "{" ++ ",".intercalate (fields.map fun (k, v) => s!"\"{k}\":{v}") ++ "}"
def arr (l : List String) : String := "[" ++ ",".intercalate l ++ "]"
def tag {α : Type} [Repr α] (a : α) : String := s!"\"{((reprStr a).splitOn ".").getLast!}\""

namespace Passive
def render (s : Passive.State) : String :=
  let owed (o : Passive.Owed) := obj [("win", toString o.win), ("reports", toString o.reports)]
  let report (r : Passive.Report) :=
    obj [("kind", tag r.kind), ("events", arr (r.events.map toString)), ("rate", toString r.rate)]
  obj [("finding", toString s.finding), ("rate", toString s.rate),
    ("track", obj [("win", toString s.track.win), ("reports", toString s.track.reports),
      ("ended", toString s.track.ended), ("previous", arr (s.track.previous.map owed))]),
    ("sinceEvent", toString s.sinceEvent), ("sinceRate", toString s.sinceRate),
    ("held", obj [("held", toString s.held.held), ("win", toString s.held.win), ("rate", toString s.held.rate),
      ("age", toString s.held.age)]),
    ("rebaseline", toString s.rebaseline), ("counted", toString s.counted), ("named", arr (s.named.map toString)),
    ("written", arr (s.written.map report)), ("failed", toString s.failed)]
end Passive

namespace IdleRun
def render (s : IdleRun.State) : String :=
  let file (f : IdleRun.File) := obj [("exists", toString f.exist), ("thisBoot", toString f.thisBoot),
    ("streak", toString f.streak), ("updated", toString f.updated), ("lastIdle", toString f.lastIdle)]
  obj [("up", toString s.up), ("streak", toString s.streak),
    ("held", obj [("held", toString s.held.held), ("trigger", tag s.held.trigger), ("before", toString s.held.before),
      ("flapping", toString s.held.flapping), ("age", toString s.held.age)]),
    ("rebaseline", toString s.rebaseline), ("sinceIdle", toString s.sinceIdle), ("cur", file s.cur),
    ("dirty", toString s.dirty), ("file", file s.file), ("evidence", toString s.evidence),
    ("heldReading", tag s.heldReading),
    ("written", arr (s.written.map fun r => obj [("idle", toString r.idle), ("flapping", toString r.flapping)])),
    ("sinceRun", toString s.sinceRun), ("early", toString s.early), ("misjudged", toString s.misjudged),
    ("restored", match s.restored with | none => "-1" | some n => toString n)]
end IdleRun

namespace Collective
def render {c : Collective.Config} (s : Collective.State c) : String :=
  let set (f : Fin c.streams → Bool) := arr (((List.finRange _).filter f).map fun i => toString i.val)
  let stream (w : Collective.Stream c) := obj [("pc", tag w.pc), ("block", toString w.block),
    ("writes", toString w.writes), ("moved", set w.moved), ("fresh", set w.fresh), ("warm", toString w.warm),
    ("primed", toString w.primed), ("sampled", toString w.sampled), ("covered", toString w.covered),
    ("loaded", toString w.loaded)]
  obj [("streams", arr ((List.finRange _).map fun i => stream (s.stream i))), ("spawned", toString s.spawned),
    ("spawnFailed", toString s.spawnFailed), ("ready", toString s.ready), ("primed", toString s.primed),
    ("done", toString s.done), ("failed", toString s.failed)]
end Collective

def dump (sys : TransitionSystem) (g : Graph sys) (render : sys.State → String) : IO Unit := do
  let out ← IO.getStdout
  for s in g.states do out.putStrLn (render s)
  out.putStrLn ""
  for (i, j) in g.edges do out.putStrLn s!"{i} {j}"

def main (args : List String) : IO UInt32 := do
  let passive := [("contract", Passive.contract), ("small", Passive.small), ("lost_writes", Passive.lostWrites),
    ("ended_dropped", Passive.endedDropped), ("replaced_dropped", Passive.replacedDropped),
    ("replaced_repeated_once", Passive.replacedRepeatedOnce), ("any_window", Passive.anyWindow),
    ("endless_hold", Passive.endlessHold), ("passive_first", Passive.passiveFirst),
    ("held_not_counted", Passive.heldNotCounted)]
  let idle := [("contract", IdleRun.contract), ("with_crashes", IdleRun.withCrashes),
    ("failing_saves", IdleRun.failingSaves), ("no_hold", IdleRun.noHold),
    ("baseline_poll_decides", IdleRun.baselinePollDecides), ("no_rollback", IdleRun.noRollback),
    ("stop_keeps_held_streak", IdleRun.stopKeepsHeldStreak), ("stop_forgets_held_run", IdleRun.stopForgetsHeldRun),
    ("any_boot", IdleRun.anyBoot), ("any_age", IdleRun.anyAge), ("any_host", IdleRun.anyHost)]
  let collective := [("contract", Collective.contract), ("three_streams", Collective.threeStreams),
    ("no_ready_barrier", Collective.noReadyBarrier), ("no_primed_barrier", Collective.noPrimedBarrier),
    ("no_overlap_check", Collective.noOverlapCheck), ("no_tail_load", Collective.noTailLoad),
    ("waits_ignore_failure", Collective.waitsIgnoreFailure), ("tail_ignores_failure", Collective.tailIgnoresFailure)]
  match args with
  | ["passive_events", name] =>
    if let some c := passive.lookup name then
      dump (Passive.system c) (explore (Passive.system c) Passive.actions (κ := Passive.State) id id) Passive.render
      return 0
  | ["idle_run", name] =>
    if let some c := idle.lookup name then
      dump (IdleRun.system c) (explore (IdleRun.system c) IdleRun.actions (κ := IdleRun.State) id id) IdleRun.render
      return 0
  | ["collective_round", name] =>
    if let some c := collective.lookup name then
      dump (Collective.system c)
        (explore (Collective.system c) (Collective.actions c) Collective.State.data (Collective.State.ofData c))
        Collective.render
      return 0
  | _ => pure ()
  IO.eprintln "usage: parity MODEL INSTANCE, as in specs/checks.json"
  return 2
