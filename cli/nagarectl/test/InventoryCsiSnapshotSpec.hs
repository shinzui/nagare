-- | EP-299 M4: disk snapshots from capture to prune. The scopes are the real compilers'
-- own bytes, reviewed, saved and applied by the production planner and adapter over the
-- fake API server; the disk driver, the snapshot controller and Google are simulated here.
module InventoryCsiSnapshotSpec (inventoryCsiSnapshotTests) where

import Control.Exception (SomeException, catch, fromException, throwIO, try)
import Control.Monad (forM_, unless, void)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Foldable (toList)
import Data.Generics.Labels ()
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, addUTCTime)
import Data.Vector qualified as V
import InventoryObjectOpsSpec (fakeObjectOps)
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Render (pvcName)
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.CsiSnapshots
import Nagare.Inventory.CollectionPolicy (collectionWaves)
import Nagare.Inventory.Components.CsiSnapshots (csiDeletingSnapshotClassName, csiDriverName, csiSnapshotClassName, csiSnapshotsScopeId, csiStorageClassId, csiStorageClassName)
import Nagare.Inventory.CsiCloudAccess (csiReservationConflicts)
import Nagare.Inventory.CsiEvidence
import Nagare.Inventory.CsiPin hiding (disks)
import Nagare.Inventory.CsiPin qualified as Pin
import Nagare.Inventory.CsiPrune
import Nagare.Inventory.CsiRecords
import Nagare.Inventory.CsiRestore
import Nagare.Inventory.CsiSnapshot
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute (CloseInput (..), TransactionResult (..), applyReviewed, closeTransaction, resumeTransaction)
import Nagare.Inventory.Journal (mkTransactionId)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.Lifecycle (decideCollection, decideRetirement)
import Nagare.Inventory.Plan
import Nagare.Inventory.Status (kubernetesMembersForReview)
import Nagare.Inventory.Store
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Storage.CsiList (CsiSnapshotRow (..), csiSnapshotRows)
import Nagare.Test.World.Adversary (Adversary (..), Boundary (..), Call (..), Fault (..), newAdversary)
import Nagare.Test.World.ApiServer (ObjectKey (..), get)
import Nagare.Test.World.Kubernetes (KubeWorld, newKubeWorld, worldKubernetesAdapter)
import Nagare.Test.World.Store (faultingObjectOps)
import Test.Tasty
import Test.Tasty.HUnit

