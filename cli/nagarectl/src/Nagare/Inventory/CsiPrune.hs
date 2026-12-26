-- | EP-299 M4: removing an expired CSI snapshot. One review replaces the snapshot's scope
-- with its terminal record and deletes the exact accepted VolumeSnapshot; retirement and
-- collection reviews, which know nothing of expiry or restores, are refused.
module Nagare.Inventory.CsiPrune
  ( pruneChanges
  , decidePrune
  , snapshotScopesAdmit
  )
where

import Data.Foldable (for_)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapter (ObservationSet, observationMap)
import Nagare.Inventory.CsiEvidence (SnapshotRecord)
import Nagare.Inventory.CsiPin (pinField, pinHeld, pinsOf, releasedPinScope)
import Nagare.Inventory.CsiScopes (isCsiPinScope, isCsiRestoreScope, isCsiSnapshotScope, prunable)
import Nagare.Inventory.CsiSnapshot
import Nagare.Inventory.Plan.Lifecycle (lifecycleObservationDigest, validateLifecycleDecisions)
import Nagare.Inventory.Plan.Types (InventoryHistory (..), LifecycleDecisionKind (ApprovePrune), LifecycleDecisions, LifecycleProposal (..), PlanError)
import Nagare.Resource.Inventory
import Nagare.Resource.Types

-- | The changes that prune one snapshot. Expiry is judged first, so an early request
-- always reports it, then a pin, then every restore that still names the snapshot.
pruneChanges :: UTCTime -> InventoryHistory -> ScopeId -> Maybe SnapshotRecord -> Either Text (NonEmpty ScopeChange)
pruneChanges now history owner recorded = do
  (_, scope) <- maybe (Left ("no accepted CSI snapshot " <> label)) Right (Map.lookup owner (historyAccepted history))
  unless (isCsiSnapshotScope owner) (Left (label <> " is not a CSI snapshot"))
  let kept = [resource | (_, resource) <- Map.elems (historyRetained history), resource ^. #owner == owner, prunable resource]
  member <- case (snapshotMember scope, kept) of
    (Just found, _) -> Right found
    -- An earlier prune stopped after it was admitted.
    (Nothing, [found]) -> Right found
    _ -> Left ("CSI snapshot " <> label <> " is already pruned")
  expiry <- scopeExpiry scope
  case expiry of
    KeepUntilAsked -> Left ("CSI snapshot " <> label <> " was captured without an expiry and is kept")
    ExpiresAt time | now < time -> Left ("CSI snapshot " <> label <> " does not expire until " <> expiryText expiry)
    ExpiresAt _ -> Right ()
  when
    (any pinHeld (pinsOf owner (snd <$> Map.elems (historyAccepted history))))
    (Left ("CSI snapshot " <> label <> " is pinned for Forge; release it with storage unpin-snapshot first"))
  let named dependency = dependencyProducer dependency == member ^. #identity
      blocking =
        [ scopeIdText restore
        | (restore, (_, declaration)) <- Map.toAscList (historyAccepted history)
        , isCsiRestoreScope restore
        , any (any named . (^. #dependencies)) [resource | bundle <- scopeBundles declaration, Managed resource <- bundle ^. #declarations]
        ]
          <> [ scopeIdText (resource ^. #owner) <> " (retired, not collected)"
             | (_, resource) <- Map.elems (historyRetained history)
             , any named (resource ^. #dependencies)
             ]
  unless (null blocking) (Left ("CSI snapshot " <> label <> " is still used by " <> T.intercalate ", " blocking <> "; retire and collect them first"))
  if isNothing (snapshotMember scope)
    then Right (CollectRetained (member ^. #identity) :| [])
    else first (T.pack . show) $ (:| []) . ReplaceScope <$> prunedSnapshotScope scope removed
  where
    label = scopeIdText owner
    removed = case recorded of
      Nothing -> Map.empty
      Just found ->
        Map.fromList
          [ ("uid", found ^. #snapshot . #snapshotUid)
          , ("content.uid", found ^. #snapshot . #contentUid)
          , ("handle", found ^. #snapshot . #snapshotHandle)
          , ("google.id", found ^. #snapshot . #providerId)
          , ("created", found ^. #snapshot . #createdAt)
          ]

-- | Approve deleting exactly the snapshots these changes prune, as observed now.
decidePrune :: CompositionCandidate -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) LifecycleDecisions
decidePrune candidate history observations =
  validateLifecycleDecisions candidate history observations $
    [ LifecycleProposal resource ApprovePrune (lifecycleObservationDigest (inventoryBinding (candidateInventory candidate)) resource fact)
    | resource <- concatMap selected (NE.toList (candidateChanges candidate))
    , Just fact <- [Map.lookup resource (observationMap observations)]
    , not (Map.member resource desired)
    ]
  where
    desired = Map.fromList [(declarationId declaration, ()) | declaration <- inventoryDeclarations (candidateInventory candidate)]
    selected = \case
      CollectRetained resource -> [resource]
      ReplaceScope scope -> [resource ^. #identity | Just (_, accepted) <- [Map.lookup (scopeId scope) (historyAccepted history)], Just resource <- [snapshotMember accepted]]
      RetireScope _ _ -> []

-- | A captured snapshot and a restore are single events: their scopes are never changed
-- under the same ID, and a snapshot's leaves only through its prune, whose terminal record
-- then stays. A pin changes once, to its released record.
snapshotScopesAdmit :: Map ScopeId ScopeDeclaration -> [ScopeChange] -> Either Text ()
snapshotScopesAdmit accepted changes = for_ changes $ \case
  RetireScope owner _
    | isCsiSnapshotScope owner -> Left (scopeIdText owner <> " is a CSI snapshot; remove it with storage prune-snapshot --backend csi once it expired")
    | isCsiPinScope owner -> Left (scopeIdText owner <> " is a snapshot's pin; its record stays, and storage unpin-snapshot releases it")
  ReplaceScope scope
    | isCsiPinScope (scopeId scope)
    , Just before <- Map.lookup (scopeId scope) accepted
    , before /= scope ->
        unless (released before scope) (Left (scopeIdText (scopeId scope) <> " was already approved for snapshot " <> fromMaybe "" (pinField "snapshot" before) <> "; a snapshot has one approval for good, so publish a new snapshot"))
    | Just before <- Map.lookup (scopeId scope) accepted
    , before /= scope ->
        if isCsiSnapshotScope (scopeId scope)
          then unless (scopePruned scope && not (scopePruned before)) (Left (scopeIdText (scopeId scope) <> " was already captured" <> (if scopePruned before then " and pruned" else "") <> "; use a new snapshot ID"))
          else when (isCsiRestoreScope (scopeId scope)) (Left (scopeIdText (scopeId scope) <> " already exists; use a new restore ID"))
  _ -> Right ()
  where
    released before scope = case releasedPinScope (SourceLocation "" "") before of
      Right (expected, _) -> scopeOverrides expected == scopeOverrides scope && scopeConfigDigest expected == scopeConfigDigest scope
      Left _ -> False
