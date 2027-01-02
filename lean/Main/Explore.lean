import Hostping.Explore
import Hostping.Passive.Instances
import Hostping.IdleRun.Instances
import Hostping.Collective.Instances

/-!
`lake exe explore [--trace] [INSTANCE…]`: explores the small instances and checks that each property
holds or is violated as expected. `--trace` prints the shortest counterexamples.
-/

set_option linter.missingDocs false

open Hostping

/-- A check of an instance: a property and whether it holds in every reachable state. -/
structure Check (σ : Type) where
  name : String
  holds : Bool
  test : σ → Bool

def holds {σ : Type} (name : String) (test : σ → Bool) : Check σ := ⟨name, true, test⟩
def never {σ : Type} (name : String) (test : σ → Bool) : Check σ := ⟨name, false, fun s => !test s⟩

/-- Explore one instance and report. -/
def runInstance (trace : Bool) (name : String) (sys : TransitionSystem) (actions : List sys.Action)
    {κ : Type} [BEq κ] [Hashable κ] (key : sys.State → κ) (ofKey : κ → sys.State) [Repr sys.Action]
    (checks : List (Check sys.State)) : IO Bool := do
  let g := explore sys actions key ofKey
  IO.println s!"{name}: {g.states.size} states, {g.edges.size} transitions, depth {g.depth}"
  let mut ok := true
  for c in checks do
    let bad := g.states.findIdx? fun s => !c.test s
    let asExpected := bad.isNone == c.holds
    ok := ok && asExpected
    let what := match bad with
      | none => "holds"
      | some i => s!"violated after {(g.path i).length} steps"
    IO.println s!"  {if asExpected then "ok  " else "FAIL"} {c.name}: {what}"
    if let some i := bad then
      if trace || !asExpected then
        for a in g.path i do IO.println s!"        {(repr a).pretty 1000}"
  return ok

namespace PassiveChecks
open Passive

def all (c : Config) : List (Check State) :=
  [holds "NoEventForgotten" (fun s => NoEventForgotten c s), holds "CountsAreExact" (fun s => CountsAreExact s),
   holds "NothingOverdue" (fun s => NothingOverdue c s), holds "HoldIsLimited" (fun s => HoldIsLimited c s),
   holds "HeldReportFirst" (fun s => HeldReportFirst c s), holds "EndedIsDropped" (fun s => EndedIsDropped c s)]

def violated (c : Config) (name : String) : List (Check State) :=
  (all c).filterMap fun k => if k.name == name then some { k with holds := false } else none

/-- Situations that the contract reaches, so each negation is violated. -/
def witnesses (c : Config) : List (Check State) :=
  [never "two owed events" fun s => s.track.previous.length ≥ 2,
   never "a held report of a replaced event" fun s => s.held.held && s.held.win != 0 && s.held.win != s.track.win,
   never "two reports in a tick" fun s => s.written.length ≥ 2,
   never "all events named" fun s => some s.counted == c.maxEvents && s.named.all (· ≥ c.reports)]

def instances : List (String × Config × List (Check State)) :=
  [("passive.contract", contract, all contract ++ witnesses contract), ("passive.small", small, all small),
   ("passive.lostWrites", lostWrites, violated lostWrites "NoEventForgotten"),
   ("passive.endedDropped", endedDropped, violated endedDropped "NoEventForgotten"),
   ("passive.replacedDropped", replacedDropped, violated replacedDropped "NoEventForgotten"),
   ("passive.replacedRepeatedOnce", replacedRepeatedOnce, violated replacedRepeatedOnce "NoEventForgotten"),
   ("passive.anyWindow", anyWindow, violated anyWindow "CountsAreExact"),
   ("passive.heldNotCounted", heldNotCounted, violated heldNotCounted "CountsAreExact"),
   ("passive.endlessHold", endlessHold, violated endlessHold "HoldIsLimited"),
   ("passive.passiveFirst", passiveFirst, violated passiveFirst "HeldReportFirst")]
end PassiveChecks

namespace IdleRunChecks
open IdleRun

def all (c : Config) : List (Check State) :=
  [holds "OnlyConfirmedRunsCount" (fun s => OnlyConfirmedRunsCount s), holds "NoInventedStreak" (fun s => NoInventedStreak s),
   holds "FileHoldsConfirmedRuns" (fun s => FileHoldsConfirmedRuns c s), holds "FlappingIsProven" (fun s => FlappingIsProven c s),
   holds "IdleReportsAreConfirmed" (fun s => IdleReportsAreConfirmed s), holds "RestoredIsRecent" (fun s => RestoredIsRecent c s),
   holds "IdleCadenceKept" (fun s => IdleCadenceKept s)]

def violated (c : Config) (names : List String) : List (Check State) :=
  (all c).filterMap fun k => if names.contains k.name then some { k with holds := false } else none

/-- Situations that the contract reaches, so each negation is violated. -/
def witnesses : List (Check State) :=
  [never "a flapping diagnosis" fun s => s.written.any (·.flapping),
   never "a streak restored" fun s => s.restored.isSome && s.streak > 0]

