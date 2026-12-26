-- | EP-299 M4: a CSI snapshot restored into a scratch claim of its own, read once by a
-- Job that can reach nothing else. The application's own claim is never mounted.
module Nagare.Inventory.CsiRestore
  ( CsiRestoreRequest (..)
  , RestorePins (..)
  , RestoreReport (..)
  , compileCsiRestoreScope
  , restorePins
  , restoreScratchName
  , restoreSelector
  , parseRestoreReport
  , verifyScript
  )
where

import Data.Aeson (eitherDecodeStrict, object, withObject, (.:), (.:?), (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.Types (parseEither)
import Data.ByteString (ByteString)
import Data.Char (isHexDigit)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Cluster.GcsJob (gcsContainerImage)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Components.CsiSnapshots (csiStorageClassName)
import Nagare.Inventory.CsiEvidence (SnapshotRecord, wholeGibibytes)
import Nagare.Inventory.CsiScopes (csiRestoreScopeId)
import Nagare.Inventory.CsiSnapshot
import Nagare.Inventory.CsiVolume (csiStorageClassId)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.Store (ScopeRevision (revisionDigest))
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data CsiRestoreRequest = CsiRestoreRequest
  { restoreId :: !Text
  , snapshotRevision :: !ScopeRevision
  , record :: !SnapshotRecord
  , verifyProbe :: !Bool
  , location :: !SourceLocation
  }
  deriving stock (Eq, Show, Generic)

-- | The exact snapshot a scratch claim or its Job was reviewed against.
data RestorePins = RestorePins
  { snapshotName :: !Text
  , snapshotUid :: !Text
  , expiry :: !SnapshotExpiry
  , verifyProbe :: !Bool
  }
  deriving stock (Eq, Show, Generic)

-- | What the Job says of the mounted disk.
newtype RestoreReport = RestoreReport {probe :: Maybe Text}
  deriving stock (Eq, Show, Generic)

restoreScratchName :: ScopeDeclaration -> Maybe Text
restoreScratchName = Map.lookup "csi-restore.scratch" . scopeOverrides

-- | The one label the restore's Job pods carry and its deny policy selects.
restoreSelector :: ScopeId -> (Text, Text)
restoreSelector owner = ("nagare.dev/csi-restore", T.take 40 (digestText (contentDigest (TE.encodeUtf8 (scopeIdText owner)))))

compileCsiRestoreScope ::
  CsiRestoreRequest ->
  ScopeDeclaration ->
  Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileCsiRestoreScope request snapshotScope = do
  first invalid (csiOperationId "restore" restore)
  source <- maybe (Left (invalid "the snapshot is not accepted, or was pruned")) Right (snapshotMember snapshotScope)
  app <- recorded "app"
  volume <- recorded "volume"
  namespace <- recorded "namespace"
  expiry <- first invalid (scopeExpiry snapshotScope)
  snapshotName <- recorded "name"
  cluster <- case source ^. #address of
    Kubernetes found _ _ _ _ -> Right found
    _ -> Left (invalid "the snapshot has no Kubernetes address")
  owner <- first invalid (csiRestoreScopeId namespace app volume restore)
  key <- first invalid (mkLogicalKey restore)
  let suffix = T.intercalate "-" [app, volume, restore]
      scratchName = "nagare-csi-restore-" <> suffix
      jobName = "nagare-csi-verify-" <> suffix
      policyName = "nagare-csi-deny-" <> suffix
      (label, value) = restoreSelector owner
      labels = object ["app.kubernetes.io/managed-by" .= ("nagare" :: Text), Key.fromText label .= value]
      size = wholeGibibytes (max (request ^. #record . #source . #capacityBytes) (request ^. #record . #snapshot . #restoreBytes))
      pins =
        object
          [ "nagare.dev/csi-restore-id" .= restore
          , "nagare.dev/csi-restore-snapshot" .= snapshotName
          , "nagare.dev/csi-restore-snapshot-uid" .= (request ^. #record . #snapshot . #snapshotUid)
          , "nagare.dev/csi-restore-expiry" .= expiryText expiry
          , "nagare.dev/csi-restore-probe" .= probePath
          ]
      metadata name = object ["name" .= name, "namespace" .= namespace, "labels" .= labels, "annotations" .= pins]
      policy =
        object
          [ "apiVersion" .= ("networking.k8s.io/v1" :: Text)
          , "kind" .= ("NetworkPolicy" :: Text)
          , "metadata" .= metadata policyName
          , "spec"
              .= object
                [ "podSelector" .= object ["matchLabels" .= object [Key.fromText label .= value]]
                , "policyTypes" .= ["Ingress" :: Text, "Egress"]
                ]
          ]
      claim =
        object
          [ "apiVersion" .= ("v1" :: Text)
          , "kind" .= ("PersistentVolumeClaim" :: Text)
          , "metadata" .= metadata scratchName
          , "spec"
              .= object
                [ "accessModes" .= ["ReadWriteOnce" :: Text]
                , "storageClassName" .= csiStorageClassName
                , "volumeMode" .= ("Filesystem" :: Text)
                , "resources" .= object ["requests" .= object ["storage" .= size]]
                , "dataSource"
                    .= object
                      [ "apiGroup" .= ("snapshot.storage.k8s.io" :: Text)
                      , "kind" .= ("VolumeSnapshot" :: Text)
                      , "name" .= snapshotName
                      ]
                ]
          ]
      job =
        object
          [ "apiVersion" .= ("batch/v1" :: Text)
          , "kind" .= ("Job" :: Text)
          , "metadata" .= metadata jobName
          , "spec"
              .= object
                [ "backoffLimit" .= (0 :: Int)
                , "activeDeadlineSeconds" .= (900 :: Int)
                , "template" .= object ["metadata" .= object ["labels" .= labels], "spec" .= podSpec scratchName]
                ]
          ]
  mapM_
    (\name -> unless (T.length name <= 63) (Left (invalid "a restore object's name would exceed 63 characters; choose a shorter ID")))
    [scratchName, jobName, policyName]
  (boundPolicy, policyBytes) <- bind owner key cluster "policy" policy
  (boundClaim, claimBytes) <- bind owner key cluster "scratch" claim
  (boundJob, jobBytes) <- bind owner key cluster "verify" job
  let after resource needed = resource & #dependencies .~ map OrderedAfter needed
      orderedClaim = after boundClaim [source ^. #identity, csiStorageClassId cluster]
      orderedJob = after boundJob [boundClaim ^. #identity, boundPolicy ^. #identity]
      overrides =
        Map.fromList
          [ ("csi-restore.id", restore)
          , ("csi-restore.app", app)
          , ("csi-restore.volume", volume)
          , ("csi-restore.namespace", namespace)
          , ("csi-restore.scratch", scratchName)
          , ("csi-restore.size", size)
          , ("csi-restore.snapshot.scope", scopeIdText (scopeId snapshotScope))
          , ("csi-restore.snapshot.revision", digestText (revisionDigest (request ^. #snapshotRevision)))
          , ("csi-restore.snapshot.uid", request ^. #record . #snapshot . #snapshotUid)
          , ("csi-restore.snapshot.google.id", request ^. #record . #snapshot . #providerId)
          , ("csi-restore.probe", probePath)
          ]
  scope <- mkScopeDeclaration owner [ResourceBundle [Managed boundPolicy, Managed orderedClaim, Managed orderedJob] [] [] [] [] []]
  pure
    ( withScopeOverrides overrides (withScopeConfigDigest (contentDigest (policyBytes <> claimBytes <> jobBytes)) scope)
    , Map.fromList [(resource ^. #identity, (resource, bytes)) | (resource, bytes) <- [(boundPolicy, policyBytes), (orderedClaim, claimBytes), (orderedJob, jobBytes)]]
    )
  where
    restore = request ^. #restoreId
    probePath = if request ^. #verifyProbe then "/scratch/probe" else "none" :: Text
    invalid message = (inventoryError "invalid-csi-restore" message & #scopes .~ [scopeId snapshotScope] & #sources .~ [request ^. #location]) :| []
    recorded name = maybe (Left (invalid ("the snapshot's scope lacks its " <> name))) Right (Map.lookup ("csi-snapshot." <> name) (scopeOverrides snapshotScope))
    bind owner key cluster roleName native = do
      role <- first invalid (mkName roleName)
      canonical <- first invalid (canonicalValue native)
      first (:| []) $
        bindKubernetesObject
          KubernetesInput
            { resourceId = mintResourceId owner key role
            , ownerScope = owner
            , clusterId = cluster
            , inputObject = native
            , objectDigest = contentDigest canonical
            , lifecyclePolicy = DeleteWhenUnreferenced
            , inputDataPolicy = Stateless
            , inputSensitivity = Private
            , sourceLocation = request ^. #location
            }
    podSpec scratchName =
      object
        [ "restartPolicy" .= ("Never" :: Text)
        , "automountServiceAccountToken" .= False
        , "enableServiceLinks" .= False
        , "containers"
            .= [ object
                   [ "name" .= ("verify" :: Text)
                   , "image" .= gcsContainerImage
                   , "command" .= (["python3", "-I", "-c", verifyScript] <> ["probe" | request ^. #verifyProbe])
                   , "securityContext"
                       .= object
                         [ "allowPrivilegeEscalation" .= False
                         , "readOnlyRootFilesystem" .= True
                         , "capabilities" .= object ["drop" .= ["ALL" :: Text], "add" .= ["DAC_READ_SEARCH" :: Text]]
                         ]
                   , "resources" .= object ["requests" .= object ["cpu" .= ("10m" :: Text), "memory" .= ("64Mi" :: Text)], "limits" .= object ["memory" .= ("256Mi" :: Text)]]
                   , "volumeMounts" .= [object ["name" .= ("scratch" :: Text), "mountPath" .= ("/scratch" :: Text), "readOnly" .= True]]
                   ]
               ]
        , "volumes" .= [object ["name" .= ("scratch" :: Text), "persistentVolumeClaim" .= object ["claimName" .= scratchName, "readOnly" .= True]]]
        ]

-- | The Job refuses to read the disk until the deny policy is in force: a new pod's
-- rules can take a moment to be programmed, and a cluster that never enforces them must
-- not verify a restore. Both targets accept connections, so only a completed one is a
-- way out: k3s enforces a policy by rejecting, which the pod sees as a refusal. The report
-- names only what it proved, never file names or contents.
verifyScript :: Text
verifyScript =
  T.unlines
    [ "import hashlib, json, os, socket, stat, sys, time"
    , "def reaches(address):"
    , "    try:"
    , "        socket.create_connection(address, 2).close()"
    , "        return True"
    , "    except OSError:"
    , "        return False"
    , "targets = [('169.254.169.254', 80), ('8.8.8.8', 53)]"
    , "deadline = time.monotonic() + 60"
    , "denied = 0"
    , "while denied < 3:"
    , "    denied = 0 if any([reaches(target) for target in targets]) else denied + 1"
    , "    if denied < 3 and time.monotonic() > deadline:"
    , "        sys.exit('the restore pod still reaches the network; refusing to read the disk')"
    , "    time.sleep(1)"
    , "if not os.path.ismount('/scratch') or not os.statvfs('/scratch').f_flag & os.ST_RDONLY:"
    , "    sys.exit('the scratch disk is not mounted read-only')"
    , "os.listdir('/scratch')"
    , "report = {'version': 1}"
    , "if sys.argv[1:] == ['probe']:"
    , "    handle = os.open('/scratch/probe', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)"
    , "    if not stat.S_ISREG(os.fstat(handle).st_mode):"
    , "        sys.exit('the probe is not a regular file')"
    , "    digest = hashlib.sha256()"
    , "    with os.fdopen(handle, 'rb') as source:"
    , "        while chunk := source.read(1 << 20):"
    , "            digest.update(chunk)"
    , "    report['probe'] = digest.hexdigest()"
    , "with open('/dev/termination-log', 'w') as output:"
    , "    json.dump(report, output)"
    ]

restorePins :: ByteString -> Either Text RestorePins
restorePins bytes = do
  annotations <- annotationsOf bytes
  let required name = maybe (Left ("the reviewed restore object lacks " <> name)) Right (Map.lookup name annotations)
  RestorePins
    <$> required "nagare.dev/csi-restore-snapshot"
    <*> required "nagare.dev/csi-restore-snapshot-uid"
    <*> (required "nagare.dev/csi-restore-expiry" >>= parseExpiry)
    <*> ((== "/scratch/probe") <$> required "nagare.dev/csi-restore-probe")

parseRestoreReport :: ByteString -> Either Text RestoreReport
parseRestoreReport bytes = first (("the restore Job's report did not decode: " <>) . T.pack) $ do
  value <- eitherDecodeStrict bytes
  flip parseEither value . withObject "restore report" $ \root -> do
    version <- root .: "version"
    unless (version == (1 :: Int)) (fail "unsupported version")
    probe <- root .:? "probe"
    unless (maybe True (\digest -> T.length digest == 64 && T.all isHexDigit digest) probe) (fail "the probe digest is malformed")
    pure RestoreReport {probe}