inventoryCsiSnapshotTests :: TestTree
inventoryCsiSnapshotTests =
  testGroup
    "EP-299 disk snapshots"
    [ testCase "a snapshot is captured, restored to a scratch disk, collected and pruned, and its record stays" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        recorded <- snapshotEvidence run "one"
        recorded ^. #snapshot . #providerId @?= "2"
        recorded ^. #source . #diskId @?= "1"
        restore run "back" "one" True >>= converged
        scratch <- restoreEvidence run "back"
        scratch ^. #snapshotId @?= "2"
        scratch ^. #probeSha256 @?= Just probeDigest
        assertBool "the scratch restore is on a disk of its own" (scratch ^. #scratch . #diskId /= recorded ^. #source . #diskId)
        prune run "one" >>= refusedWith "does not expire until"
        expire run
        prune run "one" >>= refusedWith "still used by standalone:csi-restore-personal-uploads-data-back"
        collectRestore run "back"
        disks run >>= (@?= 1)
        prune run "one" >>= converged
        copies run >>= (@?= 0)
        disks run >>= (@?= 1)
        scope <- acceptedScope run (snapshotScope "one")
        scopePruned scope @?= True
        Map.lookup "csi-snapshot.removed.google.id" (scopeOverrides scope) @?= Just "2"
        prune run "one" >>= refusedWith "already pruned"
        capture run "one" (ExpiresAt later) >>= refusedWith "already captured and pruned"
    , testCase "an expired snapshot starts no restore, at review or at the write" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        reviewed <- restoring run "late" "one" False
        expire run
        applied run reviewed >>= refusedWith "expired at"
        restore run "later" "one" False >>= refusedWith "expired at"
        disks run >>= (@?= 1)
    , testCase "a snapshot without an expiry is kept" $ do
        run <- deployed []
        capture run "kept" KeepUntilAsked >>= converged
        expire run
        prune run "kept" >>= refusedWith "without an expiry"
    , testCase "a snapshot deleted outside Nagare leaves Google's copy" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        modifyIORef' (world run) (#server . #objects %~ Map.filterWithKey (\key _ -> key ^. #kind /= "volumesnapshot"))
        copies run >>= (@?= 1)
    , testCase "a snapshot of the deleting class is still restored and pruned" $ do
        run <- deployed []
        let content = "volumesnapshotcontents.snapshot.storage.k8s.io"
        tamper run "volumesnapshots.snapshot.storage.k8s.io" ["spec", "volumeSnapshotClassName"] (String csiDeletingSnapshotClassName)
        tamper run content ["spec", "volumeSnapshotClassName"] (String csiDeletingSnapshotClassName)
        tamper run content ["spec", "deletionPolicy"] (String "Delete")
        capture run "one" (ExpiresAt later) >>= converged
        restore run "back" "one" False >>= converged
        collectRestore run "back"
        expire run
        prune run "one" >>= converged
        copies run >>= (@?= 0)
    , testCase "a prune releases only its own snapshot's content"
        $ forM_
          [ ("another snapshot's content", ["spec", "volumeSnapshotRef", "uid"], String "another")
          , ("a content without its finalizer", ["metadata", "finalizers"], Array mempty)
          ]
        $ \(what, path, value) -> do
          run <- deployed []
          capture run "one" (ExpiresAt later) >>= converged
          expire run
          tamper run "volumesnapshotcontents.snapshot.storage.k8s.io" path value
          prune run "one" >>= unfinished what
          Set.size . (^. #released) <$> readIORef (cloud run) >>= (@?= 0)
          copies run >>= (@?= 1)
    , testCase "a release whose reply was lost resumes to completion" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        expire run
        modifyIORef' (cloud run) (#unanswered .~ True)
        prune run "one" >>= unfinished "a release without an answer"
        copies run >>= (@?= 1)
        modifyIORef' (cloud run) (#unanswered .~ False)
        resumed run >>= converged
        copies run >>= (@?= 0)
    , testCase "a pinned snapshot is kept until it is released, and its approval stays for good" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        receipt <- receiptFor run "one"
        pin run "one" receipt >>= converged
        reserved <- acceptedScope run pinned
        csiReservationConflicts True (Map.singleton (scopeId reserved) reserved) [] @?= []
        history <- loadInventoryHistory (store run) >>= expectRight
        map (^. #status) (csiSnapshotRows start ("personal", "uploads", "data") (Map.map ((,Nothing) . snd) (historyAccepted history))) @?= ["pinned"]
        expire run
        prune run "one" >>= refusedWith "is pinned for Forge"
        change run (RetireScope pinned RetainResources :| []) decideRetirement >>= refusedWith "storage unpin-snapshot releases it"
        modifyIORef' (cloud run) (#now .~ start)
        pin run "one" (setAt ["runnerDigest"] (String "another") receipt) >>= refusedWith "one approval for good"
        unpin run >>= converged
        kept <- acceptedScope run pinned
        (pinHeld kept, pinField "approval" kept) @?= (False, Just (digestText (contentDigest (encoded receipt))))
        pin run "one" receipt >>= refusedWith "one approval for good"
        expire run
        prune run "one" >>= converged
        copies run >>= (@?= 0)
        acceptedScope run pinned >>= (@?= kept)
    , testCase "a prune reviewed before the pin deletes nothing after it" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        receipt <- receiptFor run "one"
        expire run
        reviewed <- pruning run "one"
        modifyIORef' (cloud run) (#now .~ start)
        pin run "one" receipt >>= converged
        expire run
        applied run reviewed >>= unfinished "a prune under a pin"
        copies run >>= (@?= 1)
    , testCase "a receipt for anything but the recorded snapshot is refused" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        receipt <- receiptFor run "one"
        forM_ ["namespace", "snapshot", "uid", "content", "contentUid", "driver", "storageClass", "snapshotClass", "origin", "backing"] $ \name ->
          pin run "one" (setAt [name] (String "other") receipt) >>= refusedWith ("differ from its evidence: " <> name)
        pin run "one" (setAt ["restoreBytes"] (Number 1) receipt) >>= refusedWith "differ from its evidence: restoreBytes"
        pin run "one" (setAt ["expiresAt"] (String "2026-12-25T00:00:00Z") receipt) >>= refusedWith "receipt has expired"
        pinning run "one" receipt "10G" >>= applied run >>= refusedWith "whole number of GiB"
    , testCase "anything that may hold a disk made from the snapshot, or an unread list, blocks its release" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        receiptFor run "one" >>= pin run "one" >>= converged
        scope <- acceptedScope run pinned
        let items found = Just (encoded (object ["items" .= (found :: [Value])]))
            named name = "metadata" .= object ["name" .= (name :: Text)]
            source name = object ["dataSource" .= object ["name" .= (name :: Text)]]
            request name deleted = object ([named name, "spec" .= object ["source" .= ("nagare-snap-uploads-data-one" :: Text)]] <> ["status" .= object ["deleted" .= True] | deleted])
            clear = PinDependents (items [object [named "other", "spec" .= source "another"]]) (items [request "done" True, object [named "snapshot's own", "spec" .= object []]]) (items [object ["name" .= ("elsewhere" :: Text), "sourceSnapshotId" .= ("99" :: Text)]])
        pinBlockers scope clear @?= []
        pinBlockers scope (clear & #claims .~ items [object [named "forge-1", "spec" .= source "nagare-snap-uploads-data-one"]]) @?= ["claim forge-1"]
        pinBlockers scope (clear & #requests .~ items [request "forge-1" False]) @?= ["unfinished request forge-1"]
        pinBlockers scope (clear & #disks .~ items [object ["name" .= ("pvc-1" :: Text), "sourceSnapshotId" .= ("2" :: Text)]]) @?= ["disk pvc-1"]
        pinBlockers scope (PinDependents Nothing (Just "[]") Nothing) @?= ["claims could not be listed", "Kotei's requests could not be read", "Google disks could not be listed"]
    , testCase "retirement and collection never remove a snapshot" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        change run (RetireScope (snapshotScope "one") RetainResources :| []) decideRetirement >>= refusedWith "storage prune-snapshot"
        copies run >>= (@?= 1)
    , testCase "a source replaced between review and write is refused"
        $ forM_
          [ ("the claim", "persistentvolumeclaims", ["metadata", "uid"], String "another")
          , ("the volume's holder", "persistentvolumes", ["spec", "claimRef", "uid"], String "another")
          , ("the driver", "persistentvolumes", ["spec", "csi", "driver"], String "other.example")
          , ("the disk's project", "persistentvolumes", ["spec", "csi", "volumeHandle"], String "projects/other/zones/us-central1-a/disks/x")
          , ("a disk of the same name", "disk", ["id"], String "99")
          ]
        $ \(what, kind, path, value) -> do
          run <- deployed []
          reviewed <- capturing run "one" KeepUntilAsked
          tamper run kind path value
          applied run reviewed >>= unfinished what
          copies run >>= (@?= 0)
    , testCase "forged content or a foreign Google snapshot is never accepted"
        $ forM_
          [ ("the content's snapshot", "volumesnapshotcontents.snapshot.storage.k8s.io", ["spec", "volumeSnapshotRef", "uid"], String "another")
          , ("the content's disk", "volumesnapshotcontents.snapshot.storage.k8s.io", ["spec", "source", "volumeHandle"], String "projects/p/zones/z/disks/x")
          , ("a content that would delete the copy", "volumesnapshotcontents.snapshot.storage.k8s.io", ["spec", "deletionPolicy"], String "Delete")
          , ("the content's handle", "volumesnapshotcontents.snapshot.storage.k8s.io", ["status", "snapshotHandle"], String "projects/project/global/snapshots/x")
          , ("Google's source disk", "snapshot", ["sourceDiskId"], String "99")
          , ("another region", "snapshot", ["storageLocations"], Array (V.fromList [String "us-central1", String "us"]))
          , ("an unfinished copy", "snapshot", ["status"], String "UPLOADING")
          ]
        $ \(what, kind, path, value) -> do
          run <- deployed []
          tamper run kind path value
          capture run "one" KeepUntilAsked >>= unfinished what
          untampered run
          resumed run >>= converged
          copies run >>= (@?= 1)
    , testCase "a restore refuses a replaced snapshot, a scratch disk of another origin, and an open network" $ do
        run <- deployed []
        capture run "one" KeepUntilAsked >>= converged
        tamper run "snapshot" ["id"] (String "99")
        restore run "a" "one" False >>= refusedWith "replaced since it was captured"
        untampered run
        permit run
        restore run "b" "one" False >>= refusedWith "would let the restore pod send: open"
        untampered run
        tamper run "disk" ["sourceSnapshotId"] (String "99")
        restore run "c" "one" False >>= unfinished "a scratch disk of another origin"
    , testCase "a read that is denied stops, and nothing is written" $ do
        run <- deployed []
        reviewed <- capturing run "one" KeepUntilAsked
        modifyIORef' (cloud run) (#denied .~ Set.singleton "disk")
        applied run reviewed >>= refusedWith "could not be read"
        copies run >>= (@?= 0)
    , testCase "a prune whose Google copy outlives the object stops, then resumes to completion" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        expire run
        modifyIORef' (cloud run) (#lingering .~ True)
        prune run "one" >>= unfinished "a lingering copy"
        copies run >>= (@?= 1)
        modifyIORef' (cloud run) (#lingering .~ False)
        resumed run >>= converged
        copies run >>= (@?= 0)
    , testCase "a lost reply at any write resumes to one snapshot and one scratch disk" $
        -- Three writes deploy the application; the snapshot and the restore's three follow.
        forM_ [4 .. 7] $ \ordinal -> do
          run <- deployed [(Boundary MutateCall ordinal, LostAcknowledgement)]
          let settle result = case result of
                Right (Converged _) -> pure ()
                Right _ -> resumed run >>= converged
                Left reason -> assertFailure (T.unpack reason)
          capture run "one" KeepUntilAsked >>= settle
          restore run "back" "one" False >>= settle
          copies run >>= (@?= 1)
          disks run >>= (@?= 2)
    , testCase "a store fault at any write ends in one snapshot, one scratch disk and one prune" $ do
        let journey faults = do
              run <- deployed faults
              modifyIORef' (adversary run) (\armed -> armed {storeArmed = True})
              settled run (capture run "one" (ExpiresAt later))
              rebound run (snapshotScope "one")
              settled run (restore run "back" "one" False)
              rebound run (restoreScope "back")
              copies run >>= (@?= 1)
              disks run >>= (@?= 2)
              modifyIORef' (adversary run) (\armed -> armed {storeArmed = False})
              collectRestore run "back"
              expire run
              modifyIORef' (adversary run) (\armed -> armed {storeArmed = True})
              settled run (pruneOnce run "one")
              copies run >>= (@?= 0)
              disks run >>= (@?= 1)
              Map.findWithDefault 0 StorePutCall . counts <$> readIORef (adversary run)
        writes <- journey []
        forM_ [(ordinal, fault) | (ordinal, fault) <- zip [1 .. writes] (cycle [PutRefused, PutLandedUnacknowledged, CrashAfterStorePut, CrashBeforeStorePut])] $ \(ordinal, fault) ->
          void (journey [(Boundary StorePutCall ordinal, fault)]) `catch` \(failed :: HUnitFailure) -> assertFailure (show fault <> " at write " <> show ordinal <> ": " <> show failed)
    , testCase "a prune that stopped before its delete is closed, then pruned again" $ do
        -- Three writes deploy the application and one captures; the fifth is the delete.
        run <- deployed [(Boundary MutateCall 5, RefusedBeforeEffect)]
        capture run "one" (ExpiresAt later) >>= converged
        expire run
        prune run "one" >>= unfinished "a refused delete"
        closed run
        copies run >>= (@?= 1)
        prune run "one" >>= converged
        copies run >>= (@?= 0)
    , testCase "a snapshot expires at its instant, not before it" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        modifyIORef' (cloud run) (#now .~ addUTCTime (-1) later)
        prune run "one" >>= refusedWith "does not expire until"
        restore run "back" "one" False >>= converged
        expire run
        restore run "late" "one" False >>= refusedWith "expired at"
    , testCase "the list names each copy's state, age, expiry, size and restores" $ do
        run <- deployed []
        capture run "one" (ExpiresAt later) >>= converged
        restore run "back" "one" False >>= converged
        history <- loadInventoryHistory (store run) >>= expectRight
        recorded <- snapshotEvidence run "one"
        let listedAt time evidence' = csiSnapshotRows time ("personal", "uploads", "data") (Map.map ((,evidence') . snd) (historyAccepted history))
            created = recorded & #snapshot . #createdAt .~ "2026-12-24T00:00:00Z"
        listedAt start (Just created) @?= [CsiSnapshotRow {snapshotId = "one", status = "ready", age = "24h", expiry = "2026-12-25T01:00:00Z", size = "10Gi", restores = ["standalone:csi-restore-personal-uploads-data-back"]}]
        map (\row -> (row ^. #status, row ^. #age, row ^. #expiry)) (listedAt later Nothing) @?= [("unfinished", "-", "2026-12-25T01:00:00Z (expired)")]
        csiSnapshotRows start ("personal", "other", "data") (Map.map ((,Nothing) . snd) (historyAccepted history)) @?= []
    , testCase "a claim that is still mounted keeps its disk" $ do
        run <- deployed []
        capture run "one" KeepUntilAsked >>= converged
        restore run "back" "one" False >>= converged
        change run (RetireScope (restoreScope "back") RetainResources :| []) decideRetirement >>= converged
        modifyIORef' (cloud run) (#pods .~ [pod "reader" (ok (scratchClaim "back"))])
        members <- readIORef (known run)
        let collect kind = [resource ^. #identity | (resource, _) <- Map.elems members, resource ^. #owner == restoreScope "back", Kubernetes _ _ found _ _ <- [resource ^. #address], nameText found == kind]
        change run (NE.fromList (map CollectRetained (collect "job"))) decideCollection >>= converged
        change run (NE.fromList (map CollectRetained (collect "persistentvolumeclaim"))) decideCollection >>= refusedWith "still mounted by reader"
        disks run >>= (@?= 2)
    , testCase "a restore's size covers both the source disk and the snapshot" $ do
        quantityBytes "10Gi" @?= Just 10737418240
        quantityBytes "10G" @?= Just 10000000000
        map quantityBytes ["1.5Gi", "10Xi", ""] @?= [Nothing, Nothing, Nothing]
        map wholeGibibytes [10737418240, 10737418241] @?= ["10Gi", "11Gi"]
    ]

-- * The run

type Members = Map ResourceId (ManagedResource, ByteString)

data Run = Run
  { store :: !InventoryStore
  , world :: !(IORef KubeWorld)
  , adversary :: !(IORef Adversary)
  , cloud :: !(IORef Cloud)
  , known :: !(IORef Members)
  }

-- | What the driver and Google hold: a volume and disk per bound claim UID, a copy per
-- snapshot UID.
data Cloud = Cloud
  { volumes :: !(Map Text Volume)
  , captured :: !(Map Text Copy)
  , nextId :: !Int
  , now :: !UTCTime
  , tampered :: ![(Text, [Text], Value)]
  , denied :: !(Set.Set Text)
  , released :: !(Set.Set Text)
  -- ^ The snapshot UIDs whose content was let go, which a prune does before its delete.
  , unanswered :: !Bool
  , lingering :: !Bool
  , open :: !Bool
  , pods :: ![Value]
  }
  deriving stock (Generic)

data Volume = Volume {claim :: !Text, disk :: !Int, origin :: !(Maybe Int)}
  deriving stock (Generic)

data Copy = Copy {name :: !Text, number :: !Int, from :: !Int, handle :: !Text}
  deriving stock (Generic)

start, later :: UTCTime
start = read "2026-12-25 00:00:00 UTC"
later = addUTCTime 3600 start

expire :: Run -> IO ()
expire run = modifyIORef' (cloud run) (#now .~ later)

permit :: Run -> IO ()
permit run = modifyIORef' (cloud run) (#open .~ True)

tamper :: Run -> Text -> [Text] -> Value -> IO ()
tamper run kind path value = modifyIORef' (cloud run) (#tampered %~ ((kind, path, value) :))

untampered :: Run -> IO ()
untampered run = modifyIORef' (cloud run) ((#tampered .~ []) . (#open .~ False))

disks, copies :: Run -> IO Int
disks run = settleCloud run >> Map.size . (^. #volumes) <$> readIORef (cloud run)
copies run = settleCloud run >> Map.size . (^. #captured) <$> readIORef (cloud run)

target' :: CsiTarget
target' = CsiTarget {project = "project", zone = "us-central1-a", region = "us-central1", prefix = "nagare-csi-ctx"}

-- | The driver and the snapshot controller each act once on what the API server holds.
settleCloud :: Run -> IO ()
settleCloud run = do
  server <- (^. #server) <$> readIORef (world run)
  let held kind = [(key, value) | key <- Map.keys (server ^. #objects), key ^. #kind == kind, Just value <- [get False key server]]
      uidOf value = fromMaybe "" (textAt ["metadata", "uid"] value)
      mounted = [found | kind <- ["deployment", "job"], (_, value) <- held kind, volume <- arrayAt ["spec", "template", "spec", "volumes"] value, Just found <- [textAt ["persistentVolumeClaim", "claimName"] volume]]
      claims = [(key ^. #name, uidOf value, textAt ["spec", "dataSource", "name"] value) | (key, value) <- held "persistentvolumeclaim"]
      snapshots = [(key ^. #name, uidOf value, textAt ["spec", "source", "persistentVolumeClaimName"] value) | (key, value) <- held "volumesnapshot"]
      bind state (claimName, uid, source)
        | claimName `elem` mounted && Map.notMember uid (state ^. #volumes) =
            let origin = source >>= \wanted -> listToMaybe' [copy ^. #number | copy <- Map.elems (state ^. #captured), copy ^. #name == wanted]
             in state & #volumes %~ Map.insert uid (Volume claimName (state ^. #nextId) origin) & #nextId %~ (+ 1)
        | otherwise = state
      copy state (snapshotName, uid, source)
        | Map.notMember uid (state ^. #captured)
        , (claimUid, volume) : _ <- [entry | entry@(_, volume) <- Map.toList (state ^. #volumes), Just (volume ^. #claim) == source] =
            state & #captured %~ Map.insert uid (Copy snapshotName (state ^. #nextId) (volume ^. #disk) (diskHandle claimUid)) & #nextId %~ (+ 1)
        | otherwise = state
      collect state
        | state ^. #lingering = state
        | otherwise = state & #volumes %~ (`Map.restrictKeys` Set.fromList [uid | (_, uid, _) <- claims]) & #captured %~ Map.filterWithKey (\uid _ -> uid `elem` [live | (_, live, _) <- snapshots] || Set.notMember uid (state ^. #released))
  modifyIORef' (cloud run) (\state -> collect (foldl' copy (foldl' bind state claims) snapshots))

listToMaybe' :: [a] -> Maybe a
listToMaybe' = \case
  found : _ -> Just found
  [] -> Nothing

diskHandle :: Text -> Text
diskHandle uid = "projects/project/zones/us-central1-a/disks/" <> provisionedName target' uid

csiReads :: Run -> CsiReads
csiReads run =
  CsiReads
    { target = target'
    , readObject = \kind namespace name -> answered kind $ \state server -> case kind of
        "persistentvolumeclaims" -> bound state <$> get False (ObjectKey "" "persistentvolumeclaim" namespace name) server
        "persistentvolumes" -> listToMaybe' [volumeValue uid volume | (uid, volume) <- Map.toList (state ^. #volumes), provisionedName target' uid == name]
        "volumesnapshots.snapshot.storage.k8s.io" -> get False (ObjectKey "snapshot.storage.k8s.io" "volumesnapshot" namespace name) server
        "volumesnapshotcontents.snapshot.storage.k8s.io" -> listToMaybe' [contentValue (Set.member uid (state ^. #released)) uid copy | (uid, copy) <- Map.toList (state ^. #captured), "snapcontent-" <> uid == name]
        "volumesnapshotclasses.snapshot.storage.k8s.io" -> Just (object ["driver" .= csiDriverName, "deletionPolicy" .= ("Retain" :: Text), "parameters" .= object ["storage-locations" .= ("us-central1" :: Text)]])
        "jobs.batch" -> get False (ObjectKey "batch" "job" namespace name) server
        _ -> Nothing
    , listObjects = \kind namespace -> do
        settleCloud run
        state <- readIORef (cloud run)
        server <- (^. #server) <$> readIORef (world run)
        let listed found = [value | key <- Map.keys (server ^. #objects), key ^. #kind == found, key ^. #namespace == Just namespace, Just value <- [get False key server]]
        pure . Right $ case kind of
          "persistentvolumeclaims" -> listed "persistentvolumeclaim"
          "networkpolicies.networking.k8s.io" -> listed "networkpolicy" <> [object ["metadata" .= object ["name" .= ("open" :: Text)], "spec" .= object ["podSelector" .= object [], "egress" .= [object []]]] | state ^. #open]
          "pods" -> state ^. #pods
          _ -> []
    , readDisk = \name -> answered "disk" $ \state _ -> listToMaybe' [diskValue uid volume | (uid, volume) <- Map.toList (state ^. #volumes), provisionedName target' uid == name]
    , readGoogleSnapshot = \name -> answered "snapshot" $ \state _ -> listToMaybe' [copyValue uid copy | (uid, copy) <- Map.toList (state ^. #captured), provisionedName target' uid == name]
    , releaseContent = \_ uid -> do
        modifyIORef' (cloud run) (#released %~ Set.insert (T.drop (T.length "content-") uid))
        lost <- (^. #unanswered) <$> readIORef (cloud run)
        pure (if lost then Left "no answer" else Right ())
    , readJobReport = \resource _ -> do
        members <- readIORef (known run)
        pure . Right . either (error . show) id . canonicalValue . object $
          ("version" .= (1 :: Int)) : ["probe" .= probeDigest | Just (_, bytes) <- [Map.lookup resource members], ok (restorePins bytes) ^. #verifyProbe]
    , records = storedCsiRecords (store run)
    , clock = (^. #now) <$> readIORef (cloud run)
    , pause = pure ()
    , polls = 2
    }
  where
    answered kind found = do
      settleCloud run
      state <- readIORef (cloud run)
      server <- (^. #server) <$> readIORef (world run)
      pure $
        if Set.member kind (state ^. #denied)
          then Left "denied"
          else Right (foldr (\(_, path, value) -> setAt path value) <$> found state server <*> pure [entry | entry@(changed, _, _) <- state ^. #tampered, changed == kind])
    bound state value = case Map.lookup (fromMaybe "" (textAt ["metadata", "uid"] value)) (state ^. #volumes) of
      Just _ -> setAt ["status", "phase"] (String "Bound") (setAt ["spec", "volumeName"] (String (provisionedName target' (fromMaybe "" (textAt ["metadata", "uid"] value)))) value)
      Nothing -> value
    volumeValue uid volume =
      object
        [ "metadata" .= object ["name" .= provisionedName target' uid, "uid" .= ("pv-" <> uid)]
        , "spec"
            .= object
              [ "claimRef" .= object ["namespace" .= ("personal" :: Text), "name" .= (volume ^. #claim), "uid" .= uid]
              , "csi" .= object ["driver" .= csiDriverName, "volumeHandle" .= diskHandle uid]
              , "storageClassName" .= csiStorageClassName
              , "capacity" .= object ["storage" .= ("10Gi" :: Text)]
              ]
        ]
    diskValue uid volume =
      object
        ( ["name" .= provisionedName target' uid, "id" .= number' (volume ^. #disk), "selfLink" .= ("https://www.googleapis.com/compute/v1/" <> diskHandle uid)]
            <> ["sourceSnapshotId" .= number' source | Just source <- [volume ^. #origin]]
        )
    contentValue gone uid copy =
      object
        [ "metadata" .= object (["name" .= ("snapcontent-" <> uid), "uid" .= ("content-" <> uid), "finalizers" .= ["bound" :: Text]] <> ["deletionTimestamp" .= ("2026-12-25T01:00:00Z" :: Text) | gone])
        , "spec"
            .= object
              [ "volumeSnapshotRef" .= object ["namespace" .= ("personal" :: Text), "name" .= (copy ^. #name), "uid" .= uid]
              , "driver" .= csiDriverName
              , "deletionPolicy" .= (if gone then "Delete" else "Retain" :: Text)
              , "volumeSnapshotClassName" .= csiSnapshotClassName
              , "source" .= object ["volumeHandle" .= (copy ^. #handle)]
              ]
        , "status" .= object ["readyToUse" .= True, "snapshotHandle" .= copyHandle uid, "restoreSize" .= (10737418240 :: Int)]
        ]
    copyHandle uid = "projects/project/global/snapshots/" <> provisionedName target' uid
    copyValue uid copy =
      object
        [ "name" .= provisionedName target' uid
        , "id" .= number' (copy ^. #number)
        , "selfLink" .= ("https://www.googleapis.com/compute/v1/" <> copyHandle uid)
        , "sourceDiskId" .= number' (copy ^. #from)
        , "storageLocations" .= ["us-central1" :: Text]
        , "status" .= ("READY" :: Text)
        ]
    number' = T.pack . show

probeDigest :: Text
probeDigest = T.replicate 64 "a"

pod :: Text -> Text -> Value
pod name claim = object ["metadata" .= object ["name" .= name], "spec" .= object ["volumes" .= [object ["persistentVolumeClaim" .= object ["claimName" .= claim]]]]]

-- * Reviews

-- | An application with one volume on its own disk, deployed over the platform's class.
deployed :: [(Boundary, Fault)] -> IO Run
deployed faults = do
  faulty <- newAdversary faults
  base <- fakeObjectOps
  store' <- newObjectStore (faultingObjectOps faulty base) fixtureBinding "csi-snapshots" Nothing >>= expectRight
  _ <- initializeStore store' fixtureBinding "csi-snapshots" >>= expectRight
  run <-
    Run store'
      <$> newKubeWorld Set.empty
      <*> pure faulty
      <*> newIORef (Cloud Map.empty Map.empty 1 start [] Set.empty Set.empty False False False [])
      <*> newIORef Map.empty
  modifyIORef' (known run) (Map.union (snd platform <> snd application))
  change run (ReplaceScope (fst platform) :| []) noDecisions >>= converged
  change run (ReplaceScope (fst application) :| []) noDecisions >>= converged
  pure run

noDecisions :: CompositionCandidate -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) LifecycleDecisions
noDecisions _ _ _ = Right noLifecycleDecisions

clusterId' :: ResourceId
clusterId' = mintResourceId (ok (mkScopeId Platform "kubernetes")) (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))

platform, application :: (ScopeDeclaration, Members)
platform = scoped csiSnapshotsScopeId [bound]
  where
    bound =
      member csiSnapshotsScopeId (csiStorageClassId clusterId') [] $
        object
          [ "apiVersion" .= ("storage.k8s.io/v1" :: Text)
          , "kind" .= ("StorageClass" :: Text)
          , "metadata" .= object ["name" .= csiStorageClassName]
          , "provisioner" .= csiDriverName
          , "volumeBindingMode" .= ("WaitForFirstConsumer" :: Text)
          , "parameters" .= object ["type" .= ("pd-balanced" :: Text), "csi.storage.k8s.io/fstype" .= ("ext4" :: Text)]
          ]
application = scoped owner [claim, workload]
  where
    owner = ok (mkScopeId Application "uploads")
    named role = mintResourceId owner (ok (mkLogicalKey "uploads")) (ok (mkName role))
    claim =
      member owner (named "claim") [csiStorageClassId clusterId'] $
        object
          [ "apiVersion" .= ("v1" :: Text)
          , "kind" .= ("PersistentVolumeClaim" :: Text)
          , "metadata" .= object ["name" .= pvcName "uploads" "data", "namespace" .= ("personal" :: Text)]
          , "spec" .= object ["accessModes" .= ["ReadWriteOnce" :: Text], "storageClassName" .= csiStorageClassName, "resources" .= object ["requests" .= object ["storage" .= ("10Gi" :: Text)]]]
          ]
    workload =
      member owner (named "worker") [named "claim"] $
        object
          [ "apiVersion" .= ("apps/v1" :: Text)
          , "kind" .= ("Deployment" :: Text)
          , "metadata" .= object ["name" .= ("uploads" :: Text), "namespace" .= ("personal" :: Text)]
          , "spec"
              .= object
                [ "selector" .= object ["matchLabels" .= object ["app" .= ("uploads" :: Text)]]
                , "template"
                    .= object
                      [ "metadata" .= object ["labels" .= object ["app" .= ("uploads" :: Text)]]
                      , "spec" .= object ["containers" .= [object ["name" .= ("app" :: Text), "image" .= ("example@sha256:" <> T.replicate 64 "a")]], "volumes" .= [object ["name" .= ("data" :: Text), "persistentVolumeClaim" .= object ["claimName" .= pvcName "uploads" "data"]]]]
                      ]
                ]
          ]

scoped :: ScopeId -> [(ManagedResource, ByteString)] -> (ScopeDeclaration, Members)
scoped owner found =
  ( ok (mkScopeDeclaration owner [ResourceBundle (map (Managed . fst) found) [] [] [] [] []])
  , Map.fromList [(resource ^. #identity, (resource, bytes)) | (resource, bytes) <- found]
  )

member :: ScopeId -> ResourceId -> [ResourceId] -> Value -> (ManagedResource, ByteString)
member owner identity needed native =
  first (#dependencies .~ map OrderedAfter needed) . ok $
    bindKubernetesObject
      KubernetesInput
        { resourceId = identity
        , ownerScope = owner
        , clusterId = clusterId'
        , inputObject = native
        , objectDigest = contentDigest (ok (canonicalValue native))
        , lifecyclePolicy = Retain
        , inputDataPolicy = Stateless
        , inputSensitivity = Private
        , sourceLocation = SourceLocation "test" "csi"
        }

snapshotScope, restoreScope :: Text -> ScopeId
snapshotScope identity = ok (mkScopeId Standalone ("csi-snapshot-personal-uploads-data-" <> identity))
restoreScope identity = ok (mkScopeId Standalone ("csi-restore-personal-uploads-data-" <> identity))

scratchClaim :: Text -> Either Text Text
scratchClaim identity = Right ("nagare-csi-restore-uploads-data-" <> identity)

type Reviewed = Either Text (ReviewedPlan, AdapterRegistry)

capturing :: Run -> Text -> SnapshotExpiry -> IO Reviewed
capturing run identity expiry = do
  (revision, source) <- accepted run (scopeId (fst application))
  headValue <- readHead (store run) >>= expectRight >>= maybe (assertFailure "no head") pure
  let claim = ok (mkResourceIdOf "claim")
      uid = maybe "" physicalIdentityText (Map.lookup claim (headIncarnations headValue))
  binding <- (records (csiReads run) ^. #claimBinding) uid >>= expectRight >>= maybe (assertFailure "the first disk binding was not recorded") pure
  let (scope, members) =
        ok $
          compileCsiSnapshotScope
            CsiSnapshotRequest
              { app = "uploads"
              , volume = "data"
              , namespace = "personal"
              , snapshotId = identity
              , expiry = expiry
              , sourceRevision = revision
              , binding = binding
              , target = target'
              , location = SourceLocation "test" "snapshot"
              }
            source
  modifyIORef' (known run) (Map.union members)
  savedReview run (ReplaceScope scope :| []) noDecisions
  where
    mkResourceIdOf role = Right (mintResourceId (scopeId (fst application)) (ok (mkLogicalKey "uploads")) (ok (mkName role))) :: Either Text ResourceId

capture :: Run -> Text -> SnapshotExpiry -> IO Outcome
capture run identity expiry = capturing run identity expiry >>= applied run

restoring :: Run -> Text -> Text -> Bool -> IO Reviewed
restoring run identity snapshot probe = do
  (revision, source) <- accepted run (snapshotScope snapshot)
  recorded <- snapshotEvidence run snapshot
  let (scope, members) =
        ok (compileCsiRestoreScope CsiRestoreRequest {restoreId = identity, snapshotRevision = revision, record = recorded, verifyProbe = probe, location = SourceLocation "test" "restore"} source)
  modifyIORef' (known run) (Map.union members)
  savedReview run (ReplaceScope scope :| []) noDecisions

restore :: Run -> Text -> Text -> Bool -> IO Outcome
restore run identity snapshot probe = restoring run identity snapshot probe >>= applied run

pinned :: ScopeId
pinned = ok (mkScopeId Standalone "csi-pin-personal-nagare-snap-uploads-data-one")

-- | What Kotei's publisher writes about one captured snapshot.
receiptFor :: Run -> Text -> IO Value
receiptFor run identity = do
  recorded <- snapshotEvidence run identity
  let bound = recorded ^. #snapshot
      sha256 = digestText . contentDigest . TE.encodeUtf8
  pure $
    object
      [ "version" .= (1 :: Int)
      , "runnerDigest" .= ("runner" :: Text)
      , "manifest" .= T.replicate 64 "b"
      , "namespace" .= ("personal" :: Text)
      , "snapshot" .= ("nagare-snap-uploads-data-" <> identity)
      , "uid" .= (bound ^. #snapshotUid)
      , "content" .= (bound ^. #contentName)
      , "contentUid" .= (bound ^. #contentUid)
      , "driver" .= csiDriverName
      , "storageClass" .= csiStorageClassName
      , "snapshotClass" .= csiSnapshotClassName
      , "origin" .= sha256 (recorded ^. #source . #volumeHandle)
      , "backing" .= sha256 (bound ^. #snapshotHandle)
      , "restoreBytes" .= (bound ^. #restoreBytes)
      , "expiresAt" .= ("2026-12-26T00:00:00Z" :: Text)
      ]

encoded :: Value -> ByteString
encoded = ok . canonicalValue

pinning :: Run -> Text -> Value -> Text -> IO Reviewed
pinning run identity receipt quantum = do
  source <- acceptedScope run (snapshotScope identity)
  recorded <- snapshotEvidence run identity
  time <- (^. #now) <$> readIORef (cloud run)
  case compileCsiPinScope CsiPinRequest {receipt = encoded receipt, quantum = quantum, record = recorded, now = time, location = SourceLocation "test" "pin"} source of
    Left errors -> pure (Left (shown errors))
    Right (scope, members) -> do
      modifyIORef' (known run) (Map.union members)
      savedReview run (ReplaceScope scope :| []) noDecisions

pin :: Run -> Text -> Value -> IO Outcome
pin run identity receipt = pinning run identity receipt "10Gi" >>= applied run

unpin :: Run -> IO Outcome
unpin run = do
  (scope, members) <- ok . releasedPinScope (SourceLocation "test" "unpin") <$> acceptedScope run pinned
  modifyIORef' (known run) (Map.union members)
  change run (ReplaceScope scope :| []) noDecisions

prune :: Run -> Text -> IO Outcome
prune run identity = pruning run identity >>= applied run

pruning :: Run -> Text -> IO Reviewed
pruning run identity = do
  history <- loadInventoryHistory (store run) >>= expectRight
  now <- (^. #now) <$> readIORef (cloud run)
  recorded <- case Map.lookup (snapshotScope identity) (historyAccepted history) of
    Just (_, scope) | not (scopePruned scope) -> Just <$> snapshotEvidence run identity
    _ -> pure Nothing
  case pruneChanges now history (snapshotScope identity) recorded of
    Left reason -> pure (Left reason)
    Right changes -> savedReview run changes decidePrune

collectRestore :: Run -> Text -> IO ()
collectRestore run identity = do
  change run (RetireScope (restoreScope identity) RetainResources :| []) decideRetirement >>= converged
  members <- readIORef (known run)
  let mine = [resource | (resource, _) <- Map.elems members, resource ^. #owner == restoreScope identity]
  forM_ (collectionWaves mine) $ \wave -> change run (NE.fromList (map CollectRetained wave)) decideCollection >>= converged

type Outcome = Either Text TransactionResult

change :: Run -> NonEmpty ScopeChange -> (CompositionCandidate -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) LifecycleDecisions) -> IO Outcome
change run changes decide = savedReview run changes decide >>= applied run

-- | Compose, observe, decide, prepare and publish one review, as a command's save does. A
-- refusal at any step is its text.
savedReview :: Run -> NonEmpty ScopeChange -> (CompositionCandidate -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) LifecycleDecisions) -> IO Reviewed
savedReview run changes decide = do
  history <- loadInventoryHistory (store run) >>= expectRight
  let base = Map.map (\(revision, scope) -> (revisionGeneration revision, scope)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding base (historyReservations history))) changes)
  case snapshotScopesAdmit (fmap snd (historyAccepted history)) (toList changes) of
    Left reason -> pure (Left reason)
    Right () -> do
      planning <- loadInventoryPlanningHistory (store run) candidate >>= expectRight
      members <- readIORef (known run)
      registry <- registryFor run members
      observations <- observeWithRegistry registry (requirementsByExecutor (observationRequirements candidate planning)) >>= expectRight
      before <- readStoreSnapshot (store run) >>= expectRight
      case decide candidate planning observations >>= \decisions -> planChanges candidate decisions planning observations of
        Left errors -> pure (Left (shown errors))
        Right proposal ->
          prepareReview registry before proposal >>= \case
            Left errors -> pure (Left (shown errors))
            Right review ->
              publishReview (store run) review >>= \case
                Left failed -> pure (Left (shown failed))
                Right _ -> do
                  snapshot <- readStoreSnapshot (store run) >>= expectRight
                  reviewed <- either (assertFailure . show . NE.toList) pure (verifyReview snapshot review)
                  reviewMembers <- kubernetesMembersForReview (store run) review members >>= expectRight
                  executor <- registryFor run reviewMembers
                  pure (Right (reviewed, executor))

registryFor :: Run -> Members -> IO AdapterRegistry
registryFor run members = do
  adapter <- worldKubernetesAdapter (fixtureBinding ^. #identity) members (world run) (adversary run)
  pure (ok (mkAdapterRegistry [guardCsiSnapshots (csiReads run) members adapter]))

applied :: Run -> Reviewed -> IO Outcome
applied run = \case
  Left reason -> pure (Left reason)
  Right (reviewed, registry) -> first shown <$> applyReviewed (store run) registry reviewed

-- | Drive one step to convergence as an operator does: resume what is open, else review again.
settled :: Run -> IO Outcome -> Assertion
settled run step = attempt (4 :: Int) "" step
  where
    attempt 0 stopped _ = assertFailure ("the step never converged: " <> stopped)
    attempt left _ action =
      try action >>= \case
        Right (Right (Converged _)) -> pure ()
        Right other -> again left (show other)
        Left (failed :: SomeException)
          | Just (_ :: HUnitFailure) <- fromException failed -> throwIO failed
          | otherwise -> again left (show failed)
    again left stopped = do
      open <- (>>= headActiveTransaction) <$> (readHead (store run) >>= expectRight)
      attempt (left - 1) stopped (if isJust open then resumed run else step)

-- | A write whose reply died with its process leaves its member without a recorded
-- incarnation (ADR 27); a reviewed rebind is the exit, for these kinds too.
rebound :: Run -> ScopeId -> Assertion
rebound run owner = do
  scope <- acceptedScope run owner
  recorded <- maybe Map.empty headIncarnations <$> (readHead (store run) >>= expectRight)
  let missing = [resource ^. #identity | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations, Map.notMember (resource ^. #identity) recorded]
      decide candidate history observations =
        validateLifecycleDecisions candidate history observations $
          [LifecycleProposal resource ApproveRebind (lifecycleObservationDigest fixtureBinding resource fact) | resource <- missing, Just fact <- [Map.lookup resource (observationMap observations)]]
  unless (null missing) (settled run (change run (ReplaceScope scope :| []) decide))

-- | A prune whose completion was lost to the caller is already done.
pruneOnce :: Run -> Text -> IO Outcome
pruneOnce run identity =
  prune run identity >>= \case
    Left reason | "already pruned" `T.isInfixOf` reason -> pure (Right (Converged (ok (mkTransactionId ("tx-" <> T.replicate 64 "0")))))
    other -> pure other

closed :: Run -> Assertion
closed run = do
  transaction <- readHead (store run) >>= expectRight >>= maybe (assertFailure "no transaction is open") pure . (>>= headActiveTransaction)
  registry <- readIORef (known run) >>= registryFor run
  void (closeTransaction (store run) registry (CloseInput (ok (mkTransactionId transaction)) (ok (mkContentDigest (T.drop 3 transaction))) False Nothing) >>= expectRight)

-- | Resume the open transaction with a fresh adapter, as a new process does.
resumed :: Run -> IO Outcome
resumed run = do
  headValue <- readHead (store run) >>= expectRight
  case headValue >>= headActiveTransaction of
    Nothing -> assertFailure "no transaction is open"
    Just transaction -> do
      members <- readIORef (known run)
      registry <- registryFor run members
      first shown <$> resumeTransaction (store run) registry (ok (mkTransactionId transaction))

converged :: Outcome -> Assertion
converged = \case
  Right (Converged _) -> pure ()
  other -> assertFailure ("the review did not converge: " <> show other)

refusedWith :: Text -> Outcome -> Assertion
refusedWith wanted = \case
  Right (Converged _) -> assertFailure ("converged instead of refusing: " <> T.unpack wanted)
  other -> assertBool (show other) (wanted `T.isInfixOf` T.pack (show other))

unfinished :: Text -> Outcome -> Assertion
unfinished what = \case
  Right (Converged _) -> assertFailure (T.unpack what <> " was accepted")
  _ -> pure ()

accepted :: Run -> ScopeId -> IO (ScopeRevision, ScopeDeclaration)
accepted run scope = do
  history <- loadInventoryHistory (store run) >>= expectRight
  maybe (assertFailure (T.unpack (scopeIdText scope) <> " is not accepted")) pure (Map.lookup scope (historyAccepted history))

acceptedScope :: Run -> ScopeId -> IO ScopeDeclaration
acceptedScope run scope = snd <$> accepted run scope

snapshotEvidence :: Run -> Text -> IO SnapshotRecord
snapshotEvidence run identity = evidence run "volumesnapshot" ("nagare-snap-uploads-data-" <> identity) (records (csiReads run) ^. #snapshotRecord)

restoreEvidence :: Run -> Text -> IO RestoreRecord
restoreEvidence run identity = evidence run "job" ("nagare-csi-verify-uploads-data-" <> identity) (records (csiReads run) ^. #restoreRecord)

evidence :: Run -> Text -> Text -> (Text -> IO (Either Text (Maybe a))) -> IO a
evidence run kind name load = do
  server <- (^. #server) <$> readIORef (world run)
  case [uid | (key, _) <- Map.toList (server ^. #objects), key ^. #kind == kind, key ^. #name == name, Just value <- [get False key server], Just uid <- [textAt ["metadata", "uid"] value]] of
    [uid] -> load uid >>= expectRight >>= maybe (assertFailure (T.unpack name <> " has no evidence")) pure
    _ -> assertFailure (T.unpack name <> " is not live")

-- * JSON

setAt :: [Text] -> Value -> Value -> Value
setAt [] new _ = new
setAt (key : rest) new value = case value of
  Object fields -> Object (KM.insert (Key.fromText key) (setAt rest new (fromMaybe (Object KM.empty) (KM.lookup (Key.fromText key) fields))) fields)
  _ -> value

valueAt :: [Text] -> Value -> Value
valueAt path value = foldl' (\found key -> case found of Object fields -> fromMaybe Null (KM.lookup (Key.fromText key) fields); _ -> Null) value path

textAt :: [Text] -> Value -> Maybe Text
textAt path value = case valueAt path value of
  String text -> Just text
  _ -> Nothing

arrayAt :: [Text] -> Value -> [Value]
arrayAt path value = case valueAt path value of
  Array found -> V.toList found
  _ -> []

shown :: (Show a) => a -> Text
shown = T.pack . show

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (assertFailure . show) pure

ok :: (Show e) => Either e a -> a
ok = either (error . show) id
