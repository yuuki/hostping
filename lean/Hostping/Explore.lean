import Hostping.TransitionSystem
import Std.Data.HashMap

/-!
Breadth-first exploration of a finite instance. It finds the shortest counterexample when a change
of a model breaks a property, before anyone looks at a proof. It proves nothing: `Theorems.lean`
and `Counterexamples.lean` of each model do.
-/

namespace Hostping

/-- The reachable states of an instance, in the order in which they were found. -/
structure Graph (sys : TransitionSystem) where
  /-- The states. -/
  states : Array sys.State
  /-- How each state was first reached: the state before it and the action. -/
  parent : Array (Option (Nat × sys.Action))
  /-- The steps, without duplicates. -/
  edges : Array (Nat × Nat)
  /-- The number of steps to the farthest state, plus 1 as TLC counts. -/
  depth : Nat

/-- Explore `sys` from its initial state. `key` identifies a state. -/
partial def explore (sys : TransitionSystem) (actions : List sys.Action) {κ : Type} [BEq κ] [Hashable κ]
    (key : sys.State → κ) (ofKey : κ → sys.State) : Graph sys :=
  let start := key sys.init
  go { states := #[ofKey start], parent := #[none], edges := #[], depth := 1 } (Std.HashMap.emptyWithCapacity.insert start 0) #[1] 0
where
  go (g : Graph sys) (seen : Std.HashMap κ Nat) (level : Array Nat) (i : Nat) : Graph sys :=
    if h : i < g.states.size then
      let s := g.states[i]
      let d := level.getD i 1
      let (g, seen, level, _) := actions.foldl (init := (g, seen, level, ([] : List Nat)))
        fun (g, seen, level, next) a =>
          match sys.step s a with
          | none => (g, seen, level, next)
          | some t =>
            let k := key t
            match seen[k]? with
            | some j =>
              if next.contains j then (g, seen, level, next)
              else ({ g with edges := g.edges.push (i, j) }, seen, level, j :: next)
            | none =>
              let j := g.states.size
              ({ g with
                  states := g.states.push (ofKey k), parent := g.parent.push (some (i, a))
                  edges := g.edges.push (i, j), depth := max g.depth (d + 1) },
                seen.insert k j, level.push (d + 1), j :: next)
      go g seen level (i + 1)
    else g

/-- The actions that lead to state `i`. -/
partial def Graph.path {sys : TransitionSystem} (g : Graph sys) (i : Nat) (acc : List sys.Action := []) :
    List sys.Action :=
  match g.parent[i]? with
  | some (some (j, a)) => g.path j (a :: acc)
  | _ => acc

end Hostping
