import Std.Data.HashMap
import Hostping.Lts

/-!
# Exploration of small instances

Every state that a finite instance can reach, breadth first, with the transition
function of the proofs. It proves nothing: it is a check that is quick after a change of a
model, and it finds the shortest execution that leads to a state.
-/

namespace Hostping

structure Exploration (M : Lts) where
  /-- The distinct states that were reached. -/
  states : Nat
  /-- The enabled pairs of a state and an action. -/
  steps : Nat
  /-- The states on the longest of the shortest paths from the initial one. -/
  depth : Nat
  /-- The actions that lead to the first state with the property looked for. -/
  found : Option (List M.Action)

/-- Explores `M` from its initial state with `actions`, until a state satisfies `goal`. -/
partial def explore (M : Lts) [BEq M.State] [Hashable M.State] (actions : List M.Action)
    (goal : M.State → Bool := fun _ => false) : Exploration M := Id.run do
  let mut seen : Std.HashMap M.State Nat := {(M.init, 0)}
  -- Each state with the index of the one before it and the action between them.
  let mut queue : Array (M.State × Nat × Option M.Action) := #[(M.init, 0, none)]
  let mut depths : Array Nat := #[1]
  let mut steps := 0
  let mut i := 0
  while h : i < queue.size do
    let (s, _, _) := queue[i]
    if goal s then
      return ⟨queue.size, steps, depths.back!, some (path queue i [])⟩
    for a in actions do
      if let some t := M.next s a then
        steps := steps + 1
        if !seen.contains t then
          seen := seen.insert t queue.size
          queue := queue.push (t, i, some a)
          depths := depths.push (depths[i]! + 1)
    i := i + 1
  return ⟨queue.size, steps, depths.back!, none⟩
where
  path (queue : Array (M.State × Nat × Option M.Action)) (i : Nat) (acc : List M.Action) : List M.Action :=
    match queue[i]? with
    | some (_, j, some a) => path queue j (a :: acc)
    | _ => acc

end Hostping
