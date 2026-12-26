-- | Runtime / CsiSnapshots. Executable-private CLI boundary.
module Nagare.Cli.Runtime.CsiSnapshots
  ( gatherCsiStatus
  , csiSnapshotProbes
  , gatherCsiOrphans
  , gatherPinDependents
  , requireCsiDisableClear
  , requireCsiTeardownClear
  , requireGcePdVolumes
  )
where

import Control.Concurrent.Async (Concurrently (..))
import Data.ByteString (ByteString)
import Data.Foldable (traverse_)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.Target (activeTarget)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (Volume)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.Components.CsiSnapshots (csiDeletingSnapshotClassName, csiSnapshotClassName, csiSnapshotsScopeId, csiStorageClassName)
import Nagare.Inventory.CsiCloudAccess (csiNamespace, csiResourcePrefix)
import Nagare.Inventory.CsiPin (PinDependents (..))
import Nagare.Inventory.CsiVolume (gcePdNotice, gcePdVolumesAvailable)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (..), invokeKubectl)
import Nagare.Inventory.Store (HeadManifest (..), readHead)
import Nagare.Ops.CsiSnapshots
import Nagare.Ops.Probe (Probe, captureTool)
import Nagare.Resource.Inventory (ScopeSnapshot, snapshotScopes)
import Nagare.Resource.Types qualified as Resource
import Nagare.Target (ActiveTarget, Mode (Cloud), contextNameText)
import System.Exit (ExitCode (ExitSuccess))
import System.IO (stderr)

-- | Whether the accepted head has the driver. A local context never does.
installed :: ActiveTarget -> IO (Either Text Bool)
installed active
  | active ^. #profile . #mode /= Cloud = pure (Right False)
  | otherwise = do
      opened <- Inventory.openTargetStoreReadOnly active
      observed <- either (pure . Left) readHead opened
      pure (bimap (T.pack . show) (maybe False (Map.member csiSnapshotsScopeId . headAccepted)) observed)

