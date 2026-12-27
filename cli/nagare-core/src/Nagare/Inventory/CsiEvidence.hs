-- | EP-299 M4: what proves that a claim, its volume, its Compute Engine disk and a
-- snapshot of it belong together. Every judgement is pure over captured JSON; the
-- adapter reads, compares with what was recorded, and records.
module Nagare.Inventory.CsiEvidence
  ( csiDriverName
  , csiStorageClassName
  , csiSnapshotClassName
  , csiDeletingSnapshotClassName
  , CsiTarget (..)
  , Trouble (..)
  , troubleText
  , ClaimBinding (..)
  , SnapshotBinding (..)
  , SnapshotRecord (..)
  , RestoreRecord (..)
  , bindClaim
  , claimVolumeName
  , Purpose (..)
  , bindSnapshot
  , snapshotContentName
  , sameSnapshotClass
  , provisionedName
  , restoredFrom
  , quantityBytes
  , wholeGibibytes
  )
where

import Data.Aeson hiding ((.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.Char (isDigit)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Read qualified as TR
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (storageClassName)
import Nagare.Dsl.Types (VolumeStorage (GcePdStorage))

csiDriverName, csiStorageClassName :: Text
csiDriverName = "pd.csi.storage.gke.io"
csiStorageClassName = storageClassName GcePdStorage

-- | The class every new snapshot is taken with: Google's copy outlives its Kubernetes
-- objects, and only a prune removes it.
csiSnapshotClassName :: Text
csiSnapshotClassName = "nagare-pd-snapshot-retain"

-- | The class whose copies go with their object. v0.35.1 took its snapshots with it.
csiDeletingSnapshotClassName :: Text
csiDeletingSnapshotClassName = "nagare-pd-snapshot"

-- | Where the context's disks and snapshots live, and the prefix of their names.
data CsiTarget = CsiTarget
  { project :: !Text
  , zone :: !Text
  , region :: !Text
  , prefix :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | A binding that is not there yet, or one that can never be accepted.
data Trouble = Waiting !Text | Refused !Text
  deriving stock (Eq, Show)

troubleText :: Trouble -> Text
troubleText = \case
  Waiting reason -> reason
  Refused reason -> reason

-- | One claim on its own disk.
data ClaimBinding = ClaimBinding
  { claimName :: !Text
  , claimUid :: !Text
  , volumeName :: !Text
  , volumeUid :: !Text
  , volumeHandle :: !Text
  , diskName :: !Text
  , diskId :: !Text
  , capacityBytes :: !Integer
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

data SnapshotBinding = SnapshotBinding
  { snapshotUid :: !Text
  , contentName :: !Text
  , contentUid :: !Text
  , snapshotHandle :: !Text
  , providerName :: !Text
  , providerId :: !Text
  , createdAt :: !Text
  , restoreBytes :: !Integer
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

-- | A captured snapshot and the disk it was taken from.
data SnapshotRecord = SnapshotRecord
  { source :: !ClaimBinding
  , snapshot :: !SnapshotBinding
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

-- | A verified scratch restore. The probe is the SHA-256 of the drill's fixed file.
data RestoreRecord = RestoreRecord
  { scratch :: !ClaimBinding
  , snapshotId :: !Text
  , probeSha256 :: !(Maybe Text)
  }
  deriving stock (Eq, Show, Generic)
  deriving anyclass (FromJSON, ToJSON)

-- | The name the sidecars give a disk, its volume or a Google snapshot: the context's
-- prefix and the Kubernetes object's UID.
provisionedName :: CsiTarget -> Text -> Text
provisionedName target uid = target ^. #prefix <> "-" <> uid

-- | The volume a live claim is bound to.
claimVolumeName :: Value -> Either Trouble Text
claimVolumeName = judged "claim" $ \root -> do
  phase <- section "status" root >>= (.:? "phase")
  name <- section "spec" root >>= (.:? "volumeName")
  pure $ do
    live "claim" root
    case (phase, name) of
      (Just ("Bound" :: Text), Just found) | not (T.null found) -> Right found
      _ -> Left (Waiting "the claim is not bound to a volume yet")

-- | The claim, its volume and its disk, each naming the next and nothing else.
bindClaim :: CsiTarget -> (Text, Text) -> Value -> Value -> Value -> Either Trouble ClaimBinding
bindClaim target (namespace, name) claim volume disk = do
  volumeName <- claimVolumeName claim
  claimUid <- judged "claim" (\root -> Right <$> uidOf root) claim
  judged' "claim" claim $ \root -> do
    spec <- section "spec" root
    mode <- spec .:? "volumeMode" .!= ("Filesystem" :: Text)
    className <- spec .:? "storageClassName"
    pure $ do
      require (className == Just csiStorageClassName) ("the claim is not of the " <> csiStorageClassName <> " class")
      require (mode == "Filesystem") "the claim is not a filesystem volume"
  (volumeUid, handle, capacityBytes) <- judged' "volume" volume $ \root -> do
    uid <- uidOf root
    found <- section "metadata" root >>= (.: "name")
    spec <- section "spec" root
    csi <- section "csi" spec
    driver <- csi .:? "driver" .!= ("" :: Text)
    handle <- csi .:? "volumeHandle" .!= ("" :: Text)
    reference <- section "claimRef" spec
    holder <- (,,) <$> reference .:? "namespace" <*> reference .:? "name" <*> reference .:? "uid"
    className <- spec .:? "storageClassName"
    capacity <- section "capacity" spec >>= (.:? "storage")
    pure $ do
      live "volume" root
      require (found == volumeName) "the volume read is not the one the claim names"
      require (holder == (Just namespace, Just name, Just claimUid)) "the volume is held by another claim"
      require (driver == csiDriverName) "the volume was not made by the persistent disk driver"
      require (className == Just csiStorageClassName) "the volume is of another storage class"
      bytes <- maybe (Left (Refused "the volume's capacity is unknown")) Right (capacity >>= quantityBytes)
      Right (uid, handle, bytes)
  diskName <-
    maybe (Left (Refused "the volume's disk is outside this context's project and zone")) Right $
      T.stripPrefix ("projects/" <> target ^. #project <> "/zones/" <> target ^. #zone <> "/disks/") handle
  require (diskName == provisionedName target claimUid) "the disk is not the one provisioned for this claim"
  diskId <- judged' "disk" disk $ \root -> do
    found <- root .: "name"
    identity <- root .: "id"
    link <- root .: "selfLink"
    pure $ do
      require (found == diskName && ("/" <> handle) `T.isSuffixOf` link) "the disk read is not the volume's"
      numeric "disk" identity
  Right ClaimBinding {claimName = name, claimUid, volumeName, volumeUid, volumeHandle = handle, diskName, diskId, capacityBytes}

-- | The content object a live, ready snapshot is bound to.
snapshotContentName :: Value -> Either Trouble Text
snapshotContentName = judged "snapshot" $ \root -> do
  status <- section "status" root
  content <- status .:? "boundVolumeSnapshotContentName"
  ready <- status .:? "readyToUse" .!= False
  problem <- status .:? "error"
  pure $ do
    live "snapshot" root
    case (problem :: Maybe Value, content) of
      (Just _, _) -> Left (Waiting "the snapshot controller reports an error")
      (_, Just name) | ready && not (T.null name) -> Right name
      _ -> Left (Waiting "the snapshot is not ready to use yet")

-- | Whether a copy must still be protected, or a prune may already have begun to release it.
data Purpose = Keeping | Removing
  deriving stock (Eq, Show)

-- | The snapshot, its content object and Google's snapshot of the reviewed disk.
bindSnapshot :: Purpose -> CsiTarget -> (Text, Text) -> ClaimBinding -> Value -> Value -> Value -> Either Trouble SnapshotBinding
bindSnapshot purpose target (namespace, name) bound snapshot content provider = do
  contentName <- snapshotContentName snapshot
  (snapshotUid, createdAt, snapshotClass) <- judged' "snapshot" snapshot $ \root -> do
    uid <- uidOf root
    spec <- section "spec" root
    className <- spec .:? "volumeSnapshotClassName"
    claim <- section "source" spec >>= (.:? "persistentVolumeClaimName")
    created <- section "status" root >>= (.:? "creationTime")
    pure $ do
      class' <- maybe (Left (Refused "the snapshot is of another class")) Right (className >>= \found -> found <$ lookup found policies)
      require (claim == Just (bound ^. #claimName)) "the snapshot names another claim"
      (uid,,class') <$> maybe (Left (Waiting "the snapshot has no creation time yet")) Right created
  (contentUid, handle, restoreBytes) <- judged' "snapshot content" content $ \root -> do
    uid <- uidOf root
    found <- section "metadata" root >>= (.: "name")
    spec <- section "spec" root
    reference <- section "volumeSnapshotRef" spec
    holder <- (,,) <$> reference .:? "namespace" <*> reference .:? "name" <*> reference .:? "uid"
    driver <- spec .:? "driver"
    deletion <- spec .:? "deletionPolicy"
    className <- spec .:? "volumeSnapshotClassName"
    origin <- section "source" spec >>= (.:? "volumeHandle")
    status <- section "status" root
    ready <- status .:? "readyToUse" .!= False
    problem <- status .:? "error"
    handle <- status .:? "snapshotHandle"
    size <- status .:? "restoreSize"
    pure $ do
      when (purpose == Keeping) (live "snapshot content" root)
      require (found == contentName) "the content read is not the one the snapshot names"
      require (holder == (Just namespace, Just name, Just snapshotUid)) "the content belongs to another snapshot"
      require (driver == Just csiDriverName && className == Just snapshotClass) "the content was not made by the reviewed snapshot class"
      when (purpose == Keeping) (require (deletion == lookup snapshotClass policies) "the content's deletion policy is not its class's")
      require (origin == Just (bound ^. #volumeHandle)) "the content was taken from another disk"
      when (not ready || isJust (problem :: Maybe Value)) (Left (Waiting "the snapshot content is not ready yet"))
      identity <- maybe (Left (Waiting "the snapshot content has no handle yet")) Right handle
      bytes <- maybe (Left (Waiting "the snapshot's restore size is unknown")) Right size
      require (bytes > 0) "the snapshot's restore size is zero"
      Right (uid, identity, bytes)
  providerName <-
    maybe (Left (Refused "the snapshot's handle is outside this context's project")) Right $
      T.stripPrefix ("projects/" <> target ^. #project <> "/global/snapshots/") handle
  require (providerName == provisionedName target snapshotUid) "Google's snapshot is not the one made for this snapshot"
  providerId <- judged' "Google snapshot" provider $ \root -> do
    found <- root .: "name"
    identity <- root .: "id"
    link <- root .: "selfLink"
    origin <- root .:? "sourceDiskId"
    locations <- root .:? "storageLocations" .!= []
    state <- root .:? "status"
    pure $ do
      require (found == providerName && ("/" <> handle) `T.isSuffixOf` link) "the Google snapshot read is not the content's"
      require (origin == Just (bound ^. #diskId)) "Google took the snapshot from another disk"
      require (locations == [target ^. #region]) ("Google does not store the snapshot in " <> target ^. #region <> " alone")
      unless (state == Just ("READY" :: Text)) (Left (Waiting "Google has not finished the snapshot"))
      numeric "snapshot" identity
  Right SnapshotBinding {snapshotUid, contentName, contentUid, snapshotHandle = handle, providerName, providerId, createdAt, restoreBytes}

-- | The live snapshot class still keeps Google's copy and stores it in the region.
sameSnapshotClass :: CsiTarget -> Value -> Either Text ()
sameSnapshotClass target value = first troubleText $ judged' "snapshot class" value $ \root -> do
  driver <- root .:? "driver"
  deletion <- root .:? "deletionPolicy"
  location <- section "parameters" root >>= (.:? "storage-locations")
  pure $
    require
      (driver == Just csiDriverName && deletion == lookup csiSnapshotClassName policies && location == Just (target ^. #region))
      ("the live " <> csiSnapshotClassName <> " class differs from the reviewed one; run platform bootstrap to review it")

-- | The classes a snapshot may be of, and the deletion policy each gives its content.
policies :: [(Text, Text)]
policies = [(csiSnapshotClassName, "Retain"), (csiDeletingSnapshotClassName, "Delete")]

-- | Google's identity of the snapshot a disk was made from.
restoredFrom :: Value -> Either Text (Maybe Text)
restoredFrom value = first troubleText (judged' "disk" value (fmap Right . (.:? "sourceSnapshotId")))

-- | The bytes of a whole Kubernetes quantity; 'Nothing' for a fraction or unknown unit.
quantityBytes :: Text -> Maybe Integer
quantityBytes text = case TR.decimal text of
  Right (count, unit) -> (count *) <$> lookup unit units
  Left _ -> Nothing
  where
    units = ("", 1) : [(name <> "i", 1024 ^ power) | (name, power) <- zip ["K", "M", "G", "T", "P"] [1 :: Int ..]] <> [(name, 1000 ^ power) | (name, power) <- zip ["k", "M", "G", "T", "P"] [1 :: Int ..]]

-- | The smallest whole-GiB request that holds these bytes.
wholeGibibytes :: Integer -> Text
wholeGibibytes bytes = T.pack (show ((bytes + gibibyte - 1) `div` gibibyte)) <> "Gi"
  where
    gibibyte = 1024 * 1024 * 1024

judged :: Text -> (Object -> Parser (Either Trouble a)) -> Value -> Either Trouble a
judged what parser value = either (Left . Refused . (("the " <> what <> " did not decode: ") <>) . T.pack) id (parseEither (withObject (T.unpack what) parser) value)

judged' :: Text -> Value -> (Object -> Parser (Either Trouble a)) -> Either Trouble a
judged' what value parser = judged what parser value

require :: Bool -> Text -> Either Trouble ()
require holds reason = unless holds (Left (Refused reason))

live :: Text -> Object -> Either Trouble ()
live what root = case KM.lookup "metadata" root of
  Just (Object metadata) | KM.lookup "deletionTimestamp" metadata `elem` [Nothing, Just Null] -> Right ()
  _ -> Left (Refused ("the " <> what <> " is being deleted"))

uidOf :: Object -> Parser Text
uidOf root = section "metadata" root >>= (.: "uid")

section :: Key -> Object -> Parser Object
section key root = root .:? key .!= KM.empty

numeric :: Text -> Text -> Either Trouble Text
numeric what identity
  | not (T.null identity) && T.all isDigit identity = Right identity
  | otherwise = Left (Refused ("Google's " <> what <> " has no numeric identity"))
