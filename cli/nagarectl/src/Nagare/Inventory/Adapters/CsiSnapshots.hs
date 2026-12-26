-- | EP-299 M4: what surrounds the ordinary Kubernetes adapter when a review touches
-- persistent disks. The adapter below still owns every write; this proves, before and
-- after it, that the Kubernetes objects name the exact Google disks and snapshots that
-- were reviewed. The one write of its own releases a pruned copy, whose class keeps it.
-- A review without such a member never reaches Google.
module Nagare.Inventory.Adapters.CsiSnapshots
  ( CsiReads (..)
  , touchesDisks
  , guardCsiSnapshots
  , liveClaimBinding
  , liveSnapshotChain
  )
where

import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Aeson (ToJSON, Value (..), eitherDecodeStrict)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Foldable (for_, traverse_)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Traversable (for)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (VolumeStorage (GcePdStorage))
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.KubernetesProof (KubernetesMutation (..), KubernetesState (..))
import Nagare.Inventory.Components.CsiSnapshots (csiSnapshotClassName)
import Nagare.Inventory.CsiEvidence
import Nagare.Inventory.CsiRecords (CsiRecords (..), encodeCompletion)
import Nagare.Inventory.CsiRestore (parseRestoreReport, restorePins, restoreSelector)
import Nagare.Inventory.CsiScopes (isCsiRestoreScope, prunable)
import Nagare.Inventory.CsiSnapshot (SnapshotExpiry (..), annotationsOf, expiryText, parseExpiry, snapshotPins)
import Nagare.Inventory.CsiVolume (claimStorage)
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect))
import Nagare.Resource.Inventory (ManagedResource, dependencyProducer)
import Nagare.Resource.Types

-- | Fresh reads, each 'Nothing' for confirmed absence and 'Left' when the answer is unknown.
data CsiReads = CsiReads
  { target :: !CsiTarget
  , readObject :: !(Text -> Maybe Text -> Text -> IO (Either Text (Maybe Value)))
  -- ^ A kubectl resource, the namespace of a namespaced one, and a name.
  , listObjects :: !(Text -> Text -> IO (Either Text [Value]))
  -- ^ Every object of a kubectl resource in one namespace.
  , readDisk :: !(Text -> IO (Either Text (Maybe Value)))
  , readGoogleSnapshot :: !(Text -> IO (Either Text (Maybe Value)))
  , releaseContent :: !(Text -> Text -> IO (Either Text ()))
  -- ^ Let the named content object of this UID take Google's copy with it, and mark it for deletion.
  , readJobReport :: !(ResourceId -> PhysicalIdentity -> IO (Either Text ByteString))
  , records :: !CsiRecords
  , clock :: !(IO UTCTime)
  , pause :: !(IO ())
  , polls :: !Int
  -- ^ How often a controller's or Google's pending work is read again before stopping.
  }
  deriving stock (Generic)

type Check = ExceptT Trouble IO

data Member
  = Snapshot !Text !Text
  | DiskClaim !Text !Text
  | RestoreJob !Text !Text
  | DenyPolicy !Text
  | -- | A workload that mounts these claims on their own disks.
    Consumer ![(Text, Text)]