kubectlReader :: ActiveTarget -> IO ([String] -> IO (Maybe ByteString))
kubectlReader active = do
  let context = contextNameText (active ^. #contextName)
      clusterGuard = fmap (fmap (const ())) (guardKubernetesContext active)
  identity <- either dieT pure (Resource.mkContextId context)
  pure $ \arguments ->
    invokeKubectl (KubernetesRuntimeConfig identity context clusterGuard) (arguments <> ["--request-timeout=10s"]) "" <&> \case
      Right (ExitSuccess, body, _) -> Just (TE.encodeUtf8 (T.pack body))
      _ -> Nothing

gatherCsiStatus :: ActiveTarget -> IO (Either Text CsiStatus)
gatherCsiStatus active =
  installed active >>= \case
    Left reason -> pure (Left ("the accepted inventory could not be read: " <> reason))
    Right False -> pure (Right (assess Nothing))
    Right True -> do
      kubectl <- kubectlReader active
      let named arguments = Concurrently (kubectl (["get"] <> arguments <> ["-o", "json"]))
          ours kind name = named [kind, name, "-n", T.unpack csiNamespace]
      observed <-
        runConcurrently $
          CsiObservation
            <$> Concurrently (kubectl ["get", "--raw", "/apis/snapshot.storage.k8s.io/v1"])
            <*> ours "deployments.apps" "pd-controller"
            <*> ours "deployments.apps" "snapshot-controller"
            <*> ours "daemonsets.apps" "pd-node"
            <*> named ["csinodes.storage.k8s.io"]
            <*> named ["nodes"]
            <*> named ["storageclasses.storage.k8s.io", T.unpack csiStorageClassName]
            <*> named ["volumesnapshotclasses.snapshot.storage.k8s.io", T.unpack csiSnapshotClassName]
            <*> named ["volumesnapshotclasses.snapshot.storage.k8s.io", T.unpack csiDeletingSnapshotClassName]
      pure (Right (assess (Just observed)))
  where
    profile = active ^. #profile
    assess = assessCsi (profile ^. #csiSnapshotsEnabled) CsiExpectation {region = profile ^. #region, zone = profile ^. #zone}

-- | Say what each separate disk costs, then stop unless this context can provide it. Every
-- deploy command asks before it compiles, so a dry run answers it too.
requireGcePdVolumes :: ActiveTarget -> ScopeSnapshot -> [Volume] -> IO ()
requireGcePdVolumes active snapshot volumes = do
  traverse_ (TIO.hPutStrLn stderr) (gcePdNotice volumes)
  either dieT pure (gcePdVolumesAvailable (active ^. #profile) (Map.keys (snapshotScopes snapshot)) volumes)

-- | Doctor's and server status's line; none for a context without the capability.
csiSnapshotProbes :: Maybe String -> IO [Probe]
csiSnapshotProbes mctx = do
  active <- activeTarget mctx
  either (const []) (maybe [] pure . csiProbe) <$> gatherCsiStatus active

-- | Refuse to turn the capability off while anything still depends on the driver, or
-- while that cannot be listed. A context that never installed it is not probed.
requireCsiDisableClear :: ActiveTarget -> IO (Either Text ())
requireCsiDisableClear active =
  installed active >>= \case
    Left reason -> pure (Left ("CSI snapshots cannot be disabled: the accepted inventory could not be read: " <> reason))
    Right False -> pure (Right ())
    Right True -> blockedBy "CSI snapshots cannot be disabled:" . csiDependents <$> readDependents active

-- | Destroying a context's infrastructure must not strand its disks and copies, which the
-- cluster owns and no cloud review names. Once the cloud scope is retired the cluster may
-- be gone, so only Google's own lists still answer.
requireCsiTeardownClear :: ActiveTarget -> Bool -> IO (Either Text ())
requireCsiTeardownClear active clusterMayBeGone =
  installed active >>= \case
    Left reason -> pure (Left ("infrastructure cannot be destroyed: the accepted inventory could not be read: " <> reason))
    Right False | not (active ^. #profile . #csiSnapshotsEnabled) -> pure (Right ())
    Right present
      | clusterMayBeGone || not present -> do
          (disks, copies) <- runConcurrently ((,) <$> googleList active "disks" <*> googleList active "snapshots")
          pure (refusal (csiDependents (CsiDependents empty empty empty empty disks copies)))
      | otherwise -> refusal . csiDependents <$> readDependents active
  where
    empty = Just "{\"items\":[]}"
    refusal = blockedBy "infrastructure cannot be destroyed while these disks and copies exist; collect or prune them first:"

blockedBy :: Text -> [Text] -> Either Text ()
blockedBy heading = \case
  [] -> Right ()
  blockers -> Left (T.intercalate "\n" (heading : map ("  " <>) blockers))

-- | Google disks and snapshots that no cluster object names, for a context with the driver.
gatherCsiOrphans :: ActiveTarget -> IO [Text]
gatherCsiOrphans active =
  installed active >>= \case
    Right True -> csiOrphans <$> readDependents active
    _ -> pure []

readDependents :: ActiveTarget -> IO CsiDependents
readDependents active = do
  kubectl <- kubectlReader active
  let list kind = Concurrently (kubectl ["get", kind, "-A", "-o", "json"])
  runConcurrently $
    CsiDependents
      <$> list "persistentvolumeclaims"
      <*> list "persistentvolumes"
      <*> list "volumesnapshots.snapshot.storage.k8s.io"
      <*> list "volumesnapshotcontents.snapshot.storage.k8s.io"
      <*> googleList active "disks"
      <*> googleList active "snapshots"

-- | What may still hold a disk made from a pinned snapshot of this namespace.
gatherPinDependents :: ActiveTarget -> Text -> IO PinDependents
gatherPinDependents active namespace = do
  kubectl <- kubectlReader active
  let list kind = kubectl ["get", kind, "-n", T.unpack namespace, "-o", "json"]
      proofs = "volumeproofs.storage.kotei.dev"
      requests =
        kubectl ["get", "customresourcedefinitions.apiextensions.k8s.io", proofs, "--ignore-not-found", "-o", "name"] >>= \case
          -- Without the definition Kotei can have made no request.
          Just "" -> pure (Just "{\"items\":[]}")
          Just _ -> list proofs
          Nothing -> pure Nothing
      project = "--project=" <> T.unpack (active ^. #profile . #project)
      -- A disk outlives its claim, and anyone in the project may have made one.
      disks = fmap (\found -> "{\"items\":" <> found <> "}") <$> captureTool "gcloud" ["compute", "disks", "list", project, "--filter=sourceSnapshotId:*", "--format=json(name,sourceSnapshotId)"]
  runConcurrently (PinDependents <$> Concurrently (list "persistentvolumeclaims") <*> Concurrently requests <*> Concurrently disks)

-- | Names under this context's own prefix only.
googleList :: ActiveTarget -> String -> Concurrently (Maybe ByteString)
googleList active kind =
  Concurrently
    ( captureTool
        "gcloud"
        [ "compute"
        , kind
        , "list"
        , "--project=" <> T.unpack (active ^. #profile . #project)
        , "--filter=name~^" <> T.unpack (csiResourcePrefix (contextNameText (active ^. #contextName))) <> "-"
        , "--format=json(name)"
        ]
    )
