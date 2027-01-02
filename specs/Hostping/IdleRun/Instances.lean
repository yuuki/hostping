import Hostping.IdleRun.Model

/-! # The instances that are explored, refuted and replayed -/

namespace Hostping.IdleRun

/-- Every action of the model. -/
def actions : List Action :=
  ([Poll.hostIdle, .hostBusy, .hostUnknown, .pollFails].flatMap fun poll => [false, true].flatMap fun alarm =>
    [Reading.gray, .clean, .untested, .runFails].flatMap fun reading => [true, false].map fun saveOk =>
      .tick poll alarm reading saveOk) ++
  [.stop true, .stop false, .crash, .start false, .start true, .stayDown]

/-- The daemon stops in an orderly way. The idle cadence relies on that. -/
def contract : Config := { flap := 2, interval := 3 }
/-- It can also be killed at any time. -/
def withCrashes : Config := { contract with crashes := true }
/-- The sizes of the daemon in `internal/agent/idle_run_trace_test.go`. -/
def replayed : Config := { flap := 3, interval := 3, crashes := true }

/-- The contract without an assumption: the state file cannot always be written. -/
def failingSaves : Config := { withCrashes with savesFail := true }

/-! Each of the following is the contract without one mechanism. -/

def noHold : Config := { contract with hold := false }
def baselinePollDecides : Config := { contract with skipBaseline := false }
def noRollback : Config := { contract with rollBack := false }
def stopKeepsHeldStreak : Config := { contract with stopRollsBack := false }
def stopForgetsHeldRun : Config := { contract with stopCountsRun := false }
def anyBoot : Config := { contract with checkBoot := false }
def anyAge : Config := { contract with checkAge := false }
def anyHost : Config := { contract with checkIdle := false }

end Hostping.IdleRun
