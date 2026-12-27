-- | Bootstrap / CsiSnapshots. Executable-private CLI boundary.
--
-- The snapshot definitions are their own reviewed stage, after the cluster and the cloud
-- identity exist and before the platform, whose classes and controllers need their API.
module Nagare.Cli.Bootstrap.CsiSnapshots
  ( buildCsiSnapshotCrdStageCandidate
  , compilePlatformCsiSnapshots
  )
where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Cli.Inventory.Foundation (foundationCsiPhase)
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Bootstrap (withLeadingDependencies)
import Nagare.Inventory.BucketCloudScope (CloudBucketTarget (..))
import Nagare.Inventory.Components.CsiSnapshots
import Nagare.Inventory.CsiCloudAccess (csiCloudDeclared, forgeNamespaceKept, forgeSelection)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (..), invokeKubectl)
import Nagare.Platform.Workspace (PlatformWorkspace)
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Reference qualified as ResourceReference
import Nagare.Resource.Types qualified as Resource
import Nagare.Target (ActiveTarget, contextNameText)
import System.Exit (ExitCode (ExitSuccess))

type Members = Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString)

declared :: ActiveTarget -> ResourceInventory.ScopeSnapshot -> Bool
declared active snapshot = csiCloudDeclared (foundationCsiPhase active (map snd (Map.elems (ResourceInventory.snapshotScopes snapshot))))

-- | The definitions, until they are accepted. Afterwards the platform stage keeps them.
buildCsiSnapshotCrdStageCandidate ::
  ActiveTarget ->
  PlatformWorkspace ->
  Resource.ResourceId ->
  ResourceInventory.ScopeSnapshot ->
  IO (Maybe (ResourceInventory.CompositionCandidate, Members))
buildCsiSnapshotCrdStageCandidate active workspace cluster snapshot
  | not (declared active snapshot) || Map.member csiSnapshotCrdScopeId (ResourceInventory.snapshotScopes snapshot) = pure Nothing
  | otherwise = do
      (scope, native) <- compileCsiSnapshotCrds (workspace ^. #root) cluster >>= orDie
      let order = withLeadingDependencies [ResourceReference.OrderedAfter kubeconfig]
          orderDeclaration = \case
            ResourceInventory.Managed resource -> ResourceInventory.Managed (order resource)
            other -> other
      ordered <-
        orDie
          ( ResourceInventory.mkScopeDeclaration
              (ResourceInventory.scopeId scope)
              [bundle {ResourceInventory.declarations = map orderDeclaration (ResourceInventory.declarations bundle)} | bundle <- ResourceInventory.scopeBundles scope]
          )
      candidate <- orDie (ResourceInventory.composeInventory snapshot (ResourceInventory.ReplaceScope ordered :| []))
      pure (Just (candidate, Map.map (first order) native))
  where
    -- As the platform stage orders every cluster member, so the scope is the same in both.
    kubeconfig =
      known $
        Resource.mintResourceId
          <$> Resource.mkScopeId Resource.Platform "kubeconfig"
          <*> Resource.mkLogicalKey "context-kubeconfig"
          <*> Resource.mkName (contextNameText (active ^. #contextName))
    known = either (error . T.unpack) id

-- | Both scopes of the platform stage, or none; the image is the Forge verifier's. With the definitions accepted, their API must
-- answer before anything that depends on it is planned.
compilePlatformCsiSnapshots ::
  ActiveTarget ->
  FilePath ->
  Resource.ResourceId ->
  Maybe (Text, Maybe Resource.ResourceId) ->
  ResourceInventory.ScopeSnapshot ->
  IO ([ResourceInventory.ScopeDeclaration], Members)
compilePlatformCsiSnapshots active root cluster forgeImage snapshot
  | not (declared active snapshot) = pure ([], Map.empty)
  | otherwise = do
      let profile = active ^. #profile
          context = contextNameText (active ^. #contextName)
      selected <- either dieT pure (forgeSelection profile)
      either dieT pure (forgeNamespaceKept selected (map snd (Map.elems (ResourceInventory.snapshotScopes snapshot))))
      when (Map.member csiSnapshotCrdScopeId (ResourceInventory.snapshotScopes snapshot)) $ do
        contextId <- either dieT pure (Resource.mkContextId context)
        let clusterGuard = fmap (fmap (const ())) (guardKubernetesContext active)
        served <- invokeKubectl (KubernetesRuntimeConfig contextId context clusterGuard) ["get", "--raw", "/apis/snapshot.storage.k8s.io/v1"] ""
        case served of
          Right (ExitSuccess, body, _) | servesSnapshotApis (TE.encodeUtf8 (T.pack body)) -> pure ()
          _ -> dieT "the cluster does not serve snapshot.storage.k8s.io/v1 yet, although its definitions are accepted; retry when they are established"
      (crdScope, crdNative) <- compileCsiSnapshotCrds root cluster >>= orDie
      (scope, native) <-
        compileCsiSnapshots
          CsiSnapshotsInput
            { root = root
            , cluster = cluster
            , target = CloudBucketTarget {project = profile ^. #project, context = context, projectNumber = profile ^. #projectNumber}
            , region = profile ^. #region
            , zone = profile ^. #zone
            , forge = (\selection (image, imagePublication) -> ForgeInput {selection, image, imagePublication}) <$> selected <*> forgeImage
            }
          >>= orDie
      pure ([crdScope, scope], Map.union crdNative native)

orDie :: (Show e) => Either e a -> IO a
orDie = either (dieT . T.pack . show) pure
