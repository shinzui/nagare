-- | Bootstrap / CsiIdentity. Executable-private CLI boundary.
module Nagare.Cli.Bootstrap.CsiIdentity
  ( requireUnclaimedCsiIdentity
  )
where

import Data.Aeson qualified as Aeson
import Data.Aeson.Types (Parser, parseEither, withObject, (.!=), (.:), (.:?))
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map qualified as Map
import Data.Maybe (catMaybes)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapters.FoundationRuntime (GcloudRunner (gcloudCapture), realGcloudRunner)
import Nagare.Inventory.BucketCloudScope (workloadIdentityPoolId)
import Nagare.Inventory.CsiCloudAccess
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (..), invokeKubectl)
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Types qualified as Resource
import Nagare.Target (ActiveTarget, contextNameText)
import System.Exit (ExitCode (..))

-- | EP-299 M1: before Google trusts the disk CSI controller's subject, nothing in the
-- accepted inventory, the live cluster or the pool may already control it. A read that
-- fails refuses: an unread cluster is not an unclaimed one.
requireUnclaimedCsiIdentity :: ActiveTarget -> ResourceInventory.ScopeSnapshot -> IO ()
requireUnclaimedCsiIdentity active snapshot = do
  context <- either dieT pure (Resource.mkContextId contextText)
  let clusterGuard = fmap (fmap (const ())) (guardKubernetesContext active)
      runtime = KubernetesRuntimeConfig context contextText clusterGuard
      kubectl arguments =
        invokeKubectl runtime arguments "" >>= \case
          Right (ExitSuccess, body, _) -> pure (T.pack body)
          _ -> dieT ("could not read the cluster (kubectl " <> T.unwords (map T.pack arguments) <> "); the CSI controller's identity needs it")
      present arguments = not . T.null . T.strip <$> kubectl (["get"] <> arguments <> ["--ignore-not-found", "-o", "name"])
      gcloud arguments = gcloudCapture realGcloudRunner (arguments <> ["--location=global", "--project=" <> T.unpack project, "--format=json"]) >>= either dieT pure
  clusterGuard >>= either dieT pure
  namespacePresent <- present ["namespace", T.unpack csiNamespace]
  accountPresent <- if namespacePresent then present ["serviceaccount", T.unpack csiControllerAccount, "-n", T.unpack csiNamespace] else pure False
  bindings <- kubectl ["get", "rolebindings,clusterrolebindings", "-A", "-o", "json"]
  roleBindings <- either (dieT . ("role bindings did not decode: " <>)) pure (csiRoleBindings (TE.encodeUtf8 bindings))
  pools <- gcloud ["iam", "workload-identity-pools", "list"] >>= names
  poolProviders <-
    if workloadIdentityPoolId contextText `elem` pools
      then gcloud ["iam", "workload-identity-pools", "providers", "list", "--workload-identity-pool=" <> T.unpack (workloadIdentityPoolId contextText)] >>= names
      else pure []
  let scopes = fmap snd (ResourceInventory.snapshotScopes snapshot)
      owned = or [Resource.scopeIdText owner == "platform:" <> csiPlatformScope | owner <- Map.keys scopes]
      live = LiveCsiIdentity {namespacePresent, accountPresent, roleBindings, poolProviders}
  case csiReservationConflicts True scopes [] <> liveCsiConflicts owned live of
    [] -> pure ()
    conflicts -> dieT (T.intercalate "\n" ("CSI snapshots cannot be enabled:" : map ("  " <>) conflicts))
  where
    contextText = contextNameText (active ^. #contextName)
    project = active ^. #profile . #project
    names :: ByteString -> IO [Text]
    names bytes = either (dieT . ("gcloud's list did not decode: " <>) . T.pack) pure $ do
      rows <- Aeson.eitherDecodeStrict bytes
      parseEither (traverse (withObject "entry" (fmap (T.takeWhileEnd (/= '/')) . (.: "name")))) (rows :: [Aeson.Value])

-- | Role and cluster role bindings with a subject in the reserved namespace.
csiRoleBindings :: ByteString -> Either Text [Text]
csiRoleBindings bytes = first T.pack (Aeson.eitherDecodeStrict bytes >>= parseEither listed)
  where
    listed :: Aeson.Value -> Parser [Text]
    listed = withObject "list" $ \root -> do
      items <- root .: "items"
      catMaybes <$> traverse binding items
    binding = withObject "binding" $ \item -> do
      metadata <- item .: "metadata"
      name <- metadata .: "name"
      subjects <- item .:? "subjects" .!= []
      hits <- traverse subject subjects
      pure (if or hits then Just name else Nothing)
    subject = withObject "subject" $ \item -> do
      namespace <- item .:? "namespace" .!= ""
      name <- item .: "name"
      pure (namespace == csiNamespace || name == "system:serviceaccounts:" <> csiNamespace || ("system:serviceaccount:" <> csiNamespace <> ":") `T.isPrefixOf` name)
