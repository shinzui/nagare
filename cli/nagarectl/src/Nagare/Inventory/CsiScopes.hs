-- | EP-299 M4: which scopes hold a disk snapshot or a scratch restore, and which of their
-- members ordinary lifecycle reviews must leave alone.
module Nagare.Inventory.CsiScopes
  ( csiSnapshotScopeId
  , csiRestoreScopeId
  , csiPinScopeId
  , isCsiSnapshotScope
  , isCsiRestoreScope
  , isCsiPinScope
  , isVolumeSnapshot
  , prunable
  , csiMember
  )
where

import Data.Generics.Labels ()
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Resource.Inventory (ManagedResource)
import Nagare.Resource.Types

snapshotPrefix, restorePrefix, pinPrefix :: Text
snapshotPrefix = "csi-snapshot-"
restorePrefix = "csi-restore-"
pinPrefix = "csi-pin-"

-- | Namespace, application, volume and operation ID. Each part may hold a dash, so equal
-- names can come from different parts; the scope's recorded fields tell them apart.
csiSnapshotScopeId, csiRestoreScopeId :: Text -> Text -> Text -> Text -> Either Text ScopeId
csiSnapshotScopeId = scopeNamed snapshotPrefix
csiRestoreScopeId = scopeNamed restorePrefix

scopeNamed :: Text -> Text -> Text -> Text -> Text -> Either Text ScopeId
scopeNamed prefix namespace app volume identity =
  mkScopeId Standalone (prefix <> T.intercalate "-" [namespace, app, volume, identity])

-- | The namespace and Kubernetes name of the pinned snapshot, which Kotei knows it by.
csiPinScopeId :: Text -> Text -> Either Text ScopeId
csiPinScopeId namespace name = mkScopeId Standalone (pinPrefix <> namespace <> "-" <> name)

isCsiSnapshotScope, isCsiRestoreScope, isCsiPinScope :: ScopeId -> Bool
isCsiSnapshotScope = startsWith snapshotPrefix
isCsiRestoreScope = startsWith restorePrefix
isCsiPinScope = startsWith pinPrefix

startsWith :: Text -> ScopeId -> Bool
startsWith prefix scope = scopeKind scope == Standalone && prefix `T.isPrefixOf` nameText (scopeName scope)

isVolumeSnapshot :: ManagedResource -> Bool
isVolumeSnapshot resource = case resource ^. #address of
  Kubernetes _ "snapshot.storage.k8s.io" kind (Just _) _ -> nameText kind == "volumesnapshot"
  _ -> False

-- | A member of a snapshot's or restore's scope, by its identity alone.
csiMember :: ResourceId -> Bool
csiMember resource = any (`T.isPrefixOf` resourceIdText resource) ["standalone:" <> snapshotPrefix, "standalone:" <> restorePrefix]

-- | Deleting this member deletes a Google snapshot, so only a reviewed prune may.
prunable :: ManagedResource -> Bool
prunable resource = isVolumeSnapshot resource && isCsiSnapshotScope (resource ^. #owner)
