-- | EP-299 M2: the health of the disk snapshot capability, and what still depends on it.
-- Pure over captured reads; the CLI runs the reads.
module Nagare.Ops.CsiSnapshots
  ( CsiState (..)
  , CsiCheck (..)
  , CsiStatus (..)
  , CsiObservation (..)
  , CsiExpectation (..)
  , assessCsi
  , csiProbe
  , renderCsiStatus
  , CsiDependents (..)
  , csiDependents
  , csiOrphans
  , renderCsiOrphans
  )
where

import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.Either (fromRight)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapters.KubernetesReadiness (daemonSetReady, deploymentAvailable)
import Nagare.Inventory.Components.CsiSnapshots (csiDeletingSnapshotClassName, csiDriverName, csiSnapshotClassName, csiStorageClassName, servesSnapshotApis)
import Nagare.Ops.Probe (Probe (..), ProbeStatus (..))

data CsiState
  = -- | Not requested and not installed.
    CsiDisabled
  | -- | Requested; its bootstrap stages have not converged.
    CsiPending
  | CsiReady
  | CsiDegraded
  | -- | Not requested any more. The driver stays for the disks it made, but no new use is planned.
    CsiInstalledUnused
  deriving stock (Eq, Show, Generic)

data CsiCheck = CsiCheck
  { subject :: !Text
  , failure :: !(Maybe Text)
  }
  deriving stock (Eq, Show, Generic)

data CsiStatus = CsiStatus
  { state :: !CsiState
  , checks :: ![CsiCheck]
  }
  deriving stock (Eq, Show, Generic)

