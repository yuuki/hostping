import Hostping.PassiveEvents.Model

/-! # The instances that are explored, refuted and replayed -/

namespace Hostping.PassiveEvents

/-- Every action of the model. -/
def actions : List Action :=
  [Sample.counted, .unchanged, .ends].flatMap fun sample => [true, false].flatMap fun rate =>
    [Poll.fails, .hostIdle, .hostBusy].flatMap fun poll => [true, false].map fun starts =>
      ⟨sample, rate, poll, starts⟩

def contract : Config := { events := some 3, every := 3, holdLimit := 2 }
/-- The contract at a smaller size. -/
def small : Config := { events := some 2, every := 2, holdLimit := 2 }
/-- The contract at the sizes of the daemon in `internal/agent/passive_trace_test.go`. -/
def replayed : Config := { every := 4, holdLimit := 2 }

/-! Each of the following is the contract without one assumption or mechanism. -/

def lostWrites : Config := { small with writesSucceed := false }
def endedDropped : Config := { small with keepEnded := false }
def replacedDropped : Config := { small with keepReplaced := false }
/-- A replaced event is repeated by one report only, as the daemon did up to 0.4.0. -/
def replacedRepeatedOnce : Config := { small with countReplaced := false }
def heldNotCounted : Config := { small with countHeld := false }
def anyWindow : Config := { small with matchWindow := false }
def endlessHold : Config := { small with limitHold := false }
def passiveFirst : Config := { small with holdFirst := false }

end Hostping.PassiveEvents
