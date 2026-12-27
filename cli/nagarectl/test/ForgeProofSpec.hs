-- | EP-300 M3: which readings prove a pinned snapshot or a restored disk to Kotei, and
-- which prove nothing. The readings are the shapes the API server and Google return.
module ForgeProofSpec (forgeProofTests) where

import Data.Aeson (Result (..), Value (..), fromJSON, object, toJSON, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.IORef
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, addUTCTime)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Forge.Google (Compute (..), diskPage)
import Nagare.Forge.Proof
import Nagare.Forge.Verifier
import Nagare.Inventory.CsiEvidence (CsiTarget (..))
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Types (digestText)
import Test.Tasty
import Test.Tasty.HUnit

forgeProofTests :: TestTree
forgeProofTests =
  testGroup
    "EP-300 proofs for Kotei"
    [ testCase "a pinned snapshot is proved in the fields Kotei compares" $ do
        status <- right (judgeSnapshot site open now pin aSnapshot content copy)
        toJSON status
          @?= object
            [ "verifier" .= text "nagare-csi-verifier"
            , "approval" .= theApproval
            , "validUntil" .= addUTCTime 300 now
            , "fenced" .= True
            , "manifest" .= theManifest
            , "origin" .= sha theSource
            , "backing" .= sha theCopy
            , "pinned" .= True
            , "quantum" .= (10737418240 :: Integer)
            ]
    , testCase "a released or expired pin says so at once, and a proof never outlasts its pin" $ do
        released <- right (judgeSnapshot site open now (pin & #held .~ False) aSnapshot content copy)
        released ^. #pinned @?= Just False
        expired <- right (judgeSnapshot site open now (pin & #expires .~ now) aSnapshot content copy)
        expired ^. #pinned @?= Just False
        short <- right (judgeSnapshot site open now (pin & #expires .~ addUTCTime 60 now) aSnapshot content copy)
        short ^. #validUntil @?= addUTCTime 60 now
    , testGroup "a snapshot is not proved when" $
        [ testCase what (void (left (judgeSnapshot site fence now pin s c g)))
        | (what, fence, s, c, g) <-
            [ ("the policy is not in force", open & #inForce .~ False, aSnapshot, content, copy)
            , ("it was replaced under its name", open, setAt ["metadata", "uid"] "other" aSnapshot, content, copy)
            , ("it is being deleted", open, setAt ["metadata", "deletionTimestamp"] "2026-12-27T00:00:00Z" aSnapshot, content, copy)
            , ("its content would delete Google's copy", open, aSnapshot, setAt ["spec", "deletionPolicy"] "Delete" content, copy)
            , ("its content was taken from another disk", open, aSnapshot, setAt ["spec", "source", "volumeHandle"] "projects/project/zones/zone/disks/other" content, copy)
            , ("its content names another copy", open, aSnapshot, setAt ["status", "snapshotHandle"] "projects/project/global/snapshots/other" content, copy)
            , ("Google's copy was replaced under its name", open, aSnapshot, content, setAt ["id"] "78" copy)
            ]
        ]
    , testCase "a new request is answered before it has a claim, and detachment is not claimed" $ do
        status <- right (judge open none empty (asking False))
        view #closed status @?= Just False
        view #deleted status @?= Just False
        view #detached status @?= Nothing
        view #uid status @?= Nothing
    , testCase "a restored disk is proved in the fields Kotei compares" $ do
        status <- right (judge open none bound (asking False))
        toJSON status
          @?= object
            [ "verifier" .= text "nagare-csi-verifier"
            , "approval" .= theApproval
            , "validUntil" .= addUTCTime 300 now
            , "fenced" .= True
            , "request" .= request'
            , "uid" .= text "claim-uid"
            , "volumeUid" .= text "volume-uid"
            , "disk" .= sha diskHandle
            , "backing" .= sha theCopy
            , "bytes" .= (10737418240 :: Integer)
            , "exclusive" .= True
            , "detached" .= True
            , "closed" .= False
            , "deleted" .= False
            ]
    , testGroup "a disk in use is not detached: " $
        [ testCase what $ do
            status <- right (judge open none given (asking False))
            (status ^. #detached, status ^. #exclusive) @?= (Just False, Just sole)
        | (what, given, sole) <-
            [ ("one pod", bound & #pods .~ [pod "a"], True)
            , ("two pods, which are not exclusive either", bound & #pods .~ [pod "a", pod "b"], False)
            , ("an attachment", bound & #attachments .~ [attachment], True)
            , ("a machine on Google's side", bound & #disks .~ [setAt ["users"] (toJSON [text "vm"]) disk'], True)
            ]
        ]
    , testCase "a second volume on the disk, or a claim others may mount, is not exclusive" $ do
        second <- right (judge open none (bound & #volumes .~ [volume, setAt ["metadata", "name"] "second" (setAt ["spec", "claimRef"] Null volume)]) (asking False))
        second ^. #exclusive @?= Just False
        shared <- right (judge open none (bound & #claims .~ [setAt ["spec", "accessModes"] (toJSON [text "ReadWriteOnce"]) claim]) (asking False))
        shared ^. #exclusive @?= Just False
    , testGroup "a claim is not proved when" $
        [ testCase what (void (left (judge fence none given asked)))
        | (what, fence, given, asked) <-
            [ ("the policy is not in force", open & #inForce .~ False, bound, asking False)
            , ("its disk came from another snapshot", open, bound & #disks .~ [setAt ["sourceSnapshotId"] "78" disk'], asking False)
            , ("its disk is not listed", open, bound & #disks .~ [], asking False)
            , ("it names another snapshot", open, bound & #claims .~ [setAt ["spec", "dataSource", "name"] "other" claim], asking False)
            , ("it was replaced under its name", open, bound & #claims .~ [setAt ["metadata", "uid"] "other" claim], proved bound False)
            , ("its volume was replaced", open, bound & #volumes .~ [setAt ["metadata", "uid"] "other" volume], proved bound False)
            , ("its last status is about another request", open, bound, proved bound False & #status . _Just . #request .~ Just "other")
            ]
        ]
    , testCase "an unpinned snapshot opens nothing more, and still closes what it opened" $ do
        let released = pin & #held .~ False
        void (left (judgeClaim site open none empty released (asking False)))
        status <- right (judgeClaim site refusing longAgo empty released (asking True))
        (status ^. #closed, status ^. #approval) @?= (Just True, theApproval)
    , testCase "a request is closed only once the policy itself refuses its claim" $ do
        waiting <- right (judge open longAgo bound (proved bound True))
        (waiting ^. #closed, waiting ^. #detached, waiting ^. #deleted) @?= (Just False, Nothing, Just False)
        shut <- right (judge refusing none bound (proved bound True))
        (shut ^. #closed, shut ^. #detached, shut ^. #deleted) @?= (Just True, Just True, Just False)
    , testCase "a claim never seen may still be stored for a while after its request closed" $ do
        early <- right (judge refusing (none & #closedSince .~ Just (addUTCTime (-60) now)) empty (asking True))
        early ^. #closed @?= Just False
        shut <- right (judge refusing (none & #closedSince .~ Just (addUTCTime (-90) now)) empty (asking True))
        (shut ^. #closed, shut ^. #detached, shut ^. #deleted) @?= (Just True, Just True, Just False)
        gone <- right (judge refusing longAgo empty (asking True))
        (gone ^. #deleted, gone ^. #uid) @?= (Just True, Nothing)
    , testGroup "a closed request's disk is not deleted while" $
        [ testCase what $ do
            status <- right (judge refusing longAgo given asked)
            status ^. #deleted @?= Just False
        | (what, given, asked) <-
            [ ("the claim is being deleted", bound & #claims .~ [setAt ["metadata", "deletionTimestamp"] "2026-12-27T00:00:00Z" claim], proved bound True)
            , ("its volume remains", empty & #volumes .~ [volume], proved bound True)
            , ("Google still lists it", empty & #disks .~ [disk'], proved bound True)
            , ("Google lists one made for a claim that was never seen", empty & #disks .~ [disk'], asking True)
            ]
        ]
    , testCase "a deleted disk keeps its identities for Kotei, for thirty days" $ do
        status <- right (judge refusing none empty (proved bound True))
        (status ^. #deleted, status ^. #uid, status ^. #volumeUid, status ^. #disk) @?= (Just True, Just "claim-uid", Just "volume-uid", Just (shaText diskHandle))
        status ^. #validUntil @?= addUTCTime (30 * 86400) now
        finished status @?= True
    , testCase "a claim that never got a volume waits for the disk its provisioner may still make" $ do
        let seen = asking True & #status .~ either (const Nothing) Just (judge open none (empty & #claims .~ [unbound]) (asking False))
        (seen ^. #status >>= view #uid) @?= Just "claim-uid"
        early <- right (judge refusing (none & #missingSince .~ Just (addUTCTime (-200) now)) empty seen)
        (early ^. #closed, early ^. #deleted) @?= (Just True, Just False)
        gone <- right (judge refusing longAgo empty seen)
        gone ^. #deleted @?= Just True
    , testCase "a proof is written when it changes, or before a third of its time is left" $ do
        first' <- right (judge open none bound (asking False))
        needsWrite now Nothing first' @?= True
        let again seconds = first' & #validUntil .~ addUTCTime (300 + seconds) now
        needsWrite (addUTCTime 99 now) (Just first') (again 99) @?= False
        needsWrite (addUTCTime 100 now) (Just first') (again 100) @?= True
        needsWrite (addUTCTime 5 now) (Just first') (again 5 & #detached .~ Just False) @?= True
    , testCase "a pin is read from the record the review wrote" $ do
        parsed <- right (parsePin (object ["data" .= object pinData]))
        parsed @?= pin
        void (left (parsePin (object ["data" .= object (("state" .= text "else") : drop 1 pinData)])))
    , testCase "a status survives its way through the API server" $ do
        status <- right (judge open none bound (asking False))
        case fromJSON (toJSON status) of
          Success found -> found @?= status
          Error message -> assertFailure message
    , testCase "a request is followed from its first answer to its removal" $ do
        world <- newWorld
        memory <- newMemory
        let after' seconds = modifyIORef' world (#time %~ addUTCTime seconds) >> verifyOnce site (simulated world) memory >>= right
            store path value = modifyIORef' world (#objects %~ Map.insert path value)
            remove path = modifyIORef' world (#objects %~ Map.delete path)
            seen = statusOf world claimName'
        report <- after' 0
        sort (report ^. #written) @?= ["base", claimName']
        report ^. #active @?= True
        first' <- seen
        (first' ^. #closed, first' ^. #uid) @?= (Just False, Nothing)
        again <- after' 3
        again ^. #written @?= []
        store claimPath claim >> store volumePath volume >> modifyIORef' world (#disks .~ [disk'])
        void (after' 3)
        used <- seen
        (used ^. #detached, used ^. #exclusive, used ^. #volumeUid) @?= (Just True, Just True, Just "volume-uid")
        modifyIORef' world (#objects %~ Map.adjust closing proofPath)
        void (after' 3)
        shut <- seen
        (shut ^. #closed, shut ^. #deleted) @?= (Just True, Just False)
        remove claimPath >> remove volumePath
        void (after' 3)
        kept <- seen
        kept ^. #deleted @?= Just False
        modifyIORef' world (#disks .~ [])
        void (after' 3)
        gone <- seen
        (gone ^. #deleted, gone ^. #disk) @?= (Just True, Just (shaText diskHandle))
        idle <- after' 3
        idle ^. #active @?= False
        labelled <- (^. #objects) <$> readIORef world
        (Map.lookup proofPath labelled >>= textAt ["metadata", "labels", finishedLabel]) @?= Just "true"
        void (after' (31 * 86400))
        left' <- (^. #objects) <$> readIORef world
        Map.member proofPath left' @?= False
    , testGroup "a round writes nothing when" $
        [ testCase (T.unpack what <> " cannot be read") $ do
            world <- newWorld
            modifyIORef' world (#failing .~ [what])
            before <- readIORef world
            result <- verifyOnce site (simulated world) =<< newMemory
            void (left result)
            found <- readIORef world
            found ^. #objects @?= before ^. #objects
        | what <- ["configmaps", "volumeproofs", "persistentvolumeclaims", "persistentvolumes", "pods", "volumeattachments", "google"]
        ]
    , testCase "nothing is proved while the admission rules do not refuse what they should" $ do
        world <- newWorld
        modifyIORef' world (#policies .~ [])
        found <- newMemory >>= verifyOnce site (simulated world) >>= right
        (found ^. #written, sort (map fst (found ^. #withheld))) @?= ([], ["base", claimName'])
        modifyIORef' world (#policies .~ [shapePolicyName "forge"])
        without <- newMemory >>= verifyOnce site (simulated world) >>= right
        (without ^. #written, map fst (without ^. #withheld)) @?= (["base"], [claimName'])
    , testCase "a request that closes during a round is not answered from before it closed" $ do
        world <- newWorld
        modifyIORef' world (#duringDisks .~ Map.adjust (touched . closing) proofPath)
        report <- verifyOnce site (simulated world) =<< newMemory
        found <- right report
        found ^. #written @?= ["base"]
        objects <- (^. #objects) <$> readIORef world
        (Map.lookup proofPath objects >>= textAt ["status", "verifier"]) @?= Nothing
    , testCase "a released pin ends the snapshot's proof at once" $ do
        world <- newWorld
        memory <- newMemory
        void (verifyOnce site (simulated world) memory >>= right)
        modifyIORef' world (#objects %~ Map.adjust (setAt ["data", "state"] "unpinned") pinPath)
        void (verifyOnce site (simulated world) memory >>= right)
        status <- statusOf world "base"
        status ^. #pinned @?= Just False
    , testCase "only the policy's own refusal counts" $ do
        let ours = requestPolicyName "forge"
        refusedBy ours closedRefusal (422, object ["message" .= denial ours closedRefusal]) @?= True
        refusedBy ours closedRefusal (422, object ["message" .= denial ours differsRefusal]) @?= False
        refusedBy ours closedRefusal (422, object ["message" .= denial (requestPolicyName "other") closedRefusal]) @?= False
        refusedBy ours closedRefusal (403, object ["message" .= ("exceeded quota: " <> closedRefusal)]) @?= False
        refusedBy ours closedRefusal (201, object ["message" .= denial ours closedRefusal]) @?= False
    , testCase "a page of disks with a warning is not a list" $ do
        diskPage (object ["kind" .= text "compute#diskList", "items" .= [disk'], "nextPageToken" .= text "more"]) @?= Right ([disk'], Just "more")
        void (left (diskPage (object ["kind" .= text "compute#diskList", "warning" .= object ["code" .= text "UNREACHABLE"]])))
        void (left (diskPage (object ["error" .= object []])))
    ]
  where
    judge fence waits given = judgeClaim site fence waits given pin
    none = Waits Nothing Nothing
    longAgo = Waits (Just (addUTCTime (-3600) now)) (Just (addUTCTime (-3600) now))
    open = Fence {inForce = True, refusesClaim = False}
    refusing = Fence {inForce = True, refusesClaim = True}
    proved given closed = asking closed & #status .~ either (const Nothing) Just (judge open none given (asking False))

data World = World
  { time :: !UTCTime
  , objects :: !(Map Text Value)
  , disks :: ![Value]
  , failing :: ![Text]
  , policies :: ![Text]
  , duringDisks :: !(Map Text Value -> Map Text Value)
  }
  deriving stock (Generic)

claimPath, volumePath, proofPath, pinPath :: Text
claimPath = "/api/v1/namespaces/forge/persistentvolumeclaims/" <> claimName'
volumePath = "/api/v1/persistentvolumes/nagare-csi-ctx-claim-uid"
proofPath = "/apis/storage.kotei.dev/v1/namespaces/forge/volumeproofs/" <> claimName'
pinPath = "/api/v1/namespaces/nagare-csi/configmaps/nagare-pin-1"

newWorld :: IO (IORef World)
newWorld =
  newIORef
    World
      { time = now
      , objects =
          Map.fromList
            [ (pinPath, object ["metadata" .= object ["name" .= text "nagare-pin-1"], "data" .= object pinData'])
            , ("/apis/snapshot.storage.k8s.io/v1/namespaces/forge/volumesnapshots/base", aSnapshot)
            , ("/apis/snapshot.storage.k8s.io/v1/volumesnapshotcontents/content", content)
            , (proofPath, object ["metadata" .= object ["name" .= claimName', "uid" .= text "proof-uid", "resourceVersion" .= text "1"], "spec" .= object ["request" .= request', "job" .= text "job", "source" .= text "base", "bytes" .= (10737418240 :: Integer), "closed" .= False]])
            ]
      , disks = []
      , failing = []
      , policies = [shapePolicyName "forge", requestPolicyName "forge"]
      , duringDisks = id
      }
  where
    pinData' = [(key, if key == "expires" then "2027-12-28T00:00:00Z" else value) | (key, value) <- pinData]

closing, touched :: Value -> Value
closing = setAt ["spec", "closed"] (Bool True)
touched value = setAt ["metadata", "resourceVersion"] (String (maybe "1" (<> "1") (textAt ["metadata", "resourceVersion"] value))) value

statusOf :: IORef World -> Text -> IO Status
statusOf world name = do
  objects <- (^. #objects) <$> readIORef world
  case Map.lookup ("/apis/storage.kotei.dev/v1/namespaces/forge/volumeproofs/" <> name) objects of
    Just value -> right (parseProof value) >>= maybe (assertFailure "no status") pure . view #status
    Nothing -> assertFailure "no proof"

denial :: Text -> Text -> Text
denial policy reason = "persistentvolumeclaims \"x\" is forbidden: ValidatingAdmissionPolicy '" <> policy <> "' with binding '" <> policy <> "' denied request: " <> reason

-- | An API server that keeps versions and enforces the claim policy, and a Google.
simulated :: IORef World -> Access
simulated world = Access {api = \method path body -> answer method path body, google = Compute {listDisks, readSnapshot}, clock = (^. #time) <$> readIORef world}
  where
    fails what = elem what . (^. #failing) <$> readIORef world
    listDisks = do
      broken <- fails "google"
      modifyIORef' world (\found -> found & #objects %~ (found ^. #duringDisks))
      if broken then pure (Left "Google could not be reached") else Right . (^. #disks) <$> readIORef world
    readSnapshot handle = pure (Right (if handle == theCopy then Just copy else Nothing))
    answer :: ByteString -> Text -> Maybe Value -> IO (Either Text (Int, Value))
    answer method target' body = do
      let (path, query) = T.breakOn "?" target'
          collection = T.takeWhileEnd (/= '/') path
      objects <- (^. #objects) <$> readIORef world
      broken <- fails collection
      let store at value = (200, value) <$ modifyIORef' world (#objects %~ Map.insert at value)
          missing = pure (404, object [])
      if broken && method == "GET"
        then pure (Right (500, object []))
        else
          Right <$> case (method, body) of
            ("GET", _)
              | Just value <- Map.lookup path objects -> pure (200, value)
              | collection `elem` ["configmaps", "volumeproofs", "persistentvolumeclaims", "persistentvolumes", "pods", "volumeattachments"] ->
                  pure (200, object ["metadata" .= object [], "items" .= [value | (at, value) <- Map.toList objects, Just rest <- [T.stripPrefix (path <> "/") at], not (T.isInfixOf "/" rest)]])
              | otherwise -> missing
            ("POST", Just value)
              | query == "?dryRun=All" -> do
                  enforced <- (^. #policies) <$> readIORef world
                  let shut = (Map.lookup proofPath objects >>= valueAt ["spec", "closed"]) == Just (Bool True)
                      refusals =
                        [(shapePolicyName "forge", shapeRefusal) | valueAt ["spec", "accessModes"] value /= Just (toJSON [text "ReadWriteOncePod"])]
                          <> [(requestPolicyName "forge", closedRefusal) | shut, nameOf value == Just claimName']
                          <> [(requestPolicyName "forge", differsRefusal) | nameOf value == Just claimName', textAt ["spec", "dataSource", "name"] value /= Just "base"]
                  pure $ case [found | found@(policy, _) <- refusals, policy `elem` enforced] of
                    (policy, reason) : _ -> (422, object ["message" .= denial policy reason])
                    [] -> (201, value)
              | Just name <- nameOf value -> store (path <> "/" <> name) (setAt ["metadata", "resourceVersion"] "1" (setAt ["metadata", "uid"] (String ("uid-" <> name)) value))
            ("PUT", Just value)
              | Just at <- T.stripSuffix "/status" path
              , Just old <- Map.lookup at objects ->
                  if version old == version value
                    then store at (touched (setAt ["status"] (fromMaybe Null (valueAt ["status"] value)) old))
                    else pure (409, object [])
            ("PATCH", Just value)
              | Just old <- Map.lookup path objects -> store path (touched (merge old value))
            ("DELETE", _) -> (200, object []) <$ modifyIORef' world (#objects %~ Map.delete path)
            _ -> missing
    version = textAt ["metadata", "resourceVersion"]
    merge (Object a) (Object b) = Object (KM.unionWith merge a b)
    merge _ new = new
    valueAt :: [Text] -> Value -> Maybe Value
    valueAt path value = case (path, value) of
      ([], _) -> Just value
      (key : rest, Object fields) -> KM.lookup (Key.fromText key) fields >>= valueAt rest
      _ -> Nothing

now :: UTCTime
now = read "2026-12-27 00:00:00 UTC"

site :: Site
site = Site {target = CsiTarget {project = "project", zone = "zone", region = "region", prefix = "nagare-csi-ctx"}, namespace = "forge", verifier = "nagare-csi-verifier"}

theApproval, theManifest, request', claimName', theCopy, theSource, diskHandle :: Text
theApproval = T.replicate 64 "a"
theManifest = T.replicate 64 "b"
request' = T.replicate 64 "c"
claimName' = "forge-" <> T.replicate 48 "c"
theCopy = "projects/project/global/snapshots/nagare-csi-ctx-snapshot-uid"
theSource = "projects/project/zones/zone/disks/nagare-csi-ctx-source-uid"
diskHandle = "projects/project/zones/zone/disks/nagare-csi-ctx-claim-uid"

pin :: Pin
pin =
  Pin
    { held = True
    , approval = theApproval
    , manifest = theManifest
    , quantum = 10737418240
    , expires = addUTCTime 86400 now
    , namespace = "forge"
    , snapshot = "base"
    , snapshotUid = "snapshot-uid"
    , snapshotHandle = theCopy
    , googleId = "77"
    , sourceDisk = theSource
    }

pinData :: [(Key.Key, Value)]
pinData =
  [ "state" .= text "pinned"
  , "approval" .= theApproval
  , "manifest" .= theManifest
  , "quantum" .= text "10737418240"
  , "expires" .= text "2026-12-28T00:00:00Z"
  , "namespace" .= text "forge"
  , "snapshot" .= text "base"
  , "snapshot.uid" .= text "snapshot-uid"
  , "snapshot.handle" .= theCopy
  , "snapshot.google.id" .= text "77"
  , "source.disk" .= theSource
  ]

asking :: Bool -> Proof
asking closed = Proof {name = claimName', objectUid = "proof-uid", spec = Just Request {request = request', job = "job", source = "base", bytes = 10737418240, closed}, status = Nothing}

empty, bound :: Round
empty = Round {startedAt = now, claims = [], volumes = [], pods = [], attachments = [], disks = []}
bound = empty & #claims .~ [claim] & #volumes .~ [volume] & #disks .~ [disk']

aSnapshot, content, copy, claim, unbound, volume, disk', attachment :: Value
aSnapshot =
  object
    [ "metadata" .= object ["name" .= text "base", "namespace" .= text "forge", "uid" .= text "snapshot-uid"]
    , "spec" .= object ["volumeSnapshotClassName" .= text "nagare-pd-snapshot-retain"]
    , "status" .= object ["readyToUse" .= True, "boundVolumeSnapshotContentName" .= text "content"]
    ]
content =
  object
    [ "metadata" .= object ["name" .= text "content", "uid" .= text "content-uid"]
    , "spec"
        .= object
          [ "driver" .= text "pd.csi.storage.gke.io"
          , "deletionPolicy" .= text "Retain"
          , "source" .= object ["volumeHandle" .= theSource]
          , "volumeSnapshotRef" .= object ["namespace" .= text "forge", "name" .= text "base", "uid" .= text "snapshot-uid"]
          ]
    , "status" .= object ["readyToUse" .= True, "snapshotHandle" .= theCopy]
    ]
copy = object ["name" .= text "nagare-csi-ctx-snapshot-uid", "id" .= text "77", "status" .= text "READY", "selfLink" .= ("https://www.googleapis.com/compute/v1/" <> theCopy)]
claim = setAt ["status", "phase"] "Bound" (setAt ["spec", "volumeName"] "nagare-csi-ctx-claim-uid" unbound)
unbound =
  object
    [ "metadata" .= object ["name" .= claimName', "namespace" .= text "forge", "uid" .= text "claim-uid"]
    , "spec"
        .= object
          [ "storageClassName" .= text "nagare-pd"
          , "volumeMode" .= text "Filesystem"
          , "accessModes" .= [text "ReadWriteOncePod"]
          , "dataSource" .= object ["apiGroup" .= text "snapshot.storage.k8s.io", "kind" .= text "VolumeSnapshot", "name" .= text "base"]
          ]
    , "status" .= object ["phase" .= text "Pending"]
    ]
volume =
  object
    [ "metadata" .= object ["name" .= text "nagare-csi-ctx-claim-uid", "uid" .= text "volume-uid"]
    , "spec"
        .= object
          [ "storageClassName" .= text "nagare-pd"
          , "accessModes" .= [text "ReadWriteOncePod"]
          , "capacity" .= object ["storage" .= text "10Gi"]
          , "claimRef" .= object ["namespace" .= text "forge", "name" .= claimName', "uid" .= text "claim-uid"]
          , "csi" .= object ["driver" .= text "pd.csi.storage.gke.io", "volumeHandle" .= diskHandle]
          ]
    ]
disk' =
  object
    [ "name" .= text "nagare-csi-ctx-claim-uid"
    , "id" .= text "99"
    , "selfLink" .= ("https://www.googleapis.com/compute/v1/" <> diskHandle)
    , "sizeGb" .= text "10"
    , "sourceSnapshotId" .= text "77"
    , "description" .= ("{\"kubernetes.io/created-for/pv/name\":\"nagare-csi-ctx-claim-uid\",\"kubernetes.io/created-for/pvc/name\":\"" <> claimName' <> "\",\"kubernetes.io/created-for/pvc/namespace\":\"forge\"}")
    ]
attachment = object ["metadata" .= object ["name" .= text "csi-1"], "spec" .= object ["source" .= object ["persistentVolumeName" .= text "nagare-csi-ctx-claim-uid"]]]

pod :: Text -> Value
pod name = object ["metadata" .= object ["name" .= name], "spec" .= object ["volumes" .= [object ["name" .= text "tmp", "emptyDir" .= object []], object ["name" .= text "nix", "persistentVolumeClaim" .= object ["claimName" .= claimName']]]]]

text :: Text -> Text
text = id

shaText :: Text -> Text
shaText = digestText . contentDigest . TE.encodeUtf8

sha :: Text -> Value
sha = String . shaText

setAt :: [Text] -> Value -> Value -> Value
setAt path new value = case (path, value) of
  ([], _) -> new
  (key : rest, Object fields) -> Object (KM.insert (Key.fromText key) (setAt rest new (fromMaybe Null (KM.lookup (Key.fromText key) fields))) fields)
  (_, _) -> error "not an object"

right :: Either Text a -> IO a
right = either (assertFailure . T.unpack) pure

left :: (Show a) => Either Text a -> IO Text
left = either pure (assertFailure . ("proved: " <>) . show)
