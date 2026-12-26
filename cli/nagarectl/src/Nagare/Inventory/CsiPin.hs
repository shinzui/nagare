-- | EP-300 M2: one snapshot kept for Kotei's Forge, which restores build disks from it.
--
-- A pin is a scope of its own whose one ConfigMap says what the operator approved. It is
-- never changed, only released, and the released record stays: a request that Kotei closes
-- late must still be answered with the approval it was made under.
module Nagare.Inventory.CsiPin
  ( CsiPinRequest (..)
  , PinDependents (..)
  , compileCsiPinScope
  , releasedPinScope
  , pinField
  , pinHeld
  , pinsOf
  , pinBlockers
  )
where

import Data.Aeson (FromJSON, Object, Value (..), eitherDecodeStrict, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Components.CsiSnapshots (csiDriverName, csiSnapshotClassName, csiStorageClassName)
import Nagare.Inventory.CsiCloudAccess (csiNamespace)
import Nagare.Inventory.CsiEvidence (SnapshotRecord, quantityBytes)
import Nagare.Inventory.CsiScopes (csiPinScopeId, isCsiPinScope)
import Nagare.Inventory.CsiSnapshot (SnapshotExpiry (..), expiryText, snapshotMember)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data CsiPinRequest = CsiPinRequest
  { receipt :: !ByteString
  -- ^ Kotei's receipt, byte for byte: its digest is the approval.
  , quantum :: !Text
  , record :: !SnapshotRecord
  , now :: !UTCTime
  , location :: !SourceLocation
  }
  deriving stock (Eq, Show, Generic)

-- | The part of Kotei's receipt that Nagare can check against its own records.
data Receipt = Receipt
  { namespace :: !Text
  , snapshot :: !Text
  , uid :: !Text
  , content :: !Text
  , contentUid :: !Text
  , driver :: !Text
  , storageClass :: !Text
  , snapshotClass :: !Text
  , origin :: !Text
  , backing :: !Text
  , restoreBytes :: !Integer
  , manifest :: !Text
  , expiresAt :: !UTCTime
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON)

-- | What may still hold a disk made from the snapshot. 'Nothing' is a list that could not
-- be read.
data PinDependents = PinDependents
  { claims :: !(Maybe ByteString)
  , requests :: !(Maybe ByteString)
  , disks :: !(Maybe ByteString)
  }
  deriving stock (Eq, Show, Generic)

type Members = Map ResourceId (ManagedResource, ByteString)

compileCsiPinScope :: CsiPinRequest -> ScopeDeclaration -> Either (NonEmpty InventoryError) (ScopeDeclaration, Members)
compileCsiPinScope request snapshotScope = do
  source <- maybe (refuse "the snapshot is not accepted, or was pruned") Right (snapshotMember snapshotScope)
  cluster <- case source ^. #address of
    Kubernetes found _ _ _ _ -> Right found
    _ -> refuse "the snapshot has no Kubernetes address"
  given :: Receipt <- first (invalid . ("the receipt did not decode: " <>) . T.pack) (eitherDecodeStrict (request ^. #receipt))
  namespace <- recorded "namespace"
  name <- recorded "name"
  let bound = request ^. #record . #snapshot
      differing =
        [ what
        | (what, agrees) <-
            [ ("namespace", given ^. #namespace == namespace)
            , ("snapshot", given ^. #snapshot == name)
            , ("uid", given ^. #uid == bound ^. #snapshotUid)
            , ("content", given ^. #content == bound ^. #contentName)
            , ("contentUid", given ^. #contentUid == bound ^. #contentUid)
            , ("driver", given ^. #driver == csiDriverName)
            , ("storageClass", given ^. #storageClass == csiStorageClassName)
            , ("snapshotClass", Map.lookup "csi-snapshot.class" (scopeOverrides snapshotScope) == Just (given ^. #snapshotClass))
            , ("origin", given ^. #origin == sha256 (request ^. #record . #source . #volumeHandle))
            , ("backing", given ^. #backing == sha256 (bound ^. #snapshotHandle))
            , ("restoreBytes", given ^. #restoreBytes == bound ^. #restoreBytes)
            ]
        , not agrees
        ]
  unless (null differing) (refuse ("the receipt is not for this snapshot; these fields differ from its evidence: " <> T.intercalate ", " differing))
  unless (given ^. #snapshotClass == csiSnapshotClassName) (refuse ("only a snapshot of the " <> csiSnapshotClassName <> " class can be pinned; capture a new one"))
  unless (given ^. #expiresAt > request ^. #now) (refuse "the receipt has expired; publish a new snapshot")
  _ <- first invalid (mkContentDigest (given ^. #manifest))
  step <- case quantityBytes (request ^. #quantum) of
    Just bytes | bytes > 0, bytes `mod` gibibyte == 0 -> Right bytes
    _ -> refuse "--quantum must be a whole number of GiB, such as 10Gi, because Google rounds any other size"
  owner <- first invalid (csiPinScopeId namespace name)
  pinScope owner cluster [source ^. #identity] (request ^. #location) $
    Map.fromList
      [ ("namespace", namespace)
      , ("snapshot", name)
      , ("snapshot.scope", scopeIdText (scopeId snapshotScope))
      , ("snapshot.uid", bound ^. #snapshotUid)
      , ("snapshot.handle", bound ^. #snapshotHandle)
      , ("snapshot.google.id", bound ^. #providerId)
      , ("source.disk", request ^. #record . #source . #volumeHandle)
      , ("approval", digestText (contentDigest (request ^. #receipt)))
      , ("manifest", given ^. #manifest)
      , ("quantum", T.pack (show step))
      , ("expires", expiryText (ExpiresAt (given ^. #expiresAt)))
      , ("state", "pinned")
      ]
  where
    gibibyte = 1073741824 :: Integer
    sha256 = digestText . contentDigest . TE.encodeUtf8
    refuse :: Text -> Either (NonEmpty InventoryError) a
    refuse reason = Left (invalid reason)
    invalid message = (inventoryError "invalid-csi-pin" message & #scopes .~ [scopeId snapshotScope] & #sources .~ [request ^. #location]) :| []
    recorded name = maybe (refuse ("the snapshot's scope lacks its " <> name)) Right (Map.lookup ("csi-snapshot." <> name) (scopeOverrides snapshotScope))

-- | The record a released pin leaves. It no longer needs the snapshot, so a prune may follow.
releasedPinScope :: SourceLocation -> ScopeDeclaration -> Either (NonEmpty InventoryError) (ScopeDeclaration, Members)
releasedPinScope location scope = do
  unless (pinHeld scope) (Left (invalid (scopeIdText (scopeId scope) <> " is already unpinned")))
  cluster <- case [found | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations, Kubernetes found _ _ _ _ <- [resource ^. #address]] of
    [single] -> Right single
    _ -> Left (invalid "the pin has no single record object")
  pinScope (scopeId scope) cluster [] location (Map.insert "state" "unpinned" (pinFields scope))
  where
    invalid message = (inventoryError "invalid-csi-pin" message & #scopes .~ [scopeId scope]) :| []

pinScope :: ScopeId -> ResourceId -> [ResourceId] -> SourceLocation -> Map Text Text -> Either (NonEmpty InventoryError) (ScopeDeclaration, Members)
pinScope owner cluster needed location fields = do
  key <- first invalid (mkLogicalKey "pin")
  role <- first invalid (mkName "record")
  let native =
        object
          [ "apiVersion" .= ("v1" :: Text)
          , "kind" .= ("ConfigMap" :: Text)
          , "metadata"
              .= object
                [ "name" .= ("nagare-pin-" <> T.take 40 (digestText (contentDigest (TE.encodeUtf8 (scopeIdText owner)))))
                , "namespace" .= csiNamespace
                , "labels" .= object ["nagare.dev/csi-pin" .= ("true" :: Text)]
                ]
          , "data" .= Object (KM.fromList [(Key.fromText name, String value) | (name, value) <- Map.toList fields])
          ]
  canonical <- first invalid (canonicalValue native)
  (member, bytes) <-
    first (:| []) $
      bindKubernetesObject
        KubernetesInput
          { resourceId = mintResourceId owner key role
          , ownerScope = owner
          , clusterId = cluster
          , inputObject = native
          , objectDigest = contentDigest canonical
          , lifecyclePolicy = Retain
          , inputDataPolicy = Stateless
          , inputSensitivity = Private
          , sourceLocation = location
          }
  let ordered = member & #dependencies .~ map OrderedAfter needed
  scope <- mkScopeDeclaration owner [ResourceBundle [Managed ordered] [] [] [] [] []]
  pure (withScopeOverrides (Map.mapKeys (prefix <>) fields) (withScopeConfigDigest (contentDigest canonical) scope), Map.singleton (ordered ^. #identity) (ordered, bytes))
  where
    invalid message = (inventoryError "invalid-csi-pin" message & #scopes .~ [owner]) :| []

prefix :: Text
prefix = "csi-pin."

pinFields :: ScopeDeclaration -> Map Text Text
pinFields scope = Map.fromList [(name, value) | (key, value) <- Map.toList (scopeOverrides scope), Just name <- [T.stripPrefix prefix key]]

pinField :: Text -> ScopeDeclaration -> Maybe Text
pinField name = Map.lookup (prefix <> name) . scopeOverrides

-- | Whether the pin still keeps its snapshot. Its expiry does not end it, because a build
-- may still hold a disk.
pinHeld :: ScopeDeclaration -> Bool
pinHeld scope = pinField "state" scope == Just "pinned"

-- | The pins, held or released, of one snapshot's scope.
pinsOf :: ScopeId -> [ScopeDeclaration] -> [ScopeDeclaration]
pinsOf snapshot scopes = [scope | scope <- scopes, isCsiPinScope (scopeId scope), pinField "snapshot.scope" scope == Just (scopeIdText snapshot)]

-- | Everything that may still hold a disk made from the pinned snapshot. A list that could
-- not be read blocks too.
pinBlockers :: ScopeDeclaration -> PinDependents -> [Text]
pinBlockers scope found =
  concat
    [ listed "claims" (found ^. #claims) $ \item -> do
        spec <- item .: "spec"
        sources <- traverse (\key -> spec .:? key >>= maybe (pure Nothing) (.:? "name")) ["dataSource", "dataSourceRef"]
        named "claim" item (any (\source -> isJust source && source == pinField "snapshot" scope) sources)
    , listed "Kotei's requests" (found ^. #requests) $ \item -> do
        spec <- item .: "spec"
        source <- spec .:? "source"
        status <- item .:? "status"
        deleted <- maybe (pure Nothing) (.:? "deleted") status
        named "unfinished request" item (isJust source && source == pinField "snapshot" scope && deleted /= Just True)
    , listed "Google disks" (found ^. #disks) $ \item -> do
        origin <- item .:? "sourceSnapshotId"
        name <- item .: "name"
        pure ["disk " <> name | isJust origin, origin == pinField "snapshot.google.id" scope]
    ]
  where
    named :: Text -> Object -> Bool -> Parser [Text]
    named what item matches = do
      metadata <- item .: "metadata"
      name <- metadata .: "name"
      pure [what <> " " <> name | matches]
    listed :: Text -> Maybe ByteString -> (Object -> Parser [Text]) -> [Text]
    listed what body judge = case body of
      Nothing -> [what <> " could not be listed"]
      Just bytes -> either (const [what <> " could not be read"]) id $ do
        value <- eitherDecodeStrict bytes
        items <- parseEither itemsOf value
        concat <$> traverse (parseEither (withObject "item" judge)) items
    itemsOf :: Value -> Parser [Value]
    itemsOf = \case
      Object root -> root .: "items"
      _ -> fail "not a list"
