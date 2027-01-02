import Hostping.Passive.Properties

/-! Small instances: the contract, and the contract without one mechanism or assumption. -/

namespace Hostping.Passive

/-- The contract with three events. -/
def contract : Config := { every := 3, holdLimit := 2, maxEvents := some 3 }
/-- The contract with two events. -/
def small : Config := { every := 2, holdLimit := 2, maxEvents := some 2 }
/-- The instance that the traces of the Go tests run on (`internal/agent/passive_trace_test.go`). -/
def traced : Config := { every := 4, holdLimit := 2 }
/-- Reports that are due cannot be written. -/
def lostWrites : Config := { small with writesSucceed := false }
/-- An event whose finding ended is dropped. -/
def endedDropped : Config := { small with keepEnded := false }
/-- An event that a newer one replaced is dropped. -/
def replacedDropped : Config := { small with keepReplaced := false }
/-- A replaced event is repeated by one report only, as the daemon did up to 0.4.0. -/
def replacedRepeatedOnce : Config := { small with countReplaced := false }
/-- An engine report counts for any event. -/
def anyWindow : Config := { small with matchWindow := false }
/-- A held report stops the passive ones for ever. -/
def endlessHold : Config := { small with limitHold := false }
/-- A held report does not stop the passive ones. -/
def passiveFirst : Config := { small with holdFirst := false }
/-- A held report does not count for an event that a newer one replaced. -/
def heldNotCounted : Config := { small with countHeld := false }

theorem contract_contract : contract.Contract := by constructor <;> decide
theorem small_contract : small.Contract := by constructor <;> decide
theorem traced_contract : traced.Contract := by constructor <;> decide

/-- Every action. -/
def actions : List Action :=
  [.counted, .unchanged, .ends].flatMap fun sample => [true, false].flatMap fun rate =>
    [.fails, .hostIdle, .hostBusy].flatMap fun poll => [true, false].map fun starts =>
      { sample, rate, poll, starts }

end Hostping.Passive
