-- | EP-299 M3: a volume on a disk of its own is bound to the reviewed storage class, keeps its
-- archive schedule, never changes storage, and is refused where the context cannot provide it.
module CsiVolumeSpec (csiVolumeTests) where

import Data.Aeson (Value (..), eitherDecodeStrict, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Foldable (for_, toList)
import Data.Generics.Labels ()
import Data.IORef
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.App.Deploy (RolloutEnv (..))
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Presets (attachGcePdVolume, attachVolume, webService)
import Nagare.Dsl.Types (Deployment, VolumeStorage (..), mkImageRef, mkVolumeName)
import Nagare.Inventory.Adapter
import Nagare.Inventory.Application (compileStandaloneService)
import Nagare.Inventory.Components.CsiSnapshots (csiDriverName, csiSnapshotsScopeId, csiStorageClassId)
import Nagare.Inventory.CsiVolume
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (mkOperationId)
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (DataPolicy (Durable), RecoveryClass (Idempotent), RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Target (Mode (Local))
import Nagare.Test.Support.Profiles (tnbProfile)
import Test.Tasty
import Test.Tasty.HUnit

csiVolumeTests :: TestTree
csiVolumeTests =
  testGroup
    "CSI application volumes (EP-299)"
    [ testCase "only the selected claim uses the disk class and waits for it" mixedService
    , testCase "a claim never changes storage, in either direction" changedStorage
    , testCase "a new disk needs the capability; an accepted one stays deployable after it is off" disabledContext
    , testCase "a local, disabled or not yet installed context refuses with the next step" availability
    , testCase "a preview names each separate disk and its size" notice
    , testCase "a claim is created only under the reviewed live class" liveClass
    ]

mixedService :: IO ()
mixedService = do
  let (scope, native) = compiled (service attachGcePdVolume)
      claims = [(nameText name, resource, bytes) | (resource, bytes) <- Map.elems native, claimStorage resource /= Nothing, Kubernetes _ _ _ _ name <- [resource ^. #address]]
      waits resource = OrderedAfter (csiStorageClassId theCluster) `elem` toList (resource ^. #dependencies)
  sort [(name, storageClassOf bytes, waits resource) | (name, resource, bytes) <- claims]
    @?= [("nagare-vol-uploads-csi-scratch", "local-path", False), ("nagare-vol-uploads-csi-uploads", "nagare-pd", True)]
  assertBool "both volumes are retained data" (and [durable (resource ^. #dataPolicy) | (_, resource, _) <- claims])
  assertBool "the knative service does not itself wait for the class" (not (or [waits resource | resource <- members scope, claimStorage resource == Nothing]))
  where
    durable = \case
      Durable _ -> True
      _ -> False
    storageClassOf bytes = case eitherDecodeStrict bytes of
      Right (Object root) | Just (Object spec') <- KM.lookup "spec" root, Just (String name) <- KM.lookup "storageClassName" spec' -> name
      _ -> ""

changedStorage :: IO ()
changedStorage = for_ [(attachVolume, attachGcePdVolume), (attachGcePdVolume, attachVolume)] $ \(before, after) -> do
  let (old, _) = compiled (service before)
      (new, _) = compiled (service after)
      accepted = Map.singleton (scopeId old) old
      retained = Map.fromList [(resource ^. #identity, resource) | resource <- members old]
      refusal = either id (const "")
  volumeStorageAdmits True accepted Map.empty (replacing new) `refusedWith` "declare a volume with a new name"
  -- A claim left behind by a removed volume holds its name and its class.
  volumeStorageAdmits True Map.empty retained (replacing new) `refusedWith` "cannot become"
  refusal (volumeStorageAdmits True accepted Map.empty (replacing old)) @?= ""

disabledContext :: IO ()
disabledContext = do
  let (scope, _) = compiled (service attachGcePdVolume)
  volumeStorageAdmits False Map.empty Map.empty (replacing scope) `refusedWith` "CSI snapshots are disabled"
  volumeStorageAdmits False (Map.singleton (scopeId scope) scope) Map.empty (replacing scope) @?= Right ()
  volumeStorageAdmits True Map.empty Map.empty (replacing scope) @?= Right ()

availability :: IO ()
availability = do
  let volumes = service attachGcePdVolume ^. #volumes
      enabled = tnbProfile & #csiSnapshotsEnabled .~ True
  gcePdVolumesAvailable (enabled & #mode .~ Local) [] volumes `refusedWith` "need a cloud context"
  gcePdVolumesAvailable tnbProfile [] volumes `refusedWith` "--enable-csi-snapshots"
  gcePdVolumesAvailable enabled [] volumes `refusedWith` "run platform bootstrap"
  gcePdVolumesAvailable enabled [csiSnapshotsScopeId] volumes @?= Right ()
  gcePdVolumesAvailable (tnbProfile & #mode .~ Local) [] (service attachVolume ^. #volumes) @?= Right ()

notice :: IO ()
notice = do
  gcePdNotice (service attachVolume ^. #volumes) @?= []
  case gcePdNotice (service attachGcePdVolume ^. #volumes) of
    [line] -> assertBool (T.unpack line) (all (`T.isInfixOf` line) ["uploads", "10Gi", "billed", "CSI snapshots enabled"])
    other -> assertFailure (show other)

liveClass :: IO ()
liveClass = do
  let (_, native) = compiled (service attachGcePdVolume)
      claim storage = head [resource ^. #identity | (resource, _) <- Map.elems native, claimStorage resource == Just storage]
      attempt found action storage = do
        reads' <- newIORef (0 :: Int)
        let adapter = guardStorageClass (\_ -> modifyIORef' reads' (+ 1) >> pure found) native open
            operation = PlannedOperation (ok (mkOperationId "op-claim")) action KubernetesExecutor (claim storage :| []) (contentDigest "spec") [] Idempotent
        prepared <- adapterPrepare adapter operation
        admitted <- adapterPreflight adapter operation (PreparedNative "" "")
        (either (const False) (const True) prepared,either (const False) (const True) admitted,) <$> readIORef reads'
      reviewed = liveClassWith csiDriverName "pd-balanced"
  attempt (Right reviewed) CreateResource GcePdStorage >>= (@?= (True, True, 2))
  attempt (Right (liveClassWith "rancher.io/local-path" "pd-balanced")) CreateResource GcePdStorage >>= (@?= (False, False, 2))
  attempt (Right (liveClassWith csiDriverName "pd-ssd")) CreateResource GcePdStorage >>= (@?= (False, False, 2))
  attempt (Left "forbidden") CreateResource GcePdStorage >>= (@?= (False, False, 2))
  -- Nothing else reads the class: an existing claim and an ordinary one are unaffected.
  attempt (Left "forbidden") VerifyResource GcePdStorage >>= (@?= (True, True, 0))
  attempt (Left "forbidden") CreateResource LocalPathStorage >>= (@?= (True, True, 0))
  where
    liveClassWith :: Text -> Text -> Value
    liveClassWith provisioner kind =
      object
        [ "provisioner" .= provisioner
        , "volumeBindingMode" .= ("WaitForFirstConsumer" :: Text)
        , "parameters" .= object ["type" .= kind, "csi.storage.k8s.io/fstype" .= ("ext4" :: Text)]
        ]
    open =
      Adapter
        { adapterExecutor = KubernetesExecutor
        , adapterIdentity = "open"
        , adapterVersion = "1"
        , adapterObserve = \_ -> pure (observationSet [])
        , adapterPrepare = \_ -> pure (Right (PreparedNative "" ""))
        , adapterPreflight = \_ _ -> pure (Right ())
        , adapterExecute = \_ _ -> pure AdapterEffectCompleted
        , adapterVerify = \_ _ -> pure (Left "unused")
        , adapterSettle = Nothing
        , adapterRecover = \_ _ -> pure (RecoveryUnresolved "unused")
        }

-- Fixture ------------------------------------------------------------------

service :: (Text -> Text -> Text -> Deployment -> Either Text Deployment) -> Deployment
service attach = ok (webService "uploads-csi" "uploads-volume" >>= attach "uploads" "10Gi" "/uploads" >>= attachVolume "scratch" "1Gi" "/scratch")

compiled :: Deployment -> (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compiled deployment =
  either (error . show) id $
    compileStandaloneService owner deployment rollout theCluster namespaceId imageId recovery Map.empty Map.empty (SourceLocation "nagare/CsiConfig.hs" "service")
  where
    owner = ok (mkScopeId Standalone "service-uploads-csi")
    recovery = Map.fromList [(ok (mkVolumeName name), RecoveryIntent (known "archive") (mkSecretRef (known "restore-key") (known "v1") :| [])) | name <- ["uploads", "scratch"]]
    rollout =
      RolloutEnv
        { appName = "uploads-csi"
        , qualifiedImage = ok (mkImageRef "registry.example/uploads-volume")
        , imageTag = "v1"
        , effectiveTag = "v1"
        , taggedAppImage = "registry.example/uploads-volume:v1"
        , appEnv = Map.empty
        , namespace = "personal"
        , baseDomain = "apps.example.com"
        , targetProfile = tnbProfile
        , platformMounts = mempty
        }

replacing :: ScopeDeclaration -> [ScopeChange]
replacing scope = [ReplaceScope scope]

members :: ScopeDeclaration -> [ManagedResource]
members scope = [resource | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations]

theCluster, namespaceId, imageId :: ResourceId
theCluster = minted "cluster"
namespaceId = minted "namespace"
imageId = minted "image"

minted :: Text -> ResourceId
minted role = mintResourceId (ok (mkScopeId Platform "foundation")) (ok (mkLogicalKey "fixture")) (known role)

known :: Text -> Name
known = ok . mkName

refusedWith :: (HasCallStack) => Either Text () -> Text -> IO ()
refusedWith outcome reason = case outcome of
  Left found | reason `T.isInfixOf` found -> pure ()
  _ -> assertFailure ("expected a refusal naming " <> show reason <> ", got " <> show outcome)

ok :: Either Text a -> a
ok = either (error . T.unpack) id