data CsiExpectation = CsiExpectation
  { region :: !Text
  , zone :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | One captured JSON read each; 'Nothing' is a read that failed.
data CsiObservation = CsiObservation
  { discovery :: !(Maybe ByteString)
  , controller :: !(Maybe ByteString)
  , snapshotController :: !(Maybe ByteString)
  , nodePlugin :: !(Maybe ByteString)
  , csiNodes :: !(Maybe ByteString)
  , nodes :: !(Maybe ByteString)
  , storageClass :: !(Maybe ByteString)
  , snapshotClass :: !(Maybe ByteString)
  , deletingSnapshotClass :: !(Maybe ByteString)
  }
  deriving stock (Eq, Show, Generic)

-- | The observation is taken only once the platform scope is accepted, so a context that
-- never opted in, or has not reached that stage, probes nothing.
assessCsi :: Bool -> CsiExpectation -> Maybe CsiObservation -> CsiStatus
assessCsi requested expected = \case
  Nothing -> CsiStatus (if requested then CsiPending else CsiDisabled) []
  Just observed ->
    let results = grade expected observed
        healthy = all (isNothing . (^. #failure)) results
     in CsiStatus (if not healthy then CsiDegraded else if requested then CsiReady else CsiInstalledUnused) results

grade :: CsiExpectation -> CsiObservation -> [CsiCheck]
grade expected observed =
  [ check "snapshot API" (observed ^. #discovery) (\bytes -> require (servesSnapshotApis bytes) "snapshot.storage.k8s.io/v1 does not serve all three kinds")
  , check "disk controller" (observed ^. #controller) (ready deploymentAvailable "the pd-controller Deployment is not available at its current generation")
  , check "snapshot controller" (observed ^. #snapshotController) (ready deploymentAvailable "the snapshot-controller Deployment is not available at its current generation")
  , check "node plugin" (observed ^. #nodePlugin) (ready daemonSetReady "the pd-node DaemonSet is not updated and available on every node it selects")
  , check "driver registration" (observed ^. #csiNodes) registered
  , check "node zone" (observed ^. #nodes) inZone
  , check ("storage class " <> csiStorageClassName) (observed ^. #storageClass) storage
  , check ("snapshot class " <> csiSnapshotClassName) (observed ^. #snapshotClass) (snapshot "Retain")
  , check ("snapshot class " <> csiDeletingSnapshotClassName) (observed ^. #deletingSnapshotClass) (snapshot "Delete")
  ]
  where
    check subject captured judge = CsiCheck subject (either Just (const Nothing) (maybe (Left "could not be read, or is absent") judge captured))
    require ok reason = unless ok (Left reason)
    ready predicate reason bytes = decoded bytes pure >>= \value -> require (predicate value) reason
    registered bytes = do
      drivers <- decoded bytes (items (\item -> field "spec" item >>= (.:? "drivers") . asObject >>= traverse driver . fromMaybe []))
      require (not (null drivers)) "the cluster has no CSINode"
      require (all (any (\(name, keys) -> name == csiDriverName && zoneKey `elem` keys)) drivers) "a node has not registered the driver with its zone topology"
    driver = withObject "driver" $ \entry -> (,) <$> entry .: "name" <*> entry .:? "topologyKeys" .!= []
    inZone bytes = do
      zones <- decoded bytes (items (\item -> field "metadata" item >>= (.:? "labels") . asObject >>= pure . (>>= KM.lookup "topology.gke.io/zone")))
      require (not (null zones) && all (== Just (String (expected ^. #zone))) zones) ("a node does not report zone " <> expected ^. #zone)
    storage bytes = do
      found <- decoded bytes $ withObject "StorageClass" $ \o ->
        (,,,,) <$> o .: "provisioner" <*> o .:? "reclaimPolicy" <*> o .:? "volumeBindingMode" <*> parameters o <*> (fromMaybe KM.empty <$> (o .: "metadata" >>= (.:? "annotations")))
      let (provisioner, reclaim, binding, params, annotations) = found
      require
        ( provisioner == csiDriverName
            && reclaim == Just ("Delete" :: Text)
            && binding == Just ("WaitForFirstConsumer" :: Text)
            && KM.lookup "type" params == Just (String "pd-balanced")
            && KM.lookup "csi.storage.k8s.io/fstype" params == Just (String "ext4")
        )
        "its provisioner, policies or parameters differ from the reviewed class"
      require (KM.lookup "storageclass.kubernetes.io/is-default-class" annotations /= Just (String "true")) "it was made the cluster's default class"
    snapshot policy bytes = do
      (driverName, deletion, params) <- decoded bytes (withObject "VolumeSnapshotClass" (\o -> (,,) <$> o .: "driver" <*> o .: "deletionPolicy" <*> parameters o))
      require (driverName == csiDriverName && deletion == (policy :: Text)) "its driver or deletion policy differs from the reviewed class"
      require (KM.lookup "storage-locations" params == Just (String (expected ^. #region))) ("it does not store snapshots in " <> expected ^. #region)
    parameters o = fromMaybe KM.empty <$> o .:? "parameters" :: Parser Object
    zoneKey = "topology.gke.io/zone" :: Text

decoded :: ByteString -> (Value -> Parser a) -> Either Text a
decoded bytes parser = first (const "returned JSON that did not decode") (eitherDecodeStrict bytes >>= parseEither parser)

items :: (Object -> Parser a) -> Value -> Parser [a]
items parser = withObject "list" (\root -> root .: "items" >>= traverse (withObject "item" parser))

field :: Key -> Object -> Parser Value
field key object' = object' .: key

asObject :: Value -> Object
asObject = \case
  Object o -> o
  _ -> KM.empty

-- | Doctor's one line; none for a context without the capability.
csiProbe :: CsiStatus -> Maybe Probe
csiProbe status = case status ^. #state of
  CsiDisabled -> Nothing
  CsiPending -> Just (probe StatusWarn "requested; run platform bootstrap until its stages converge")
  CsiReady -> Just (probe StatusOk "ready")
  CsiInstalledUnused -> Just (probe StatusOk "disabled for new use; the driver stays installed")
  CsiDegraded -> Just (probe StatusFail (T.intercalate "; " (failures status)))
  where
    probe grade' detail = Probe {name = "CSI snapshots", status = grade', detail = detail}

failures :: CsiStatus -> [Text]
failures status = [found ^. #subject <> ": " <> reason | found <- status ^. #checks, Just reason <- [found ^. #failure]]

renderCsiStatus :: CsiStatus -> Text
renderCsiStatus status =
  T.unlines (("CSI snapshots: " <> label) : [mark found | found <- status ^. #checks])
  where
    label = case status ^. #state of
      CsiDisabled -> "disabled"
      CsiPending -> "pending (requested, not installed; run platform bootstrap)"
      CsiReady -> "ready"
      CsiDegraded -> "degraded"
      CsiInstalledUnused -> "disabled for new use (the driver stays installed)"
    mark found = case found ^. #failure of
      Nothing -> "  ok      " <> found ^. #subject
      Just reason -> "  FAILED  " <> found ^. #subject <> ": " <> reason

-- | The reads that find what uses the driver, each 'Nothing' when it failed.
data CsiDependents = CsiDependents
  { claims :: !(Maybe ByteString)
  , volumes :: !(Maybe ByteString)
  , snapshots :: !(Maybe ByteString)
  , snapshotContents :: !(Maybe ByteString)
  , cloudDisks :: !(Maybe ByteString)
  , cloudSnapshots :: !(Maybe ByteString)
  }
  deriving stock (Eq, Show, Generic)

-- | What blocks disabling the capability, one line each. A read that failed blocks too:
-- an incomplete list is not an empty one. The Google lists are already limited to names
-- with this context's prefix, and find copies whose Kubernetes objects are gone.
csiDependents :: CsiDependents -> [Text]
csiDependents found =
  concat
    [ listed "persistent volume claims" (found ^. #claims) (objects "claim" usesClass)
    , listed "persistent volumes" (found ^. #volumes) (objects "volume" ofDriver)
    , listed "volume snapshots" (found ^. #snapshots) (objects "snapshot" (const (pure True)))
    , listed "snapshot contents" (found ^. #snapshotContents) (objects "snapshot content" (const (pure True)))
    , listed "Google disks" (found ^. #cloudDisks) (named "Google disk")
    , listed "Google snapshots" (found ^. #cloudSnapshots) (named "Google snapshot")
    ]
  where
    objects label selects value = concat <$> items (one label selects) value
    one label selects item = do
      metadata <- item .: "metadata"
      name <- metadata .: "name"
      namespace <- metadata .:? "namespace"
      selected <- selects item
      pure [label <> " " <> maybe "" (<> "/") namespace <> name | selected]
    usesClass item = do
      spec <- item .: "spec"
      (== Just csiStorageClassName) <$> spec .:? "storageClassName"
    ofDriver item = do
      spec <- item .: "spec"
      csi <- spec .:? "csi"
      driver <- maybe (pure Nothing) (.:? "driver") csi
      pure (driver == Just csiDriverName)
    named label = fmap (map ((label <> " ") <>)) . googleNames

listed :: Text -> Maybe ByteString -> (Value -> Parser [Text]) -> [Text]
listed label captured parser = fromRight [label <> " could not be listed"] (maybe (Left "") (`decoded` parser) captured)

googleNames :: Value -> Parser [Text]
googleNames = withArray "list" (fmap (foldr (:) []) . traverse (withObject "entry" (.: "name")))

-- | Google disks and snapshots under this context's prefix that no live volume or snapshot
-- holds. A kept copy's content object outlives its snapshot, so content alone holds nothing. Nothing in the cluster will delete them, and they are billed.
csiOrphans :: CsiDependents -> [Text]
csiOrphans found =
  unnamed "Google disk" (found ^. #cloudDisks) (handles (\item -> item .: "spec" >>= handleOf "volumeHandle" . KM.lookup "csi") =<< captured (found ^. #volumes))
    <> unnamed "Google snapshot" (found ^. #cloudSnapshots) heldCopies
  where
    captured = maybe (Left "") Right
    handles parser bytes = decoded bytes (items parser)
    heldCopies = do
      live <- handles (\item -> item .: "metadata" >>= (.: "uid")) =<< captured (found ^. #snapshots)
      contents <- handles (\item -> (,) <$> (item .: "spec" >>= (.: "volumeSnapshotRef") >>= (.:? "uid")) <*> handleOf "snapshotHandle" (KM.lookup "status" item)) =<< captured (found ^. #snapshotContents)
      pure [handle | (Just holder, handle) <- contents, holder `elem` (live :: [Text])]
    unnamed label cloud cluster = listed (label <> "s") cloud $ \value -> do
      names <- googleNames value
      pure $ case cluster of
        Left _ | not (null names) -> [label <> "s could not be matched to the cluster's objects"]
        Left _ -> []
        Right live -> [label <> " " <> name | name <- names, Just name `notElem` map (fmap (T.takeWhileEnd (/= '/'))) live]
    handleOf key = maybe (pure Nothing) (withObject "handle" (.:? key))

renderCsiOrphans :: [Text] -> Text
renderCsiOrphans [] = ""
renderCsiOrphans orphans =
  T.unlines ("Not held by any live Kubernetes volume or snapshot, and billed (one being created or deleted shows here briefly):" : map ("  " <>) orphans)
