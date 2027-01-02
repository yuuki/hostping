import Hostping.CollectiveRound.Model

/-! # The instances that are explored and refuted -/

namespace Hostping.CollectiveRound

/-- Every action of a round with this many streams. -/
def actions (streams : Nat) : List Action :=
  [.spawn true, .spawn false] ++ (List.range streams).flatMap fun id => [.stream id true, .stream id false]

def contract : Config := { streams := 2, blocks := 2, writes := 2 }
def threeStreams : Config := { streams := 3, blocks := 1, writes := 1 }

/-! Each of the following is the contract without one mechanism. -/

def noReadyBarrier : Config := { contract with readyBarrier := false }
def noPrimedBarrier : Config := { contract with primedBarrier := false }
def noOverlapCheck : Config := { contract with overlapCheck := false }
def noTailLoad : Config := { contract with tailLoad := false }
def waitsIgnoreFailure : Config := { contract with waitsSeeFailure := false }
def tailIgnoresFailure : Config := { contract with tailSeesFailure := false }

end Hostping.CollectiveRound
