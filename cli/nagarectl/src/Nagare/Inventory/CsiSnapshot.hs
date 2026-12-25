-- | EP-299 M4: one application volume's Compute Engine snapshot as a scope of its own,
-- and the terminal scope that replaces it once it is pruned.
--
-- The scope holds one create-only VolumeSnapshot. What the capture must read from is
-- pinned in the reviewed object; what the controllers generate is recorded apart
-- ("Nagare.Inventory.CsiEvidence") and never enters the reviewed bytes.
module Nagare.Inventory.CsiSnapshot
  ( CsiSnapshotRequest (..)
  , SnapshotPins (..)
  , snapshotMember
  , compileCsiSnapshotScope
  , snapshotPins
  , SnapshotExpiry (..)
  , expiryText
  , parseExpiry
  , scopeExpiry
  , scopePruned
  , prunedSnapshotScope
  , csiOperationId
  , annotationsOf
  )
where

import Data.Aeson (Value (..), eitherDecodeStrict, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime, parseTimeM)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Render (pvcName)
import Nagare.Dsl.Types (VolumeStorage (GcePdStorage), mkServiceName)
import Nagare.Inventory.Components.CsiSnapshots (csiDriverName, csiSnapshotClassName)
import Nagare.Inventory.CsiEvidence (ClaimBinding, CsiTarget)
import Nagare.Inventory.CsiScopes (csiSnapshotScopeId, isVolumeSnapshot)
import Nagare.Inventory.CsiVolume (claimStorage, csiStorageClassId)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.Store (ScopeRevision (revisionDigest))
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data SnapshotExpiry = KeepUntilAsked | ExpiresAt !UTCTime
  deriving stock (Eq, Show)

data CsiSnapshotRequest = CsiSnapshotRequest
  { app :: !Text
  , volume :: !Text
  , namespace :: !Text
  , snapshotId :: !Text
  , expiry :: !SnapshotExpiry
  , sourceRevision :: !ScopeRevision
  , binding :: !ClaimBinding
  -- ^ The recorded binding of the claim, which its live one must still equal.
  , target :: !CsiTarget
  , location :: !SourceLocation
  }
  deriving stock (Eq, Show, Generic)

-- | What a capture may read from, as the reviewed object carries it.
data SnapshotPins = SnapshotPins
  { claim :: !ResourceId
  , claimUid :: !PhysicalIdentity
  , diskId :: !Text
  }
  deriving stock (Eq, Show, Generic)

snapshotMember :: ScopeDeclaration -> Maybe ManagedResource
snapshotMember scope = case [resource | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations, isVolumeSnapshot resource] of
  [single] -> Just single
  _ -> Nothing

-- | The operator's name for one snapshot or restore.
csiOperationId :: Text -> Text -> Either Text ()
csiOperationId what identity = do
  _ <- first ((what <> " ID is invalid: ") <>) (mkServiceName identity)
  unless (T.length identity <= 20) (Left (what <> " ID must contain at most 20 characters"))

