import Hostping.IdleRun.Properties

/-! Small instances: the contract, and the contract without one mechanism or assumption. -/

namespace Hostping.IdleRun

/-- The daemon always stops in an orderly way. The idle cadence relies on that. -/
def contract : Config := { flap := 2, interval := 3 }
/-- It can also be killed at any time. -/
def withCrashes : Config := { contract with crashes := true }
/-- The instance that the traces of the Go tests run on (`internal/agent/idle_run_trace_test.go`). -/
def traced : Config := { flap := 3, interval := 3, crashes := true }
/-- The state file cannot always be written. -/
def failingSaves : Config := { withCrashes with savesFail := true }
/-- The report of an idle-mode run is written at once. -/
def noHold : Config := { contract with hold := false }
/-- The poll right after the run confirms it. -/
def baselinePollDecides : Config := { contract with skipBaseline := false }
/-- A discarded run stays in the streak. -/
def noRollback : Config := { contract with rollBack := false }
/-- A run that was held at the end stays in the streak. -/
def stopKeepsHeldStreak : Config := { contract with stopRollsBack := false }
/-- A run that was held at the end does not count for the cadence. -/
def stopForgetsHeldRun : Config := { contract with stopCountsRun := false }
/-- A file of an earlier boot is restored. -/
def anyBoot : Config := { contract with checkBoot := false }
/-- So is one of any age. -/
def anyAge : Config := { contract with checkAge := false }
/-- A busy host confirms a run. -/
def anyHost : Config := { contract with checkIdle := false }

theorem contract_contract : contract.Contract := by constructor <;> decide
theorem withCrashes_contract : withCrashes.Contract := by constructor <;> decide
theorem traced_contract : traced.Contract := by constructor <;> decide

/-- Every action. -/
def actions : List Action :=
  ([.pollFails, .hostIdle, .hostBusy, .hostUnknown].flatMap fun poll => [true, false].flatMap fun alarm =>
    [.gray, .clean, .untested, .runFails].flatMap fun reading => [true, false].map fun saveOk =>
      .tick poll alarm reading saveOk) ++
  [.stop true, .stop false, .crash, .start true, .start false, .down]

end Hostping.IdleRun
