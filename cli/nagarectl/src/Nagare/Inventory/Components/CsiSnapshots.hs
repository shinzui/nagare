-- | EP-299 M2: the opt-in persistent disk CSI driver and snapshot controller, as two
-- platform scopes. The three snapshot definitions are their own scope, accepted first:
-- the classes and controllers of the second need the API they serve.
module Nagare.Inventory.Components.CsiSnapshots
  ( CsiSnapshotsInput (..)
  , csiSnapshotCrdScopeId
  , csiSnapshotsScopeId
  , csiDriverName
  , csiStorageClassName
  , csiSnapshotClassName
  , csiDeletingSnapshotClassName
  , csiStorageClassId
  , csiStorageClassAddress
  , snapshotResources
  , compileCsiSnapshotCrds
  , compileCsiSnapshots
  , servesSnapshotApis
  )
where

import Control.Exception (IOException, try)
import Data.Aeson (Value (..), eitherDecodeStrict)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (storageClassName)
import Nagare.Dsl.Types (VolumeStorage (GcePdStorage))
import Nagare.Inventory.BucketCloudScope (CloudBucketTarget (..), credentialConfiguration, identityTokenAudience)
import Nagare.Inventory.Components.Upstream
import Nagare.Inventory.CsiCloudAccess (csiAccountEmail, csiNamespace, csiPlatformScope, csiResourcePrefix)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (kubernetesObjectIdentity)
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (parseKubernetesManifest)
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import System.FilePath ((</>))

data CsiSnapshotsInput = CsiSnapshotsInput
  { root :: !FilePath
  , cluster :: !ResourceId
  , target :: !CloudBucketTarget
  -- ^ The context whose workload identity pool federates the controller.
  , region :: !Text
  , zone :: !Text
  }
  deriving stock (Eq, Show, Generic)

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

csiSnapshotCrdScopeId, csiSnapshotsScopeId :: ScopeId
csiSnapshotCrdScopeId = known (mkScopeId Platform "csi-snapshot-crds")
csiSnapshotsScopeId = known (mkScopeId Platform csiPlatformScope)

-- | The plural names the definitions serve at @snapshot.storage.k8s.io/v1@.
snapshotResources :: [Text]
snapshotResources = ["volumesnapshotclasses", "volumesnapshotcontents", "volumesnapshots"]

type Compiled = Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))

compileCsiSnapshotCrds :: FilePath -> ResourceId -> IO Compiled
compileCsiSnapshotCrds root cluster =
  scoped csiSnapshotCrdScopeId
    <$> compileUpstream
      (component root cluster csiSnapshotCrdScopeId crdKey)
        { upstreamFiles =
            [ ("cluster/bootstrap/vendor/csi-" <> name <> "-v8.7.1.yaml", known (mkContentDigest digest))
            | (name, digest) <-
                [ ("volumesnapshotclasses", "75e6565aac2c0f2949ed13ea884bbaa388cb7be576b558b709cf1168e011828d")
                , ("volumesnapshotcontents", "895a3c1e73b60f06a0deb566dd123d01bdf1b2efc5d5ff5231ff8bbcf42dafc7")
                , ("volumesnapshots", "b032116e987fb1d7d93cec7d942833adeb9d95c9bdc7e00c10b280c2fe4a6c33")
                ]
            ]
        }

