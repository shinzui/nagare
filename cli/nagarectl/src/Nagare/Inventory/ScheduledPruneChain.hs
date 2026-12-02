-- | Retention over chained scheduled runs (EP-288, MasterPlan 40). A run that
-- a kept run depends on is kept; a run an accepted restore names keeps every
-- run it depends on; a whole chain past policy is pruned in one review with
-- each base's prune ordered after its dependants' prunes, newest first.
module Nagare.Inventory.ScheduledPruneChain
  ( runChainBases
  , chainPastPolicy
  , orderChainPrunes
  )
where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.BackupChain (chainAncestors)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective)
import Nagare.Inventory.BackupRetention (RetentionPolicy, RetentionSplit (..), splitChainsByRetention)
import Nagare.Resource.Inventory
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types

-- | Each run scope among @runs@ (one schedule's receipt scopes) mapped to its
-- base's scope, matched by the base's run id. A base that is not among them
-- adds no edge.
runChainBases :: [ScopeDeclaration] -> Map ScopeId ScopeId
runChainBases runs =
  Map.fromList
    [ (scopeId scope, baseScope)
    | scope <- runs
    , Just baseRun <- [Map.lookup "scheduled.backup.chain.base" (scopeOverrides scope)]
    , Just baseScope <- [Map.lookup baseRun byRun]
    ]
  where
    byRun = Map.fromList [(run, scopeId scope) | scope <- runs, Just run <- [Map.lookup "scheduled.backup.id" (scopeOverrides scope)]]

-- | The runs the policy places past policy, oldest first. A run a kept run
-- depends on is kept, and so is every run that a @protected@ run (by scope id
-- text, one an accepted restore names) depends on.
chainPastPolicy ::
  RetentionPolicy ->
  RecoveryPointObjective ->
  UTCTime ->
  Set Text ->
  [ScopeDeclaration] ->
  [(ScopeId, UTCTime)] ->
  Either Text [ScopeId]
chainPastPolicy policy objective now protected runs points = do
  let bases = runChainBases runs
      held = chainAncestors bases (Set.fromList [scopeId scope | scope <- runs, Set.member (scopeIdText (scopeId scope)) protected])
  split <- splitChainsByRetention policy objective now bases points
  pure (filter (`Set.notMember` held) (pastPolicy split))

-- | Order the prune of each base after the prunes of its dependants in the
-- same review. @compiled@ pairs each pruned run's scope id with its compiled
-- prune scope and native evidence; @runs@ are the schedule's receipt scopes.
-- A stopped prune therefore never leaves a remaining run without its base.
orderChainPrunes ::
  [ScopeDeclaration] ->
  [(ScopeId, (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString)))] ->
  Either Text [(ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))]
orderChainPrunes runs compiled = traverse order compiled
  where
    bases = runChainBases runs
    pruneJob (pruneScope, _) = case [member | bundle <- scopeBundles pruneScope, Managed member <- declarations bundle] of
      [member] -> Right (member ^. #identity)
      _ -> Left "a scheduled prune scope lacks one Job"
    order (backup, pruned@(pruneScope, native)) = do
      after <- traverse pruneJob [other | (dependant, other) <- compiled, Map.lookup dependant bases == Just backup]
      if null after
        then Right pruned
        else do
          job <- pruneJob pruned
          let extend member
                | member ^. #identity == job = member & #dependencies %~ (\existing -> sort (existing <> map OrderedAfter after))
                | otherwise = member
              bundles =
                [ bundle & #declarations %~ map (\case Managed member -> Managed (extend member); other -> other)
                | bundle <- scopeBundles pruneScope
                ]
          rebuilt <- first (const "a scheduled prune scope could not be reordered") (mkScopeDeclaration (scopeId pruneScope) bundles)
          let scope = maybe id withScopeConfigDigest (scopeConfigDigest pruneScope) (withScopeOverrides (scopeOverrides pruneScope) rebuilt)
          pure (scope, Map.adjust (first extend) job native)