compileCsiSnapshotScope ::
  CsiSnapshotRequest ->
  ScopeDeclaration ->
  Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileCsiSnapshotScope request sourceScope = do
  first invalid (csiOperationId "snapshot" snapshot)
  claim <- case [resource | bundle <- scopeBundles sourceScope, Managed resource <- bundle ^. #declarations, isClaim resource] of
    [single] -> Right single
    _ -> Left (invalid "a CSI snapshot needs one accepted claim of this volume")
  unless
    (claimStorage claim == Just GcePdStorage)
    (Left (invalid "this volume is not on a persistent disk of its own; use the default archive snapshot"))
  cluster <- case claim ^. #address of
    Kubernetes found _ _ _ _ -> Right found
    _ -> Left (invalid "the source claim has no Kubernetes address")
  owner <- first invalid (csiSnapshotScopeId namespace app volume snapshot)
  key <- first invalid (mkLogicalKey snapshot)
  role <- first invalid (mkName "snapshot")
  let name = "nagare-snap-" <> T.intercalate "-" [app, volume, snapshot]
      identity = mintResourceId owner key role
      native =
        object
          [ "apiVersion" .= ("snapshot.storage.k8s.io/v1" :: Text)
          , "kind" .= ("VolumeSnapshot" :: Text)
          , "metadata"
              .= object
                [ "name" .= name
                , "namespace" .= namespace
                , "annotations"
                    .= object
                      [ "nagare.dev/csi-snapshot-claim" .= resourceIdText (claim ^. #identity)
                      , "nagare.dev/csi-snapshot-claim-uid" .= (bound ^. #claimUid)
                      , "nagare.dev/csi-snapshot-disk-id" .= (bound ^. #diskId)
                      , "nagare.dev/csi-snapshot-expiry" .= expiryText (request ^. #expiry)
                      ]
                ]
          , "spec"
              .= object
                [ "volumeSnapshotClassName" .= csiSnapshotClassName
                , "source" .= object ["persistentVolumeClaimName" .= claimName]
                ]
          ]
  unless (T.length name <= 63) (Left (invalid "the snapshot's name would exceed 63 characters; choose a shorter ID"))
  canonical <- first invalid (canonicalValue native)
  (member, bytes) <-
    first (:| []) $
      bindKubernetesObject
        KubernetesInput
          { resourceId = identity
          , ownerScope = owner
          , clusterId = cluster
          , inputObject = native
          , objectDigest = contentDigest canonical
          , lifecyclePolicy = Retain
          , inputDataPolicy = Stateless
          , inputSensitivity = Private
          , sourceLocation = request ^. #location
          }
  let ordered = member & #dependencies .~ map OrderedAfter [claim ^. #identity, csiStorageClassId cluster]
      recorded =
        Map.fromList
          [ (field "id", snapshot)
          , (field "app", app)
          , (field "volume", volume)
          , (field "namespace", namespace)
          , (field "name", name)
          , (field "source.scope", scopeIdText (scopeId sourceScope))
          , (field "source.revision", digestText (revisionDigest (request ^. #sourceRevision)))
          , (field "source.claim", resourceIdText (claim ^. #identity))
          , (field "source.claim.uid", bound ^. #claimUid)
          , (field "source.disk", bound ^. #volumeHandle)
          , (field "source.disk.id", bound ^. #diskId)
          , (field "class", csiSnapshotClassName)
          , (field "driver", csiDriverName)
          , (field "region", request ^. #target . #region)
          , (field "expiry", expiryText (request ^. #expiry))
          ]
  scope <- mkScopeDeclaration owner [ResourceBundle [Managed ordered] [] [] [] [] []]
  pure (withScopeOverrides recorded (withScopeConfigDigest (contentDigest canonical) scope), Map.singleton identity (ordered, bytes))
  where
    app = request ^. #app
    volume = request ^. #volume
    namespace = request ^. #namespace
    snapshot = request ^. #snapshotId
    bound = request ^. #binding
    claimName = pvcName app volume
    invalid message = (inventoryError "invalid-csi-snapshot" message & #scopes .~ [scopeId sourceScope] & #sources .~ [request ^. #location]) :| []
    isClaim resource = case resource ^. #address of
      Kubernetes _ "" kind (Just found) name -> nameText kind == "persistentvolumeclaim" && nameText found == namespace && nameText name == claimName
      _ -> False

field :: Text -> Text
field = ("csi-snapshot." <>)

snapshotPins :: ByteString -> Either Text SnapshotPins
snapshotPins bytes = do
  annotations <- annotationsOf bytes
  let required key = maybe (Left ("the reviewed snapshot lacks " <> key)) Right (Map.lookup key annotations)
  SnapshotPins
    <$> (required "nagare.dev/csi-snapshot-claim" >>= mkResourceId)
    <*> (required "nagare.dev/csi-snapshot-claim-uid" >>= mkPhysicalIdentity)
    <*> required "nagare.dev/csi-snapshot-disk-id"

annotationsOf :: ByteString -> Either Text (Map Text Text)
annotationsOf bytes = do
  value <- first T.pack (eitherDecodeStrict bytes)
  case value of
    Object root
      | Just (Object metadata) <- KM.lookup "metadata" root
      , Just (Object annotations) <- KM.lookup "annotations" metadata ->
          Right (Map.fromList [(Key.toText key, text) | (key, String text) <- KM.toList annotations])
    _ -> Left "the reviewed object has no annotations"

expiryText :: SnapshotExpiry -> Text
expiryText = \case
  KeepUntilAsked -> "retain"
  ExpiresAt time -> T.pack (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" time)

parseExpiry :: Text -> Either Text SnapshotExpiry
parseExpiry = \case
  "retain" -> Right KeepUntilAsked
  text -> maybe (Left "an expiry must be UTC in YYYY-MM-DDTHH:MM:SSZ form") (Right . ExpiresAt) (parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" (T.unpack text))

scopeExpiry :: ScopeDeclaration -> Either Text SnapshotExpiry
scopeExpiry scope = maybe (Left ("snapshot " <> scopeIdText (scopeId scope) <> " records no expiry")) parseExpiry (Map.lookup (field "expiry") (scopeOverrides scope))

-- | Whether this is the terminal scope a prune leaves.
scopePruned :: ScopeDeclaration -> Bool
scopePruned scope = Map.lookup (field "state") (scopeOverrides scope) == Just "pruned"

-- | The scope that replaces a pruned snapshot's: no member, everything the snapshot's
-- scope recorded, and the identities whose removal the review proves. It stays
-- accepted, so the ID is never captured again.
prunedSnapshotScope :: ScopeDeclaration -> Map Text Text -> Either (NonEmpty InventoryError) ScopeDeclaration
prunedSnapshotScope scope removed =
  withScopeOverrides (Map.insert (field "state") "pruned" (Map.mapKeys (field . ("removed." <>)) removed <> scopeOverrides scope))
    <$> mkScopeDeclaration (scopeId scope) []
