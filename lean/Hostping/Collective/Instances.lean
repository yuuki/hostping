import Hostping.Collective.Properties

/-! Small instances: the contract, and the contract without one mechanism. -/

namespace Hostping.Collective

/-- Two streams, two blocks of two writes. -/
def contract : Config := { streams := 2, blocks := 2, writes := fun _ => 2 }
/-- Three streams, two blocks of one write. -/
def threeStreams : Config := { streams := 3, blocks := 2, writes := fun _ => 1 }
/-- Streams write before the others are warm. -/
def noReadyBarrier : Config := { contract with readyBarrier := false }
/-- Streams sample before the others have written. -/
def noPrimedBarrier : Config := { contract with primedBarrier := false }
/-- A block without load is not noticed. -/
def noOverlapCheck : Config := { contract with overlapCheck := false }
/-- A stream that is done leaves. -/
def noTailLoad : Config := { contract with tailLoad := false }
/-- A stream that waits does not see a failure. -/
def waitsIgnoreFailure : Config := { contract with waitsSeeFailure := false }
/-- A stream that only keeps writing does not see one. -/
def tailIgnoresFailure : Config := { contract with tailSeesFailure := false }

/-- Every action. -/
def actions (c : Config) : List (Action c) :=
  [.spawn true, .spawn false] ++ (List.finRange c.streams).flatMap fun i => [.stream i true, .stream i false]

/-- A stream as plain data. -/
abbrev StreamData := Pc × Nat × Nat × List Bool × List Bool × Bool × Bool × Bool × Bool × Bool
/-- A state as plain data, to compare and to hash it. -/
abbrev Data := List StreamData × Nat × Bool × Nat × Nat × Nat × Bool

/-- A stream as plain data. -/
def Stream.data {c : Config} (w : Stream c) : StreamData :=
  (w.pc, w.block, w.writes, (List.finRange _).map w.moved, (List.finRange _).map w.fresh, w.warm, w.primed,
    w.sampled, w.covered, w.loaded)

/-- A state as plain data. -/
def State.data {c : Config} (s : State c) : Data :=
  ((List.finRange _).map fun i => (s.stream i).data, s.spawned, s.spawnFailed, s.ready, s.primed, s.done, s.failed)

/-- The state of plain data. It keeps the closures of a long execution small. -/
def State.ofData (c : Config) (d : Data) : State c :=
  let (streams, spawned, spawnFailed, ready, primed, done, failed) := d
  let streams := streams.toArray.map fun (pc, block, writes, moved, fresh, warm, primed, sampled, covered, loaded) =>
    let moved := moved.toArray
    let fresh := fresh.toArray
    ({ pc, block, writes, moved := fun i => moved.getD i false, fresh := fun i => fresh.getD i false,
       warm, primed, sampled, covered, loaded } : Stream c)
  { stream := fun i => streams.getD i {}, spawned, spawnFailed, ready, primed, done, failed }

end Hostping.Collective
