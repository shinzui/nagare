-- | EP-299 M2: the driver's compiled scopes, its health, what blocks turning it off, and
-- the guard that keeps a cloud change from detaching a disk.
module CsiSnapshotsSpec (csiSnapshotsTests) where

import Data.Aeson (Value (..), eitherDecodeStrict, encode, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Either (isLeft)
import Data.Foldable (toList)
import Data.Generics.Labels ()
import Data.IORef
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.AttachedDisks
import Nagare.Inventory.Adapters.KubernetesReadiness (daemonSetReady, observedReady, readinessForAddress)
import Nagare.Inventory.Adapters.Pulumi
import Nagare.Inventory.BucketCloudScope (CloudBucketTarget (..))
import Nagare.Inventory.Cloud (NativeRegistration (..), RegistrationClass (ManagedRegistration))
import Nagare.Inventory.Components.CsiSnapshots
import Nagare.Inventory.CsiCloudAccess (ForgeNamespace (..), csiAccountEmail, csiReservationConflicts, csiResourcePrefix, forgeNamespaceKept, forgeVerifierEmail)
import Nagare.Inventory.CsiRestore (verifyScript)
import Nagare.Inventory.DataService (acceptedAppNamespace)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect), mkOperationId)
import Nagare.Ops.CsiSnapshots
import Nagare.Ops.Probe (Probe (..), ProbeStatus (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (RecoveryClass (Idempotent))
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (encodeCanonicalScope)
import System.Exit (ExitCode (..))
import System.Process (readProcessWithExitCode)
import Test.Tasty
import Test.Tasty.HUnit

csiSnapshotsTests :: TestTree
csiSnapshotsTests =
  testGroup
    "CSI snapshot platform (EP-299)"
    [ testCase "the definitions are their own scope of exactly the three v1 kinds" definitions
    , testCase "the driver has one keyless identity, pinned images and no path to the node's account" driverMembers
    , testCase "the provisioner may watch snapshots and hold one while a disk is made from it" provisionerSnapshotGrant
    , testCase "the classes, region and context prefix are the reviewed ones" classes
    , testCase "the controllers start after the policy, the classes and the definitions, and the node driver after its account" ordering
    , testCase "an unchanged payload recompiles to the accepted scopes, so a repeat bootstrap writes nothing" recompiled
    , testCase "a Forge namespace adds the verifier, its rules and Kotei's rights after them, and moves no driver member (EP-300)" forgeMembers
    , testCase "a zone outside the region, or a quote in a setting, refuses" refusedSettings
    , testCase "a DaemonSet is ready only at its current generation on at least one node" daemonSets
    , testCase "a restore's check takes a refused connection as blocked and an open one as a way out" isolationCheck
    , testCase "status is disabled, pending, ready, degraded or installed but unused" statuses
    , testCase "each unhealthy observation names its failed check" degradations
    , testCase "every remaining dependent, and every failed list, blocks disabling" dependents
    , testCase "a preview that detaches a disk, or replaces the VM under one, refuses" previewCases
    , testCase "the live data disk is proved before any cloud change, even an empty one" liveDataDisk
    , testCase "a disk attached after review stops a VM replacement at apply" lateAttachment
    ]

-- | k3s enforces the deny policy by rejecting, so the pod sees a refusal.
isolationCheck :: IO ()
isolationCheck = do
  let reaches = fst (T.breakOn "targets = " verifyScript)
      probe =
        T.unlines
          [ "server = socket.create_server(('127.0.0.1', 0))"
          , "address = server.getsockname()"
          , "opened = reaches(address)"
          , "server.close()"
          , "print(opened, reaches(address))"
          ]
  readProcessWithExitCode "python3" ["-I", "-c", T.unpack (reaches <> probe)] "" >>= (@?= (ExitSuccess, "True False\n", ""))

definitions :: IO ()
definitions = do
  (scope, native) <- compileCsiSnapshotCrds "../.." theCluster >>= expect
  scopeIdText (scopeId scope) @?= "platform:csi-snapshot-crds"
  sort [nameText name | Kubernetes _ "apiextensions.k8s.io" _ Nothing name <- addresses scope]
    @?= map (<> ".snapshot.storage.k8s.io") snapshotResources
  Map.size native @?= 3
  noStatus native

-- | The Kubernetes adapter refuses an object that sets its controller-owned status.
noStatus :: Map.Map ResourceId (ManagedResource, ByteString) -> IO ()
noStatus native =
  [nameText name | (resource, bytes) <- Map.elems native, Right (Object root) <- [eitherDecodeStrict bytes], KM.member "status" root, Kubernetes _ _ _ _ name <- [resource ^. #address]] @?= []

compiled :: IO (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
compiled = compileCsiSnapshots input >>= expect

driverMembers :: IO ()
driverMembers = do
  (scope, native) <- compiled
  noStatus native
  csiReservationConflicts True (Map.singleton (scopeId scope) scope) [] @?= []
  let objects = [value | (_, bytes) <- Map.elems native, Right value <- [eitherDecodeStrict bytes]]
      kinds = [kind | Object root <- objects, Just (String kind) <- [KM.lookup "kind" root]]
      strings = concatMap allStrings objects
      images = [image | value <- objects, image <- fieldsNamed "image" value]
  assertBool "no Secret" ("Secret" `notElem` kinds)
  length images @?= 7
  assertBool "every image is pinned by digest" (all ("@sha256:" `T.isInfixOf`) images)
  assertBool "no pod uses the host network" (null (fieldsNamed' "hostNetwork" objects))
  assertBool "no pod is kept off the control-plane node" (null (fieldsNamed' "affinity" objects))
  assertBool "the metadata address is excluded" ("169.254.0.0/16" `elem` strings)
  let credentials = [text | text <- strings, "external_account" `T.isInfixOf` text]
  length credentials @?= 1
  assertBool "credentials name the dedicated account" (all (csiAccountEmail "proj" "demo" `T.isInfixOf`) credentials)
  assertBool "credentials hold no key" (not (any ("private_key" `T.isInfixOf`) strings))
  assertBool "no placeholder is left" (not (any (T.isInfixOf "@RE") strings))

-- | What external-provisioner v6.4.1's snapshot finalizer controller calls. Without @watch@ its
-- informer never syncs and logs a refusal for ever.
provisionerSnapshotGrant :: IO ()
provisionerSnapshotGrant = do
  (_, native) <- compiled
  let role = head [bytes | (resource, bytes) <- Map.elems native, Kubernetes _ _ kind _ name <- [resource ^. #address], nameText kind == "clusterrole", nameText name == "nagare-csi-pd-controller"]
      strings key rule = [text | Array values <- maybe [] pure (KM.lookup key rule), String text <- toList values]
      granted = case eitherDecodeStrict role of
        Right (Object root) | Just (Array rules) <- KM.lookup "rules" root -> concat [strings "verbs" rule | Object rule <- toList rules, "volumesnapshots" `elem` strings "resources" rule]
        _ -> []
  sort granted @?= ["get", "list", "update", "watch"]

classes :: IO ()
classes = do
  (_, native) <- compiled
  let strings = concatMap allStrings [value | (_, bytes) <- Map.elems native, Right value <- [eitherDecodeStrict bytes]]
      prefix = csiResourcePrefix "demo"
  assertBool "volume names carry the prefix" (("--volume-name-prefix=" <> prefix) `elem` strings)
  assertBool "snapshot names carry the prefix" (("--snapshot-name-prefix=" <> prefix) `elem` strings)
  -- The compiled classes satisfy the status check that judges the live ones.
  let class' kind name = head [bytes | (resource, bytes) <- Map.elems native, Kubernetes _ _ found _ named <- [resource ^. #address], nameText found == kind, nameText named == name]
      status = assessCsi True expectation (Just healthy {storageClass = Just (class' "storageclass" "nagare-pd"), snapshotClass = Just (class' "volumesnapshotclass" "nagare-pd-snapshot-retain"), deletingSnapshotClass = Just (class' "volumesnapshotclass" "nagare-pd-snapshot")})
  status ^. #state @?= CsiReady

ordering :: IO ()
ordering = do
  (scope, _) <- compiled
  let member api kind namespace name = head [r | r <- managed scope, r ^. #address == ok (kubernetesAddress theCluster api kind namespace name)]
      controller = member "apps/v1" "Deployment" (Just "nagare-csi") "pd-controller"
      policy = member "networking.k8s.io/v1" "NetworkPolicy" (Just "nagare-csi") "no-node-credentials"
      snapshotClasses = map (member "snapshot.storage.k8s.io/v1" "VolumeSnapshotClass" Nothing) ["nagare-pd-snapshot-retain", "nagare-pd-snapshot"]
      after resource = [target' | OrderedAfter target' <- toList (resource ^. #dependencies)]
  assertBool "policy first" (policy ^. #identity `elem` after controller)
  assertBool "classes first" (all ((`elem` after controller) . (^. #identity)) snapshotClasses)
  assertBool
    "the node driver's account and rights first"
    ( all
        ((`elem` after (member "apps/v1" "DaemonSet" (Just "nagare-csi") "pd-node")) . (^. #identity))
        [ member "v1" "ServiceAccount" (Just "nagare-csi") "pd-node"
        , member "rbac.authorization.k8s.io/v1" "ClusterRole" Nothing "nagare-csi-pd-node"
        , member "rbac.authorization.k8s.io/v1" "ClusterRoleBinding" Nothing "nagare-csi-pd-node"
        ]
    )
  (crds, _) <- compileCsiSnapshotCrds "../.." theCluster >>= expect
  assertBool "definitions first" (and [definition ^. #identity `elem` after class' | definition <- managed crds, class' <- snapshotClasses])

recompiled :: IO ()
recompiled = do
  (first', _) <- compiled
  (again, _) <- compiled
  encodeCanonicalScope first' @?= encodeCanonicalScope again
  (crds, _) <- compileCsiSnapshotCrds "../.." theCluster >>= expect
  (crdsAgain, _) <- compileCsiSnapshotCrds "../.." theCluster >>= expect
  encodeCanonicalScope crds @?= encodeCanonicalScope crdsAgain

forgeMembers :: IO ()
forgeMembers = do
  (plain, plainNative) <- compiled
  (scope, native) <- compileCsiSnapshots input {forge = Just forgeInput} >>= expect
  noStatus native
  csiReservationConflicts True (Map.singleton (scopeId scope) scope) [] @?= []
  Map.restrictKeys native (Map.keysSet plainNative) @?= plainNative
  let member api kind space name = head ([r | r <- managed scope, r ^. #address == ok (kubernetesAddress theCluster api kind space name)] <> error (T.unpack ("missing " <> kind <> " " <> name)))
      after resource = [target' | OrderedAfter target' <- toList (resource ^. #dependencies)]
      rules = [member "admissionregistration.k8s.io/v1" kind Nothing (rule <> ".forge") | kind <- ["ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding"], rule <- ["nagare-forge-shape", "nagare-forge-request"]]
      limits = [member "v1" "ResourceQuota" (Just "forge") "forge", member "networking.k8s.io/v1" "NetworkPolicy" (Just "forge") "deny-by-default"]
      rights = member "rbac.authorization.k8s.io/v1" "RoleBinding" (Just "forge") "kotei-forge"
      verifier = member "apps/v1" "Deployment" (Just "nagare-csi") "forge-verifier"
      definition = member "apiextensions.k8s.io/v1" "CustomResourceDefinition" Nothing "volumeproofs.storage.kotei.dev"
      added = [value | (key, (_, bytes)) <- Map.toList native, Map.notMember key plainNative, Right value <- [eitherDecodeStrict bytes]]
      strings = concatMap allStrings added
      metadata = member "networking.k8s.io/v1" "NetworkPolicy" (Just "nagare-csi") "forge-verifier"
  length (managed plain) @?= Map.size plainNative
  assertBool "Kotei's rights follow every limit" (all ((`elem` after rights) . (^. #identity)) (rules <> limits))
  assertBool "the rules follow the definition" (all ((definition ^. #identity `elem`) . after) rules)
  assertBool "the verifier follows its egress limit and its image" (all (`elem` after verifier) [metadata ^. #identity, ok (mkResourceId "platform:release-images/image/admin")])
  assertBool "Kotei is the subject its rules name" ("system:serviceaccount:personal:kotei" `elem` concatMap (T.split (== '\'')) strings)
  let credentials = [text | text <- strings, "external_account" `T.isInfixOf` text]
  length credentials @?= 1
  assertBool "the verifier's own account, not the driver's" (all (\text -> forgeVerifierEmail "proj" "demo" `T.isInfixOf` text && not (csiAccountEmail "proj" "demo" `T.isInfixOf` text)) credentials)
  assertBool "no placeholder is left" (not (any (T.isInfixOf "@V") strings || any (T.isInfixOf "@K") strings || any (T.isInfixOf "@N") strings))
  -- The app that fills the source disk may run there, and nothing may join the driver.
  let snapshot = either (error . show) id (mkScopeSnapshot fixtureBinding (Map.singleton (scopeId scope) (ok (mkScopeGeneration 1), scope)) Map.empty)
      space = member "v1" "Namespace" Nothing "forge"
  acceptedAppNamespace snapshot "forge" @?= Right (theCluster, space ^. #identity)
  [isLeft (acceptedAppNamespace snapshot name) | name <- ["nagare-csi", "other"]] @?= [True, True]
  -- An installed namespace stays: neither clearing nor renaming the setting removes it.
  let wanted = forgeInput ^. #selection
  forgeNamespaceKept (Just wanted) [scope] @?= Right ()
  forgeNamespaceKept Nothing [plain] @?= Right ()
  [isLeft (forgeNamespaceKept change [scope]) | change <- [Nothing, Just (wanted & #namespace .~ "other")]] @?= [True, True]

refusedSettings :: IO ()
refusedSettings = do
  outside <- compileCsiSnapshots input {zone = "us-east1-b"}
  assertBool "zone outside the region" (isLeft' outside)
  quoted <- compileCsiSnapshots input {target = (input ^. #target) {project = "proj'"}}
  assertBool "quote" (isLeft' quoted)
  where
    isLeft' = either (const True) (const False)

daemonSets :: IO ()
daemonSets = do
  daemonSetReady (daemonSet 3 3 1 1 1) @?= True
  daemonSetReady (daemonSet 3 2 1 1 1) @?= False
  daemonSetReady (daemonSet 3 3 0 0 0) @?= False
  daemonSetReady (daemonSet 3 3 2 1 2) @?= False
  daemonSetReady (daemonSet 3 3 2 2 1) @?= False
  daemonSetReady (object ["metadata" .= object ["generation" .= (1 :: Int)]]) @?= False
  observedReady (daemonSet 3 2 1 1 1) @?= False
  readinessForAddress (ok (kubernetesAddress theCluster "apps/v1" "DaemonSet" (Just "nagare-csi") "pd-node")) (daemonSet 3 3 1 1 1) @?= Just True

statuses :: IO ()
statuses = do
  let state requested observed = assessCsi requested expectation observed ^. #state
  state False Nothing @?= CsiDisabled
  state True Nothing @?= CsiPending
  state True (Just healthy) @?= CsiReady
  state False (Just healthy) @?= CsiInstalledUnused
  state False (Just healthy {nodePlugin = Nothing}) @?= CsiDegraded
  csiProbe (assessCsi False expectation Nothing) @?= Nothing
  fmap (^. #status) (csiProbe (assessCsi True expectation (Just healthy {nodePlugin = Nothing}))) @?= Just StatusFail

degradations :: IO ()
degradations = do
  failing healthy {discovery = Just (json (object ["resources" .= [object ["name" .= ("volumesnapshots" :: Text)]]]))} @?= ["snapshot API"]
  failing healthy {controller = Just (json (object []))} @?= ["disk controller"]
  failing healthy {nodePlugin = Just (json (daemonSet 2 1 1 1 1))} @?= ["node plugin"]
  failing healthy {csiNodes = Just (listOf [object ["spec" .= object ["drivers" .= Null]]])} @?= ["driver registration"]
  failing healthy {csiNodes = Just (listOf [])} @?= ["driver registration"]
  failing healthy {nodes = Just (listOf [node "us-west1-b"])} @?= ["node zone"]
  failing healthy {storageClass = Just (json (storageClassOf "pd-ssd"))} @?= ["storage class nagare-pd"]
  failing healthy {snapshotClass = Just (json (snapshotClassOf "Retain" "us"))} @?= ["snapshot class nagare-pd-snapshot-retain"]
  failing healthy {snapshotClass = Just (json (snapshotClassOf "Delete" "us-west1"))} @?= ["snapshot class nagare-pd-snapshot-retain"]
  failing healthy {deletingSnapshotClass = Nothing} @?= ["snapshot class nagare-pd-snapshot"]
  where
    failing observed = [found ^. #subject | found <- assessCsi True expectation (Just observed) ^. #checks, isJust (found ^. #failure)]

dependents :: IO ()
dependents = do
  csiDependents none @?= []
  csiDependents none {claims = Just (listOf [claim "nagare-pd", claim "local-path"])} @?= ["claim personal/uploads"]
  csiDependents none {volumes = Just (listOf [volume "pd.csi.storage.gke.io", volume "other"])} @?= ["volume pv"]
  csiDependents none {snapshots = Just (listOf [named "s"])} @?= ["snapshot personal/s"]
  csiDependents none {cloudSnapshots = Just "[{\"name\":\"nagare-csi-x\"}]"} @?= ["Google snapshot nagare-csi-x"]
  csiDependents none {snapshotContents = Nothing} @?= ["snapshot contents could not be listed"]
  csiDependents none {cloudDisks = Just "nonsense"} @?= ["Google disks could not be listed"]
  csiOrphans none @?= []
  csiOrphans held @?= []
  csiOrphans held {volumes = Just (listOf [])} @?= ["Google disk nagare-csi-pvc-1"]
  csiOrphans held {snapshotContents = Just (listOf [])} @?= ["Google snapshot nagare-csi-s-1"]
  -- A kept copy whose snapshot was deleted outside Nagare still has its content object.
  csiOrphans held {snapshots = Just (listOf [])} @?= ["Google snapshot nagare-csi-s-1"]
  csiOrphans held {snapshots = Nothing} @?= ["Google snapshots could not be matched to the cluster's objects"]
  csiOrphans held {volumes = Nothing} @?= ["Google disks could not be matched to the cluster's objects"]
  csiOrphans none {cloudSnapshots = Nothing} @?= ["Google snapshots could not be listed"]
  length (csiDependents (CsiDependents Nothing Nothing Nothing Nothing Nothing Nothing)) @?= 6
  where
    held =
      none
        { cloudDisks = Just "[{\"name\":\"nagare-csi-pvc-1\"}]"
        , cloudSnapshots = Just "[{\"name\":\"nagare-csi-s-1\"}]"
        , volumes = Just (listOf [object ["spec" .= object ["csi" .= object ["volumeHandle" .= ("projects/p/zones/z/disks/nagare-csi-pvc-1" :: Text)]]], object ["spec" .= object []]])
        , snapshots = Just (listOf [object ["metadata" .= object ["uid" .= ("s-1" :: Text)]]])
        , snapshotContents = Just (listOf [object ["spec" .= object ["volumeSnapshotRef" .= object ["uid" .= ("s-1" :: Text)]], "status" .= object ["snapshotHandle" .= ("projects/p/global/snapshots/nagare-csi-s-1" :: Text)]], object ["spec" .= object ["volumeSnapshotRef" .= object []]]])
        }
    none = CsiDependents (Just (listOf [])) (Just (listOf [])) (Just (listOf [])) (Just (listOf [])) (Just "[]") (Just "[]")
    metadata name = "metadata" .= object ["name" .= (name :: Text), "namespace" .= ("personal" :: Text)]
    named name = object [metadata name]
    claim class' = object [metadata "uploads", "spec" .= object ["storageClassName" .= (class' :: Text)]]
    volume driver = object ["metadata" .= object ["name" .= ("pv" :: Text)], "spec" .= object ["csi" .= object ["driver" .= (driver :: Text)]]]

previewCases :: IO ()
previewCases = do
  judged withDisk (update ["machineType"]) @?= True
  judged withDisk (update ["attachedDisks"]) @?= False
  judged withDisk (update ["machineType", "attachedDisks[1]"]) @?= False
  -- With no driver disk attached the shared disk could still be reassigned.
  judged onlyData (update ["attachedDisks"]) @?= False
  judged withDisk (step vmUrn "update" []) @?= False
  judged withDisk (step vmUrn "replace" []) @?= False
  judged withDisk (step vmUrn "delete" []) @?= False
  judged onlyData (step vmUrn "replace" []) @?= True
  judged onlyData (step diskUrn "delete" []) @?= False
  judged withDisk (step vmUrn "same" []) @?= True
  assertBool "an undecodable preview refuses" (either (const True) (const False) (previewKeepsAttachments vmUrn diskUrn onlyData "nonsense"))
  where
    judged live value = either (const False) (const True) (previewKeepsAttachments vmUrn diskUrn live (previewJson value))
    withDisk = LiveAttachments "1" True ["nagare-csi-x-pvc"]
    onlyData = LiveAttachments "1" True []
    update = step vmUrn "update"

liveDataDisk :: IO ()
liveDataDisk = do
  applied <- newIORef (0 :: Int)
  live <- newIORef (instanceJson "1" [dataDisk])
  let ops = guarded applied live
      prepared body = writeIORef live body >> pulumiPrepareSavedPlan ops operation
      refuses body = prepared body >>= either (const (pure ())) (const (assertFailure "an unproved data disk was accepted"))
  prepared (instanceJson "1" [dataDisk]) >>= either (assertFailure . T.unpack) (const (pure ()))
  refuses (instanceJson "1" [])
  refuses (instanceJson "1" [("nagare-data", "https://compute/projects/proj/zones/z/disks/substitute")])
  refuses "nonsense"
  pulumiApplySavedPlan ops operation (savedPlan "update") >>= \case
    AdapterEffectFailed (KnownNoEffect _) -> pure ()
    other -> assertFailure ("applied without a proved data disk: " <> show other)
  readIORef applied >>= (@?= 0)

lateAttachment :: IO ()
lateAttachment = do
  applied <- newIORef (0 :: Int)
  live <- newIORef (instanceJson "1" [dataDisk])
  let ops = guarded applied live
  pulumiApplySavedPlan ops operation (savedPlan "replace") >>= (@?= AdapterEffectCompleted)
  writeIORef live (instanceJson "1" [dataDisk, ("pvc", "https://compute/projects/proj/zones/z/disks/nagare-csi-x")])
  pulumiApplySavedPlan ops operation (savedPlan "replace") >>= \case
    AdapterEffectFailed (KnownNoEffect reason) -> assertBool (T.unpack reason) ("nagare-csi-x" `T.isInfixOf` reason)
    other -> assertFailure ("replaced a VM with an attached disk: " <> show other)
  pulumiApplySavedPlan ops operation (savedPlan "update") >>= (@?= AdapterEffectCompleted)
  readIORef applied >>= (@?= 2)

-- Fixtures

guarded :: IORef Int -> IORef ByteString -> PulumiAdapterOps
guarded applied live =
  guardAttachedDisks
    DiskAttachmentGuard {instanceMember = vmMember, dataDiskMember = diskMember, readInstance = Right <$> readIORef live}
    PulumiAdapterOps
      { pulumiObserveResources = \_ ->
          pure (observationSet [(registrationResource vmMember, present "projects/proj/zones/z/instances/nagare-01"), (registrationResource diskMember, present dataDiskId)])
      , pulumiPrepareSavedPlan = \_ -> pure (Right (PulumiPreparation identity (previewJson (step vmUrn "same" [])) "{}" [vmMember, diskMember]))
      , pulumiReadIdentity = \_ -> pure (Right identity)
      , pulumiApplySavedPlan = \_ _ -> modifyIORef' applied (+ 1) >> pure AdapterEffectCompleted
      , pulumiVerifyResources = \_ _ -> pure (Right (contentDigest "verified"))
      , pulumiRecoverSavedPlan = \_ _ -> pure (RecoveryUnresolved "unused")
      }
  where
    present = ObservedPresent . ok . mkPhysicalIdentity
    identity = PulumiIdentity "demo" "proj" "demo" "file://state" "payload" (contentDigest "p") (contentDigest "q") (contentDigest "c") "3"

vmMember, diskMember :: NativeRegistration
(vmMember, diskMember) =
  fromMaybe (error "attachmentRegistrations found no VM and disk") $
    attachmentRegistrations
      [ registration "net" "urn:pulumi:demo::nagare::gcp:compute/network:Network::nagare"
      , registration "disk" diskUrn
      , registration "vm" vmUrn
      ]
  where
    registration role urn = NativeRegistration (resourceOf role) "type" (ok (mkName role)) urn (contentDigest "spec") ManagedRegistration

vmUrn, diskUrn, dataDiskId :: Text
vmUrn = "urn:pulumi:demo::nagare::nagare:env:NagarePerimeter$nagare:compute:NagareInstance$gcp:compute/instance:Instance::nagare-01"
diskUrn = "urn:pulumi:demo::nagare::nagare:env:NagarePerimeter$gcp:compute/disk:Disk::nagare-data"
dataDiskId = "projects/proj/zones/z/disks/nagare-data-1a2b"

dataDisk :: (Text, Text)
dataDisk = ("nagare-data", "https://www.googleapis.com/compute/v1/" <> dataDiskId)

operation :: PlannedOperation
operation = PlannedOperation (ok (mkOperationId "op-vm")) UpdateResource PulumiExecutor (resourceOf "vm" :| []) (contentDigest "spec") [] Idempotent

resourceOf :: Text -> ResourceId
resourceOf role = mintResourceId (ok (mkScopeId Platform "cloud")) (ok (mkLogicalKey "cloud")) (ok (mkName role))

instanceJson :: Text -> [(Text, Text)] -> ByteString
instanceJson incarnation disks =
  json (object ["id" .= incarnation, "disks" .= (object ["boot" .= True, "deviceName" .= ("boot" :: Text), "source" .= ("https://compute/disks/nagare-01" :: Text)] : [object ["deviceName" .= device, "source" .= source] | (device, source) <- disks])])

step :: Text -> Text -> [Text] -> Value
step urn op reasons = object ["urn" .= urn, "op" .= op, "diffReasons" .= reasons]

previewJson :: Value -> ByteString
previewJson value = json (object ["steps" .= [value]])

savedPlan :: Text -> ByteString
savedPlan op = json (object ["resourcePlans" .= object [Key.fromText vmUrn .= object ["steps" .= [op]]]])

input :: CsiSnapshotsInput
input =
  CsiSnapshotsInput
    { root = "../.."
    , cluster = theCluster
    , target = CloudBucketTarget {project = "proj", context = "demo", projectNumber = "123456789012"}
    , region = "us-west1"
    , zone = "us-west1-a"
    , forge = Nothing
    }

forgeInput :: ForgeInput
forgeInput = ForgeInput {selection = ForgeNamespace {namespace = "forge", accountNamespace = "personal", accountName = "kotei"}, image = "registry.example/nagare/admin@sha256:" <> T.replicate 64 "a", imagePublication = Just (ok (mkResourceId "platform:release-images/image/admin"))}

expectation :: CsiExpectation
expectation = CsiExpectation {region = "us-west1", zone = "us-west1-a"}

healthy :: CsiObservation
healthy =
  CsiObservation
    { discovery = Just (json (object ["resources" .= [object ["name" .= name] | name <- snapshotResources]]))
    , controller = Just (json deployment)
    , snapshotController = Just (json deployment)
    , nodePlugin = Just (json (daemonSet 1 1 1 1 1))
    , csiNodes = Just (listOf [object ["spec" .= object ["drivers" .= [object ["name" .= csiDriverName, "topologyKeys" .= ["topology.gke.io/zone" :: Text]]]]]])
    , nodes = Just (listOf [node "us-west1-a"])
    , storageClass = Just (json (storageClassOf "pd-balanced"))
    , snapshotClass = Just (json (snapshotClassOf "Retain" "us-west1"))
    , deletingSnapshotClass = Just (json (snapshotClassOf "Delete" "us-west1"))
    }
  where
    deployment =
      object
        [ "metadata" .= object ["generation" .= (1 :: Int)]
        , "spec" .= object ["replicas" .= (1 :: Int)]
        , "status"
            .= object
              [ "observedGeneration" .= (1 :: Int)
              , "replicas" .= (1 :: Int)
              , "updatedReplicas" .= (1 :: Int)
              , "readyReplicas" .= (1 :: Int)
              , "availableReplicas" .= (1 :: Int)
              , "conditions" .= [object ["type" .= ("Available" :: Text), "status" .= ("True" :: Text)]]
              ]
        ]

node :: Text -> Value
node zone' = object ["metadata" .= object ["labels" .= object ["topology.gke.io/zone" .= zone']]]

storageClassOf :: Text -> Value
storageClassOf diskType =
  object
    [ "metadata" .= object ["name" .= csiStorageClassName]
    , "provisioner" .= csiDriverName
    , "reclaimPolicy" .= ("Delete" :: Text)
    , "volumeBindingMode" .= ("WaitForFirstConsumer" :: Text)
    , "parameters" .= object ["type" .= diskType, "csi.storage.k8s.io/fstype" .= ("ext4" :: Text)]
    ]

snapshotClassOf :: Text -> Text -> Value
snapshotClassOf policy location =
  object ["driver" .= csiDriverName, "deletionPolicy" .= policy, "parameters" .= object ["storage-locations" .= location]]

daemonSet :: Int -> Int -> Int -> Int -> Int -> Value
daemonSet generation observed desired updated available =
  object
    [ "apiVersion" .= ("apps/v1" :: Text)
    , "kind" .= ("DaemonSet" :: Text)
    , "metadata" .= object ["generation" .= generation]
    , "status" .= object ["observedGeneration" .= observed, "desiredNumberScheduled" .= desired, "updatedNumberScheduled" .= updated, "numberAvailable" .= available]
    ]

listOf :: [Value] -> ByteString
listOf entries = json (object ["items" .= entries])

json :: Value -> ByteString
json = BS.concat . LBS.toChunks . encode

theCluster :: ResourceId
theCluster = mintResourceId (ok (mkScopeId Platform "cluster")) (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))

managed :: ScopeDeclaration -> [ManagedResource]
managed scope = [resource | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations]

addresses :: ScopeDeclaration -> [ProviderAddress]
addresses = map (^. #address) . managed

allStrings :: Value -> [Text]
allStrings = \case
  String text -> [text]
  Object root -> concatMap allStrings (KM.elems root)
  Array entries -> concatMap allStrings entries
  _ -> []

fieldsNamed :: Text -> Value -> [Text]
fieldsNamed name value = [text | String text <- valuesNamed name value]

fieldsNamed' :: Text -> [Value] -> [Value]
fieldsNamed' name = concatMap (valuesNamed name)

valuesNamed :: Text -> Value -> [Value]
valuesNamed name = \case
  Object root -> [found | Just found <- [KM.lookup (Key.fromText name) root]] <> concatMap (valuesNamed name) (KM.elems root)
  Array entries -> concatMap (valuesNamed name) entries
  _ -> []

expect :: (Show e) => Either e a -> IO a
expect = either (assertFailure . show) pure

ok :: Either Text a -> a
ok = either (error . T.unpack) id