members :: Map ResourceId (ManagedResource, ByteString) -> ManagedResource -> Maybe Member
members specs resource = case resource ^. #address of
  Kubernetes _ group kind (Just space) name
    | prunable resource -> Just (Snapshot namespace (nameText name))
    | claimStorage resource == Just GcePdStorage -> Just (DiskClaim namespace (nameText name))
    | restore, (group, nameText kind) == ("batch", "job") -> Just (RestoreJob namespace (nameText name))
    | restore, (group, nameText kind) == ("networking.k8s.io", "networkpolicy") -> Just (DenyPolicy namespace)
    | (group, nameText kind) `elem` [("batch", "job"), ("apps", "deployment"), ("serving.knative.dev", "service")]
    , mounted@(_ : _) <- claimsOf specs resource ->
        Just (Consumer mounted)
    where
      namespace = nameText space
      restore = isCsiRestoreScope (resource ^. #owner)
  _ -> Nothing

claimsOf :: Map ResourceId (ManagedResource, ByteString) -> ManagedResource -> [(Text, Text)]
claimsOf specs resource =
  [ (nameText namespace, nameText name)
  | dependency <- resource ^. #dependencies
  , Just (claim, _) <- [Map.lookup (dependencyProducer dependency) specs]
  , claimStorage claim == Just GcePdStorage
  , Kubernetes _ _ _ (Just namespace) name <- [claim ^. #address]
  ]

-- | Whether a review's members need this guard at all.
touchesDisks :: Map ResourceId (ManagedResource, ByteString) -> Bool
touchesDisks specs = any (isJust . members specs . fst) specs

guardCsiSnapshots :: CsiReads -> Map ResourceId (ManagedResource, ByteString) -> Adapter -> Adapter
guardCsiSnapshots reads specs adapter
  | not (touchesDisks specs) = adapter
  | otherwise =
      adapter
        { adapterPrepare = \operation -> do
            prepared <- adapterPrepare adapter operation
            case prepared of
              Left refused -> pure (Left refused)
              Right native -> first (PrepareRefused (plannedOperationId operation)) . (native <$) <$> refusal (before operation native)
        , adapterPreflight = \operation native ->
            adapterPreflight adapter operation native >>= either (pure . Left) (const (refusal (before operation native)))
        , adapterExecute = \operation native -> case selected operation of
            Just (_, _, Snapshot namespace name)
              | plannedAction operation == RetireResource ->
                  refusal (releasable namespace name native) >>= \case
                    Left reason -> pure (AdapterEffectFailed (KnownNoEffect reason))
                    Right Nothing -> adapterExecute adapter operation native
                    Right (Just (contentName, contentUid)) ->
                      releaseContent reads contentName contentUid
                        >>= either (pure . AdapterEffectAmbiguous . ("the copy's release is not confirmed: " <>)) (const (adapterExecute adapter operation native))
            _ -> adapterExecute adapter operation native
        , adapterVerify = \operation native ->
            adapterVerify adapter operation native >>= either (pure . Left) (refusal . after operation native)
        , adapterRecover = \operation native ->
            adapterRecover adapter operation native >>= \case
              RecoveryProvedComplete proof -> either RecoveryUnresolved RecoveryProvedComplete <$> refusal (after operation native proof)
              decision -> pure decision
        }
  where
    refusal :: Check a -> IO (Either Text a)
    refusal = fmap (first troubleText) . runExceptT

    selected operation = do
      identity <- either (const Nothing) Just (soleResource operation)
      (resource, bytes) <- Map.lookup identity specs
      member <- members specs resource
      Just (resource, bytes, member)

    before operation native = case selected operation of
      Nothing -> pure ()
      Just (resource, bytes, member) -> case (plannedAction operation, member) of
        (CreateResource, Snapshot namespace _) -> do
          -- A recorded incarnation that is gone was deleted outside a review.
          -- Capturing again would give the same ID to another point in time.
          known <- reading ((records reads ^. #incarnationOf) $ resource ^. #identity)
          when (isJust known) (refuse "this snapshot was captured before and is gone; prune it, then capture under a new ID")
          class' <- required "the snapshot class" (readObject reads "volumesnapshotclasses.snapshot.storage.k8s.io" Nothing csiSnapshotClassName)
          judge (sameSnapshotClass (target reads) class')
          void (pinnedSource namespace bytes)
        (CreateResource, DiskClaim namespace _)
          | isCsiRestoreScope (resource ^. #owner) -> do
              pins <- judge (restorePins bytes)
              now <- lift (clock reads)
              case pins ^. #expiry of
                ExpiresAt expiry | now >= expiry -> refuse ("snapshot " <> pins ^. #snapshotName <> " expired at " <> expiryText (pins ^. #expiry) <> "; it can no longer start a restore")
                _ -> pure ()
              void (recordedSnapshot Keeping namespace (pins ^. #snapshotName) (pins ^. #snapshotUid))
        (CreateResource, RestoreJob namespace _) -> isolated namespace resource
        (RetireResource, Snapshot namespace name) -> do
          uid <- reviewedUid native
          prunableNow namespace name uid bytes
        (RetireResource, DiskClaim namespace name) -> do
          uid <- reviewedUid native
          users <- podsMounting namespace name
          unless (null users) (refuse ("claim " <> namespace <> "/" <> name <> " is still mounted by " <> T.intercalate ", " users))
          removableClaim namespace name uid
        (RetireResource, DenyPolicy namespace) -> do
          pods <- selectedPods namespace resource
          unless (null pods) (refuse ("the restore's pods still exist: " <> T.intercalate ", " pods))
        _ -> pure ()

    after operation native proof = case selected operation of
      Nothing -> pure proof
      Just (resource, bytes, member) -> case (plannedAction operation, member) of
        (action, Snapshot namespace name)
          | action `elem` [CreateResource, VerifyResource] -> do
              uid <- liveUid "volumesnapshots.snapshot.storage.k8s.io" namespace name
              known <- reading ((records reads ^. #snapshotRecord) $ uid)
              case known of
                Just _ -> proof <$ recordedSnapshot Keeping namespace name uid
                Nothing -> do
                  source <- pinnedSource namespace bytes
                  found <- polling (liveSnapshotChain Keeping reads (namespace, name) source)
                  -- The request named the claim, not its UID: prove the claim still is the
                  -- one the snapshot was taken from.
                  again <- pinnedSource namespace bytes
                  unless (again == source) (refuse "the source claim changed while the snapshot was taken")
                  publish operation uid proof (SnapshotRecord source found)
          | action == RetireResource -> do
              uid <- reviewedUid native
              gone "the snapshot's content object" (readObject reads "volumesnapshotcontents.snapshot.storage.k8s.io" Nothing ("snapcontent-" <> uid))
              gone "Google's snapshot" (readGoogleSnapshot reads (provisionedName (target reads) uid))
              pure proof
        (RetireResource, DiskClaim _ _) -> do
          uid <- reviewedUid native
          let name = provisionedName (target reads) uid
          gone "the claim's volume" (readObject reads "persistentvolumes" Nothing name)
          gone "the claim's disk" (readDisk reads name)
          pure proof
        (RetireResource, RestoreJob namespace _) ->
          polling $ do
            pods <- selectedPods namespace resource
            unless (null pods) (throwE (Waiting ("the restore's pods still exist: " <> T.intercalate ", " pods)))
            pure proof
        (action, RestoreJob namespace name) | action `elem` [CreateResource, VerifyResource] -> do
          uid <- liveUid "jobs.batch" namespace name
          known <- reading ((records reads ^. #restoreRecord) $ uid)
          case known of
            Just _ -> pure proof
            Nothing -> do
              pins <- judge (restorePins bytes)
              snapshot <- recordedSnapshot Keeping namespace (pins ^. #snapshotName) (pins ^. #snapshotUid)
              scratch <- case claimsOf specs resource of
                [claim] -> firstBinding claim >>= maybe (throwE (Waiting "the scratch claim is not bound yet")) pure
                _ -> refuse "the restore Job does not name one scratch claim"
              disk <- required "the scratch disk" (readDisk reads (scratch ^. #diskName))
              origin <- judge (restoredFrom disk)
              unless (scratch ^. #diskId /= snapshot ^. #source . #diskId) (refuse "the scratch claim is on the source disk")
              unless (origin == Just (snapshot ^. #snapshot . #providerId)) (refuse "Google made the scratch disk from another snapshot")
              physical <- judge (mkPhysicalIdentity uid)
              report <- reading (readJobReport reads (resource ^. #identity) physical) >>= judge . parseRestoreReport
              unless (isJust (report ^. #probe) == pins ^. #verifyProbe) (refuse "the restore Job's report does not match the reviewed probe")
              publish operation uid proof (RestoreRecord scratch (snapshot ^. #snapshot . #providerId) (report ^. #probe))
        (action, Consumer claims) | action `elem` [CreateResource, UpdateResource, VerifyResource, RunDeclaredOperation] -> proof <$ traverse_ firstBinding claims
        (VerifyResource, DiskClaim namespace name) -> proof <$ firstBinding (namespace, name)
        _ -> pure proof

    publish :: (ToJSON a) => PlannedOperation -> Text -> ContentDigest -> a -> Check ContentDigest
    publish operation uid proof found = do
      bytes <- judge (encodeCompletion (plannedOperationId operation) uid proof found)
      reading ((records reads ^. #publishCompletion) uid bytes)

    -- The claim's recorded binding, recorded now when this is the first consumer to have
    -- bound it. An unbound claim has none yet.
    firstBinding (namespace, name) = do
      uid <- liveUid "persistentvolumeclaims" namespace name
      known <- reading ((records reads ^. #claimBinding) $ uid)
      case known of
        Just binding -> pure (Just binding)
        Nothing ->
          lift (runExceptT (liveClaimBinding reads (namespace, name))) >>= \case
            Left (Waiting _) -> pure Nothing
            Left trouble -> throwE trouble
            Right binding -> Just binding <$ reading ((records reads ^. #recordClaim) $ binding)

    -- The live claim is the reviewed one, on the disk recorded when it was first bound.
    pinnedSource namespace bytes = do
      pins <- judge (snapshotPins bytes)
      accepted <- reading ((records reads ^. #incarnationOf) $ pins ^. #claim)
      unless (accepted == Just (pins ^. #claimUid)) (refuse "the volume's accepted claim is not the reviewed one; review a new snapshot")
      recorded <-
        reading ((records reads ^. #claimBinding) $ physicalIdentityText (pins ^. #claimUid))
          >>= maybe (refuse "the volume's disk was never recorded; deploy the application again") pure
      unless (recorded ^. #diskId == pins ^. #diskId) (refuse "the volume's recorded disk is not the reviewed one; review a new snapshot")
      found <- liveClaimBinding reads (namespace, recorded ^. #claimName)
      unless (sameDisk recorded found) (refuse "the volume's claim or disk was replaced since it was recorded")
      pure recorded

    -- The live chain of a completed snapshot is still the one its capture proved.
    recordedSnapshot purpose namespace name uid = do
      recorded <-
        reading ((records reads ^. #snapshotRecord) $ uid)
          >>= maybe (refuse ("snapshot " <> name <> " has no completed evidence")) pure
      found <- liveSnapshotChain purpose reads (namespace, name) (recorded ^. #source)
      unless (found == recorded ^. #snapshot) (refuse ("snapshot " <> name <> " was replaced since it was captured"))
      pure recorded

    -- The content object a prune releases before the snapshot goes. Marked for deletion first,
    -- it waits on its finalizer until the controller sees the snapshot go, so a controller
    -- that has not yet read the changed policy cannot leave the copy behind.
    releasable namespace name native = do
      uid <- reviewedUid native
      let contentName = "snapcontent-" <> uid
      content <- reading (readObject reads "volumesnapshotcontents.snapshot.storage.k8s.io" Nothing contentName)
      for content $ \found -> do
        unless (textAt ["spec", "volumeSnapshotRef", "uid"] found == Just uid) (refuse ("the content of " <> namespace <> "/" <> name <> " belongs to another snapshot"))
        when (null (arrayAt ["metadata", "finalizers"] found)) (refuse ("the content of " <> namespace <> "/" <> name <> " has no finalizer, so deleting it would strand Google's copy"))
        (contentName,) <$> maybe (refuse "the snapshot's content has no UID") pure (textAt ["metadata", "uid"] found)

    prunableNow namespace name uid bytes = do
      expiry <- judge (annotationsOf bytes >>= maybe (Left "the reviewed snapshot records no expiry") parseExpiry . Map.lookup "nagare.dev/csi-snapshot-expiry")
      now <- lift (clock reads)
      case expiry of
        KeepUntilAsked -> refuse ("snapshot " <> name <> " has no expiry and is kept")
        ExpiresAt time | now < time -> refuse ("snapshot " <> name <> " does not expire until " <> expiryText expiry)
        ExpiresAt _ -> pure ()
      claims <- reading (listObjects reads "persistentvolumeclaims" namespace)
      let restoring = [found | claim <- claims, textAt ["spec", "dataSource", "kind"] claim == Just "VolumeSnapshot", textAt ["spec", "dataSource", "name"] claim == Just name, Just found <- [textAt ["metadata", "name"] claim]]
      unless (null restoring) (refuse ("snapshot " <> name <> " is still the source of " <> T.intercalate ", " restoring))
      live <- required "the snapshot" (readObject reads "volumesnapshots.snapshot.storage.k8s.io" (Just namespace) name)
      unless (textAt ["metadata", "uid"] live == Just uid) (refuse ("snapshot " <> name <> " was replaced since it was reviewed"))
      known <- reading ((records reads ^. #snapshotRecord) $ uid)
      case known of
        -- A capture that never became ready holds no recorded copy to protect.
        Nothing -> case snapshotContentName live of
          Left (Waiting _) -> pure ()
          _ -> refuse ("snapshot " <> name <> " is ready but its evidence was never recorded; run the same storage snapshot again first")
        Just recorded -> do
          provider <- reading (readGoogleSnapshot reads (recorded ^. #snapshot . #providerName))
          case provider of
            Just _ -> void (recordedSnapshot Removing namespace name uid)
            -- Google's copy is already gone; the Kubernetes objects must still be ours.
            Nothing -> do
              content <- reading (readObject reads "volumesnapshotcontents.snapshot.storage.k8s.io" Nothing (recorded ^. #snapshot . #contentName))
              for_ content $ \found -> unless (textAt ["metadata", "uid"] found == Just (recorded ^. #snapshot . #contentUid)) (refuse ("snapshot " <> name <> "'s content was replaced"))

    removableClaim namespace name uid = do
      live <- required "the claim" (readObject reads "persistentvolumeclaims" (Just namespace) name)
      unless (textAt ["metadata", "uid"] live == Just uid) (refuse ("claim " <> name <> " was replaced since it was reviewed"))
      known <- reading ((records reads ^. #claimBinding) $ uid)
      case claimVolumeName live of
        Left (Waiting _) | isNothing known -> pure ()
        Left trouble -> throwE trouble
        Right volumeName -> do
          volume <- required "the claim's volume" (readObject reads "persistentvolumes" Nothing volumeName)
          disk <- reading (readDisk reads (provisionedName (target reads) uid))
          case disk of
            -- The disk is already gone; the volume must still be the claim's own.
            Nothing -> unless (volumeName == provisionedName (target reads) uid && textAt ["spec", "claimRef", "uid"] volume == Just uid) (refuse ("claim " <> name <> " is bound to another volume"))
            Just found -> do
              binding <- except (bindClaim (target reads) (namespace, name) live volume found)
              for_ known $ \recorded -> unless (sameDisk recorded binding) (refuse ("claim " <> name <> "'s disk was replaced since it was recorded"))

    -- Network policies add up, so any other policy that allows this pod to send would
    -- undo the restore's own denial.
    isolated namespace resource = do
      policies <- reading (listObjects reads "networkpolicies.networking.k8s.io" namespace)
      let (label, value) = restoreSelector (resource ^. #owner)
          labels = Map.fromList [(label, value), ("app.kubernetes.io/managed-by", "nagare")]
          allowing =
            [ fromMaybe "an unnamed policy" (textAt ["metadata", "name"] policy)
            | policy <- policies
            , valueAt ["spec", "egress"] policy `notElem` [Null, Array mempty]
            , selects labels (valueAt ["spec", "podSelector"] policy)
            ]
      unless (null allowing) (refuse ("network policies would let the restore pod send: " <> T.intercalate ", " allowing))

    selectedPods namespace resource = do
      pods <- reading (listObjects reads "pods" namespace)
      let (label, value) = restoreSelector (resource ^. #owner)
      pure [name | pod <- pods, textAt ["metadata", "labels", label] pod == Just value, Just name <- [textAt ["metadata", "name"] pod]]

    podsMounting namespace claim = do
      pods <- reading (listObjects reads "pods" namespace)
      pure [name | pod <- pods, claim `elem` [found | volume <- arrayAt ["spec", "volumes"] pod, Just found <- [textAt ["persistentVolumeClaim", "claimName"] volume]], Just name <- [textAt ["metadata", "name"] pod]]

    liveUid kind namespace name = do
      live <- required (kind <> " " <> namespace <> "/" <> name) (readObject reads kind (Just namespace) name)
      maybe (refuse (kind <> " " <> name <> " has no UID")) pure (textAt ["metadata", "uid"] live)

    gone what check = polling (reading check >>= maybe (pure ()) (const (throwE (Waiting (what <> " still exists")))))

    polling :: Check a -> Check a
    polling check = go (polls reads)
      where
        go remaining =
          lift (runExceptT check) >>= \case
            Left (Waiting _) | remaining > 0 -> lift (pause reads) >> go (remaining - 1)
            settled -> except settled

    reviewedUid native = do
      mutation <- judge (first T.pack (eitherDecodeStrict (preparedNativeBytes native)))
      case mutationBefore mutation of
        KubernetesPresent physical _ _ _ -> pure (physicalIdentityText physical)
        KubernetesNotReady physical _ _ _ -> pure (physicalIdentityText physical)
        _ -> refuse "the review names no live object to remove"

-- | The binding a live claim has now, proved from the claim to Google's disk.
liveClaimBinding :: CsiReads -> (Text, Text) -> Check ClaimBinding
liveClaimBinding reads (namespace, name) = do
  claim <- required "the claim" (readObject reads "persistentvolumeclaims" (Just namespace) name)
  volumeName <- except (claimVolumeName claim)
  volume <- required "the claim's volume" (readObject reads "persistentvolumes" Nothing volumeName)
  disk <- required "the claim's disk" (readDisk reads volumeName)
  except (bindClaim (target reads) (namespace, name) claim volume disk)

-- | A live snapshot of this disk, proved from the snapshot to Google's copy.
liveSnapshotChain :: Purpose -> CsiReads -> (Text, Text) -> ClaimBinding -> Check SnapshotBinding
liveSnapshotChain purpose reads (namespace, name) source = do
  snapshot <- required "the snapshot" (readObject reads "volumesnapshots.snapshot.storage.k8s.io" (Just namespace) name)
  contentName <- except (snapshotContentName snapshot)
  content <- required "the snapshot's content object" (readObject reads "volumesnapshotcontents.snapshot.storage.k8s.io" Nothing contentName)
  uid <- maybe (refuse "the snapshot has no UID") pure (textAt ["metadata", "uid"] snapshot)
  provider <- required "Google's snapshot" (readGoogleSnapshot reads (provisionedName (target reads) uid))
  except (bindSnapshot purpose (target reads) (namespace, name) source snapshot content provider)

-- | A disk may grow; everything that identifies it may not change.
sameDisk :: ClaimBinding -> ClaimBinding -> Bool
sameDisk recorded found = (found & #capacityBytes .~ recorded ^. #capacityBytes) == recorded

refuse :: Text -> Check a
refuse = throwE . Refused

judge :: Either Text a -> Check a
judge = except . first Refused

reading :: IO (Either Text a) -> Check a
reading = ExceptT . fmap (first (Refused . ("a disk check could not be read: " <>)))

required :: Text -> IO (Either Text (Maybe a)) -> Check a
required what check = reading check >>= maybe (refuse (what <> " does not exist")) pure

-- | Whether a label selector selects these labels; one this cannot judge selects them.
selects :: Map Text Text -> Value -> Bool
selects labels selector =
  arrayAt ["matchExpressions"] selector /= []
    || case valueAt ["matchLabels"] selector of
      Object wanted -> and [Map.lookup (Key.toText key) labels == Just value | (key, String value) <- KM.toList wanted]
      _ -> True

valueAt :: [Text] -> Value -> Value
valueAt path value = foldl' step value path
  where
    step (Object fields) key = fromMaybe Null (KM.lookup (Key.fromText key) fields)
    step _ _ = Null

textAt :: [Text] -> Value -> Maybe Text
textAt path value = case valueAt path value of
  String text | not (T.null text) -> Just text
  _ -> Nothing

arrayAt :: [Text] -> Value -> [Value]
arrayAt path value = case valueAt path value of
  Array found -> foldr (:) [] found
  _ -> []