def instances : List (String × Config × List (Check State)) :=
  [("idleRun.contract", contract, all contract ++ witnesses),
   ("idleRun.withCrashes", withCrashes,
     (all withCrashes).map fun k => if k.name == "IdleCadenceKept" then { k with holds := false } else k),
   ("idleRun.failingSaves", failingSaves, violated failingSaves ["NoInventedStreak"]),
   ("idleRun.noHold", noHold, violated noHold ["IdleReportsAreConfirmed"]),
   ("idleRun.baselinePollDecides", baselinePollDecides, violated baselinePollDecides ["IdleReportsAreConfirmed"]),
   ("idleRun.noRollback", noRollback, violated noRollback ["NoInventedStreak", "FlappingIsProven"]),
   ("idleRun.stopKeepsHeldStreak", stopKeepsHeldStreak, violated stopKeepsHeldStreak ["NoInventedStreak"]),
   ("idleRun.stopForgetsHeldRun", stopForgetsHeldRun, violated stopForgetsHeldRun ["IdleCadenceKept"]),
   ("idleRun.anyHost", anyHost, violated anyHost ["IdleReportsAreConfirmed", "NoInventedStreak"]),
   ("idleRun.anyBoot", anyBoot, violated anyBoot ["NoInventedStreak"]),
   ("idleRun.anyAge", anyAge, violated anyAge ["RestoredIsRecent"])]
end IdleRunChecks

namespace CollectiveChecks
open Collective

def all (c : Config) : List (Check (State c)) :=
  [holds "WritesAfterWarmUp" (fun s => WritesAfterWarmUp s), holds "SamplesAfterPrimers" (fun s => SamplesAfterPrimers s),
   holds "LoadWhileSampling" (fun s => LoadWhileSampling s), holds "ValidRoundOverlaps" (fun s => ValidRoundOverlaps s)]

def violated (c : Config) (name : String) : List (Check (State c)) :=
  (all c).filterMap fun k => if k.name == name then some { k with holds := false } else none

/-- The known gap, and situations that the contract reaches, so each negation is violated. -/
def witnesses (c : Config) : List (Check (State c)) :=
  [⟨"ValidRoundIsLoaded", false, fun s => ValidRoundIsLoaded s⟩,
   never "a valid round" fun s => Valid s,
   never "too little overlap" fun s => Joined s ∧ s.spawnFailed = false ∧ ∃ i, (s.stream i).covered = false]

def instances : List (String × (c : Config) × List (Check (State c))) :=
  [("collective.contract", ⟨contract, all contract ++ witnesses contract⟩),
   ("collective.threeStreams", ⟨threeStreams, all threeStreams⟩),
   ("collective.noReadyBarrier", ⟨noReadyBarrier, violated noReadyBarrier "WritesAfterWarmUp"⟩),
   ("collective.noPrimedBarrier", ⟨noPrimedBarrier, violated noPrimedBarrier "SamplesAfterPrimers"⟩),
   ("collective.noOverlapCheck", ⟨noOverlapCheck, violated noOverlapCheck "ValidRoundOverlaps"⟩),
   ("collective.noTailLoad", ⟨noTailLoad, violated noTailLoad "LoadWhileSampling"⟩),
   ("collective.waitsIgnoreFailure", ⟨waitsIgnoreFailure, all waitsIgnoreFailure⟩),
   ("collective.tailIgnoresFailure", ⟨tailIgnoresFailure, all tailIgnoresFailure⟩)]
end CollectiveChecks

instance (c : Passive.Config) : Repr (Passive.system c).Action := inferInstanceAs (Repr Passive.Action)
instance (c : IdleRun.Config) : Repr (IdleRun.system c).Action := inferInstanceAs (Repr IdleRun.Action)
instance (c : Collective.Config) : Repr (Collective.system c).Action := inferInstanceAs (Repr (Collective.Action c))

def main (args : List String) : IO UInt32 := do
  let trace := args.contains "--trace"
  let only := args.filter (· != "--trace")
  let wanted (name : String) := only.isEmpty || only.contains name
  let mut ok := true
  for (name, c, checks) in PassiveChecks.instances do
    if wanted name then
      ok := (← runInstance trace name (Passive.system c) Passive.actions id id
        (checks : List (Check (Passive.system c).State)) (κ := Passive.State)) && ok
  for (name, c, checks) in IdleRunChecks.instances do
    if wanted name then
      ok := (← runInstance trace name (IdleRun.system c) IdleRun.actions id id
        (checks : List (Check (IdleRun.system c).State)) (κ := IdleRun.State)) && ok
  for (name, ⟨c, checks⟩) in CollectiveChecks.instances do
    if wanted name then
      ok := (← runInstance trace name (Collective.system c) (Collective.actions c) Collective.State.data
        (Collective.State.ofData c) (checks : List (Check (Collective.system c).State))) && ok
  return if ok then 0 else 1
