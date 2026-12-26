-- | Runtime / CsiReads. Executable-private CLI boundary.
--
-- The live Kubernetes and Compute Engine reads behind a disk snapshot's proofs (EP-299).
module Nagare.Cli.Runtime.CsiReads
  ( contextCsiReads
  , contextCsiTarget
  , withDiskProofs
  )
where

import Control.Concurrent (threadDelay)
import Data.Aeson (FromJSON, Value, eitherDecodeStrict, object, toJSON, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (getCurrentTime)
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter (Adapter)
import Nagare.Inventory.Adapters.CsiSnapshots (CsiReads (..), guardCsiSnapshots, touchesDisks)
import Nagare.Inventory.Adapters.KubernetesRuntime (readCompletedJobContainerMessage)
import Nagare.Inventory.CsiCloudAccess (csiResourcePrefix)
import Nagare.Inventory.CsiEvidence (CsiTarget (..))
import Nagare.Inventory.CsiRecords (storedCsiRecords)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (..), invokeKubectl)
import Nagare.Inventory.Store (InventoryStore)
import Nagare.Ops.Probe (captureTool)
import Nagare.Resource.Inventory (ManagedResource)
import Nagare.Resource.Types (ResourceId, mkContextId)
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Target (ActiveTarget, contextNameText)
import System.Exit (ExitCode (ExitSuccess))

contextCsiTarget :: ActiveTarget -> CsiTarget
contextCsiTarget active =
  CsiTarget
    { project = active ^. #profile . #project
    , zone = active ^. #profile . #zone
    , region = active ^. #profile . #region
    , prefix = csiResourcePrefix (contextNameText (active ^. #contextName))
    }

-- | The members are the ones a restore Job's report is read for.
contextCsiReads :: ActiveTarget -> InventoryStore -> Map ResourceId (ManagedResource, ByteString) -> IO CsiReads
contextCsiReads active store specs = do
  let context = contextNameText (active ^. #contextName)
  identity <- either dieT pure (mkContextId context)
  let config = KubernetesRuntimeConfig identity context (void <$> guardKubernetesContext active)
      where' = contextCsiTarget active
      kubectl arguments =
        invokeKubectl config (map T.unpack (arguments <> ["-o", "json", "--request-timeout=20s"])) "" <&> \case
          Right (ExitSuccess, body, _) -> Right (TE.encodeUtf8 (T.pack body))
          Right (_, _, message) -> Left (T.strip (T.takeWhile (/= '\n') (T.pack message)))
          Left reason -> Left reason
      written arguments input =
        invokeKubectl config (map T.unpack (arguments <> ["--request-timeout=20s"])) (T.unpack input) <&> \case
          Right (ExitSuccess, _, _) -> Right ()
          Right (_, _, message) -> Left (T.strip (T.takeWhile (/= '\n') (T.pack message)))
          Left reason -> Left reason
      google kind location name =
        captureTool
          "gcloud"
          (map T.unpack (["compute", kind, "list", "--project=" <> where' ^. #project, "--filter=name=" <> name] <> location <> ["--format=json"]))
          <&> \case
            Nothing -> Left ("gcloud could not list Compute Engine " <> kind)
            Just body -> do
              found <- decoded body
              case [entry | entry <- found, parseMaybe (withObject "entry" (.: "name")) entry == Just name] of
                [] -> Right Nothing
                [single] -> Right (Just single)
                _ -> Left ("several Compute Engine " <> kind <> " are named " <> name)
  pure
    CsiReads
      { target = where'
      , readObject = \kind namespace name -> do
          body <- kubectl (["get", kind, name, "--ignore-not-found"] <> maybe [] (\ns -> ["--namespace", ns]) namespace)
          pure (body >>= \bytes -> if T.null (T.strip (TE.decodeUtf8Lenient bytes)) then Right Nothing else Just <$> decoded bytes)
      , listObjects = \kind namespace -> do
          body <- kubectl ["get", kind, "--namespace", namespace]
          pure (body >>= decoded >>= maybe (Left ("kubectl returned no list of " <> kind)) Right . parseMaybe (withObject "list" (.: "items")))
      , readDisk = google "disks" ["--zones=" <> where' ^. #zone]
      , readGoogleSnapshot = google "snapshots" []
      , releaseContent = \name uid -> do
          let encoded = fmap TE.decodeUtf8 . canonicalValue
              policy =
                encoded . toJSON $
                  [ object ["op" .= ("test" :: Text), "path" .= ("/metadata/uid" :: Text), "value" .= uid]
                  , object ["op" .= ("replace" :: Text), "path" .= ("/spec/deletionPolicy" :: Text), "value" .= ("Delete" :: Text)]
                  ]
              options = encoded (object ["apiVersion" .= ("meta.k8s.io/v1" :: Text), "kind" .= ("DeleteOptions" :: Text), "preconditions" .= object ["uid" .= uid]])
          either (pure . Left) (\patch -> written ["patch", "volumesnapshotcontents.snapshot.storage.k8s.io", name, "--type=json", "-p", patch] "") policy
            >>= either (pure . Left) (const (either (pure . Left) (written ["delete", "--raw", "/apis/snapshot.storage.k8s.io/v1/volumesnapshotcontents/" <> name, "-f", "-"]) options))
      , readJobReport = \resource physical -> readCompletedJobContainerMessage config specs resource physical "verify"
      , records = storedCsiRecords store
      , clock = getCurrentTime
      , pause = threadDelay 5_000_000
      , polls = 60
      }
  where
    decoded :: (FromJSON a) => ByteString -> Either Text a
    decoded = first (("the answer did not decode: " <>) . T.pack) . eitherDecodeStrict

-- | Wrap a review's Kubernetes adapter in the disk proofs its members need; a review
-- without such a member opens nothing.
withDiskProofs :: ActiveTarget -> IO InventoryStore -> Map ResourceId (ManagedResource, ByteString) -> Adapter -> IO Adapter
withDiskProofs active openStore specs adapter
  | Map.null specs || not (touchesDisks specs) = pure adapter
  | otherwise = do
      store <- openStore
      reads <- contextCsiReads active store specs
      pure (guardCsiSnapshots reads specs adapter)