compileCsiSnapshots :: CsiSnapshotsInput -> IO Compiled
compileCsiSnapshots input = do
  loaded <- try (BS.readFile (input ^. #root </> templatePath)) :: IO (Either IOException ByteString)
  case first (const ("the CSI driver template is unavailable: " <> T.pack templatePath)) loaded >>= render of
    Left reason -> pure (Left (inventoryError "invalid-csi-snapshots" reason :| []))
    Right rendered -> case parseKubernetesManifest (SourceLocation (T.pack templatePath) "csi-snapshots") rendered of
      Left reason -> pure (Left (reason :| []))
      Right objects ->
        scoped csiSnapshotsScopeId
          <$> compileUpstream
            (component (input ^. #root) cluster' csiSnapshotsScopeId driverKey)
              { upstreamGenerated = objects
              , -- The policy exists before a controller can start, so none reaches the metadata server.
                upstreamAfter =
                  Map.fromList
                    [ (deployment "snapshot-controller", policy : snapshotClasses)
                    , (deployment "pd-controller", [policy, config, driver] <> snapshotClasses)
                    , -- Its creation waits for ready pods, which cannot exist before their account.
                      (address "apps/v1" "DaemonSet" (Just csiNamespace) "pd-node", nodeAccess)
                    ]
              , upstreamExternalAfter = Map.fromList [(member, crds) | member <- snapshotClasses <> [deployment "snapshot-controller", deployment "pd-controller"]]
              }
  where
    templatePath = "cluster/bootstrap/csi-snapshots/driver.yaml.tmpl"
    cluster' = input ^. #cluster
    context = input ^. #target . #context
    project = input ^. #target . #project
    address api kind namespace name = known (kubernetesAddress cluster' api kind namespace name)
    deployment = address "apps/v1" "Deployment" (Just csiNamespace)
    policy = address "networking.k8s.io/v1" "NetworkPolicy" (Just csiNamespace) "no-node-credentials"
    config = address "v1" "ConfigMap" (Just csiNamespace) "pd-controller"
    driver = address "storage.k8s.io/v1" "CSIDriver" Nothing csiDriverName
    nodeAccess =
      [ address "v1" "ServiceAccount" (Just csiNamespace) "pd-node"
      , address "rbac.authorization.k8s.io/v1" "ClusterRole" Nothing "nagare-csi-pd-node"
      , address "rbac.authorization.k8s.io/v1" "ClusterRoleBinding" Nothing "nagare-csi-pd-node"
      ]
    snapshotClasses = map (address "snapshot.storage.k8s.io/v1" "VolumeSnapshotClass" Nothing) [csiSnapshotClassName, csiDeletingSnapshotClassName]
    crds =
      [ known (kubernetesObjectIdentity csiSnapshotCrdScopeId crdKey (address "apiextensions.k8s.io/v1" "CustomResourceDefinition" Nothing (name <> ".snapshot.storage.k8s.io")))
      | name <- snapshotResources
      ]

    render bytes = do
      unless
        (T.isPrefixOf (input ^. #region <> "-") (input ^. #zone))
        (Left ("zone " <> input ^. #zone <> " is not in the context's region " <> input ^. #region))
      text <- first (const "the CSI driver template is not UTF-8") (TE.decodeUtf8' bytes)
      credentials <- TE.decodeUtf8 <$> canonicalValue (credentialConfiguration (input ^. #target) (csiAccountEmail project context))
      let settings = [project, input ^. #zone]
          fields =
            [ ("@CREDENTIALS@", credentials)
            , ("@PROJECT@", project)
            , ("@ZONE@", input ^. #zone)
            , ("@REGION@", input ^. #region)
            , ("@RESOURCE_PREFIX@", csiResourcePrefix context)
            , ("@TOKEN_AUDIENCE@", identityTokenAudience (input ^. #target))
            , ("@CONFIG_DIGEST@", digestText (contentDigest (TE.encodeUtf8 (T.intercalate "\n" (credentials : settings)))))
            ]
      when
        (any (\value -> T.null value || T.any (`elem` ("'\n" :: String)) value) (map snd fields))
        (Left "a CSI driver setting is empty or cannot be quoted")
      let rendered = foldl' (\current (placeholder, value) -> T.replace placeholder value current) text fields
      when (any ((`T.isInfixOf` rendered) . fst) fields) (Left "the CSI driver template kept a placeholder")
      pure (TE.encodeUtf8 rendered)

-- | Whether API discovery at @/apis/snapshot.storage.k8s.io/v1@ serves all three kinds.
servesSnapshotApis :: ByteString -> Bool
servesSnapshotApis bytes = case eitherDecodeStrict bytes of
  Right (Object discovery)
    | Just (Array resources) <- KM.lookup "resources" discovery ->
        all (`elem` [name | Object resource <- foldr (:) [] resources, Just (String name) <- [KM.lookup "name" resource]]) snapshotResources
  _ -> False

-- | The accepted identity of the class that persistent disk claims depend on.
csiStorageClassId :: ResourceId -> ResourceId
csiStorageClassId cluster =
  known (kubernetesObjectIdentity csiSnapshotsScopeId driverKey (csiStorageClassAddress cluster))

csiStorageClassAddress :: ResourceId -> ProviderAddress
csiStorageClassAddress cluster = known (kubernetesAddress cluster "storage.k8s.io/v1" "StorageClass" Nothing csiStorageClassName)

driverKey :: LogicalKey
driverKey = known (mkLogicalKey "csi-snapshots")

crdKey :: LogicalKey
crdKey = known (mkLogicalKey "csi-snapshot-crds")

scoped :: ScopeId -> Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString)) -> Compiled
scoped owner compiled = do
  (bundle, native) <- compiled
  scope <- mkScopeDeclaration owner [bundle]
  pure (scope, native)

component :: FilePath -> ResourceId -> ScopeId -> LogicalKey -> UpstreamInput
component root cluster owner key =
  UpstreamInput
    { upstreamOwner = owner
    , upstreamCluster = cluster
    , upstreamKey = key
    , upstreamRoot = root
    , upstreamFiles = []
    , upstreamNamespaces = Map.empty
    , upstreamTransferred = Set.empty
    , upstreamConfigMapData = Map.empty
    , upstreamClusterIpServices = Set.empty
    , upstreamImageOverrides = Map.empty
    , upstreamContainerArgs = Map.empty
    , upstreamGenerated = []
    , upstreamAfter = Map.empty
    , upstreamExternalAfter = Map.empty
    , upstreamOrderDeployments = True
    , upstreamRegistryDelegations = Map.empty
    }

known :: Either Text a -> a
known = either (error . T.unpack) id
