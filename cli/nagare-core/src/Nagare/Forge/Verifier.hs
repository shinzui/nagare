-- | EP-300 M3: the verifier's rounds. Each reads the pins, Kotei's requests, the cluster
-- and Google, judges them with "Nagare.Forge.Proof" and writes the proofs that changed or
-- are due.
--
-- A round with a failed read writes nothing at all, so the proofs it would have renewed
-- expire. The verifier keeps nothing between rounds but when it first saw a request closed
-- and its claim missing, and it waits again after a restart.
module Nagare.Forge.Verifier
  ( ApiJson
  , Access (..)
  , Report (..)
  , Memory
  , newMemory
  , verifyOnce
  , shapePolicyName
  , requestPolicyName
  , closedRefusal
  , differsRefusal
  , shapeRefusal
  , refusedBy
  , finishedLabel
  )
where

import Control.Monad (foldM)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Aeson (Value (..), object, toJSON, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Pair)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime, addUTCTime)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Forge.Google (Compute)
import Nagare.Forge.Proof
import Nagare.Inventory.CsiEvidence (csiStorageClassName)

-- | Method, path and body; the status and answer, whatever the status is.
type ApiJson = ByteString -> Text -> Maybe Value -> IO (Either Text (Int, Value))

-- | Everything a round touches.
data Access = Access
  { api :: !ApiJson
  , google :: !Compute
  , clock :: !(IO UTCTime)
  }
  deriving stock (Generic)

data Report = Report
  { active :: !Bool
  -- ^ A request is unfinished, so the next round should follow at once.
  , written :: ![Text]
  , withheld :: ![(Text, Text)]
  -- ^ A proof's name and why this round proves nothing about it.
  }
  deriving stock (Eq, Show, Generic)

-- | By proof UID.
type Memory = IORef (Map Text Waits)

newMemory :: IO Memory
newMemory = newIORef Map.empty

-- | The two policies that guard one namespace (@cluster/bootstrap/forge/namespace.yaml.tmpl@):
-- one holds for every claim, the other compares a claim with its request.
shapePolicyName, requestPolicyName :: Text -> Text
shapePolicyName = ("nagare-forge-shape." <>)
requestPolicyName = ("nagare-forge-request." <>)

-- | The refusals the verifier relies on, word for word.
closedRefusal, differsRefusal, shapeRefusal :: Text
closedRefusal = "this claim's request is closed"
differsRefusal = "this claim differs from its request"
shapeRefusal = "a restored claim must be a ReadWriteOncePod nagare-pd claim made from a snapshot"

finishedLabel :: Text
finishedLabel = "storage.kotei.dev/finished"

-- | Whether this policy itself refused, for this reason. A quota, a missing right or an
-- existing object of the same name proves nothing.
refusedBy :: Text -> Text -> (Int, Value) -> Bool
refusedBy policy reason (code, answer) =
  code >= 400
    && code < 500
    && case textAt ["message"] answer of
      Just message -> ("ValidatingAdmissionPolicy '" <> policy <> "'") `T.isInfixOf` message && reason `T.isInfixOf` message
      Nothing -> False

type Step = ExceptT Text IO

verifyOnce :: Site -> Access -> Memory -> IO (Either Text Report)
verifyOnce site access memory = runExceptT $ do
  startedAt <- lift (access ^. #clock)
  pins <- filter (\pin -> pin ^. #namespace == site ^. #namespace) <$> (listed "pins" pinsPath >>= traverse (ExceptT . pure . parsePin))
  existing <- if null pins then pure [] else listed "proofs" proofsPath
  let parsed = [(value, parseProof value) | value <- existing]
      unreadable = [(fromMaybe "?" (nameOf value), reason) | (value, Left reason) <- parsed]
      proofs = [(value, proof) | (value, Right proof) <- parsed, isNothing (textAt ["metadata", "deletionTimestamp"] value)]
      requests = [(value, proof) | (value, proof) <- proofs, isJust (proof ^. #spec)]
      unfinished = [(value, proof) | (value, proof) <- requests, not (maybe False finished (proof ^. #status))]
  seenAt <- lift (access ^. #clock)
  if null pins
    then pure (Report False [] [])
    else do
      inForce <- refusedBy (shapePolicyName (site ^. #namespace)) shapeRefusal <$> dryRun (claimOf "ReadWriteOnce" "forge-fence-check" [] nobodysSnapshot 1073741824)
      disks <- if null unfinished then pure [] else judgeRequests startedAt seenAt inForce pins unfinished
      snapshots <- traverse (judgePin startedAt inForce proofs) (newestPins pins)
      settledOnes <- traverse (settle startedAt) [found | found@(_, proof) <- requests, maybe False finished (proof ^. #status)]
      let results = disks <> snapshots
      pure
        Report
          { active = not (null unfinished)
          , written = [name | (name, Right True) <- results] <> concat settledOnes
          , withheld = unreadable <> [(name, reason) | (name, Left reason) <- results]
          }
  where
    pinsPath = "/api/v1/namespaces/nagare-csi/configmaps?labelSelector=nagare.dev%2Fcsi-pin%3Dtrue"
    namespaced = "/api/v1/namespaces/" <> site ^. #namespace
    proofsPath = "/apis/storage.kotei.dev/v1/namespaces/" <> site ^. #namespace <> "/volumeproofs"
    claimsPath = namespaced <> "/persistentvolumeclaims"

    judgeRequests :: UTCTime -> UTCTime -> Bool -> [Pin] -> [(Value, Proof)] -> Step [(Text, Either Text Bool)]
    judgeRequests startedAt seenAt inForce pins unfinished = do
      -- The fence is tried before the lists, so nothing they miss can still be created. A closed
      -- request's own claim must be refused; an open one's, when it names another snapshot.
      refusals <- fmap Map.fromList . traverse' [(proof, asked) | (_, proof) <- unfinished, Just asked <- [proof ^. #spec]] $ \(proof, asked) -> do
        let (reason, source) = if asked ^. #closed then (closedRefusal, asked ^. #source) else (differsRefusal, nobodysSnapshot)
        (proof ^. #objectUid,) . refusedBy (requestPolicyName (site ^. #namespace)) reason
          <$> dryRun (claimOf "ReadWriteOncePod" (proof ^. #name) ["kotei.dev/request" .= (asked ^. #request), "kotei.dev/job" .= (asked ^. #job)] source (asked ^. #bytes))
      claims <- listed "claims" claimsPath
      listedAt <- lift (access ^. #clock)
      volumes <- listed "volumes" "/api/v1/persistentvolumes"
      pods <- listed "pods" (namespaced <> "/pods")
      attachments <- listed "attachments" "/apis/storage.k8s.io/v1/volumeattachments"
      disks <- ExceptT (access ^. #google . #listDisks)
      let present = [found | Just found <- map nameOf claims]
          recall held = Map.fromList [(proof ^. #objectUid, next (Map.findWithDefault (Waits Nothing Nothing) (proof ^. #objectUid) held) proof) | (_, proof) <- unfinished]
          next old proof =
            Waits
              { closedSince = if maybe False (^. #closed) (proof ^. #spec) then old ^. #closedSince <|> Just seenAt else Nothing
              , missingSince = if proof ^. #name `elem` present then Nothing else old ^. #missingSince <|> Just listedAt
              }
      waits <- lift (atomicModifyIORef' memory (\held -> let now = recall held in (now, now)))
      traverse' unfinished $ \(value, proof) -> do
        let wait = Map.findWithDefault (Waits Nothing Nothing) (proof ^. #objectUid) waits
            refused = Map.findWithDefault False (proof ^. #objectUid) refusals
            isClosed = maybe False (^. #closed) (proof ^. #spec)
            fence = Fence {inForce = inForce && (isClosed || refused), refusesClaim = isClosed && refused}
            source = maybe "" (^. #source) (proof ^. #spec)
            judged = case [pin | pin <- pins, pin ^. #snapshot == source] of
              [pin] -> judgeClaim site fence wait Round {startedAt, claims, volumes, pods, attachments, disks} pin proof
              [] -> Left "no pin was ever recorded for the snapshot"
              _ -> Left "several pins name the snapshot"
        (proof ^. #name,) <$> traverse (publish startedAt value proof) judged

    judgePin :: UTCTime -> Bool -> [(Value, Proof)] -> Pin -> Step (Text, Either Text Bool)
    judgePin startedAt inForce proofs pin =
      (pin ^. #snapshot,) <$> do
        let current = [found | found@(_, proof) <- proofs, proof ^. #name == pin ^. #snapshot]
            holds = pin ^. #held && startedAt < pin ^. #expires
            prior = case current of
              (_, proof) : _ -> proof ^. #status
              [] -> Nothing
            due = case prior of
              Nothing -> True
              Just status -> status ^. #pinned /= Just holds || (holds && addUTCTime 200 startedAt >= status ^. #validUntil && status ^. #validUntil < pin ^. #expires)
        if not due || (null current && not holds)
          then pure (Right False)
          else do
            judged <-
              if not holds
                then pure (judgeSnapshot site (Fence inForce False) startedAt pin Null Null Null)
                else do
                  snapshot <- found' (snapshotApi <> "/namespaces/" <> site ^. #namespace <> "/volumesnapshots/" <> pin ^. #snapshot)
                  content <- maybe (pure Null) (found' . ((snapshotApi <> "/volumesnapshotcontents/") <>)) (textAt ["status", "boundVolumeSnapshotContentName"] snapshot)
                  copy <- ExceptT (access ^. #google . #readSnapshot $ (pin ^. #snapshotHandle))
                  pure (judgeSnapshot site (Fence inForce False) startedAt pin snapshot content (fromMaybe Null copy))
            case (judged, current) of
              (Left reason, _) -> pure (Left reason)
              (Right status, (value, proof) : _)
                | isNothing (proof ^. #spec) -> Right <$> publish startedAt value proof status
                | otherwise -> pure (Left "a request has the snapshot's name")
              (Right status, []) -> do
                created <- sent "POST" proofsPath (object ["apiVersion" .= ("storage.kotei.dev/v1" :: Text), "kind" .= ("VolumeProof" :: Text), "metadata" .= object ["name" .= (pin ^. #snapshot), "namespace" .= (site ^. #namespace)], "spec" .= object []])
                case created of
                  Just value -> do
                    proof <- ExceptT (pure (parseProof value))
                    Right <$> publish startedAt value proof status
                  Nothing -> pure (Right False)

    snapshotApi = "/apis/snapshot.storage.k8s.io/v1"

    -- A pin is never remade under one name, so there is at most one; a released one is kept
    -- only to end its proof.
    newestPins pins = Map.elems (Map.fromListWith (\new old -> if new ^. #held then new else old) [(pin ^. #snapshot, pin) | pin <- pins])

    -- The whole object goes back with the version that was judged: if Kotei closed the request
    -- meanwhile, the write loses and the next round judges it again.
    publish :: UTCTime -> Value -> Proof -> Status -> Step Bool
    publish startedAt value proof status
      | not (needsWrite startedAt (proof ^. #status) status) = pure False
      | otherwise = isJust <$> sent "PUT" (proofsPath <> "/" <> proof ^. #name <> "/status") (setField "status" (toJSON status) value)

    -- Kotei sends one create for each request, so a claim that was seen can never follow, and
    -- the admission policy need not look at its proof again.
    settle :: UTCTime -> (Value, Proof) -> Step [Text]
    settle startedAt (value, proof) = case proof ^. #status of
      Just status
        | startedAt >= status ^. #validUntil ->
            [proof ^. #name] <$ sent "DELETE" path (object ["apiVersion" .= ("v1" :: Text), "kind" .= ("DeleteOptions" :: Text), "preconditions" .= object ["uid" .= (proof ^. #objectUid)]])
        | isJust (status ^. #uid) && not labelled ->
            [proof ^. #name] <$ sent "PATCH" path (object ["metadata" .= object ["uid" .= (proof ^. #objectUid), "labels" .= object ["storage.kotei.dev/finished" .= ("true" :: Text)]]])
      _ -> pure []
      where
        path = proofsPath <> "/" <> proof ^. #name
        labelled = textAt ["metadata", "labels", finishedLabel] value == Just "true"

    nobodysSnapshot = "nagare-fence-check"

    claimOf :: Text -> Text -> [Pair] -> Text -> Integer -> Value
    claimOf mode name annotations source size =
      object
        [ "apiVersion" .= ("v1" :: Text)
        , "kind" .= ("PersistentVolumeClaim" :: Text)
        , "metadata" .= object ["name" .= name, "namespace" .= (site ^. #namespace), "annotations" .= object annotations]
        , "spec"
            .= object
              [ "accessModes" .= [mode]
              , "volumeMode" .= ("Filesystem" :: Text)
              , "storageClassName" .= csiStorageClassName
              , "dataSource" .= object ["apiGroup" .= ("snapshot.storage.k8s.io" :: Text), "kind" .= ("VolumeSnapshot" :: Text), "name" .= source]
              , "resources" .= object ["requests" .= object ["storage" .= T.pack (show size)]]
              ]
        ]
    dryRun body = ExceptT ((access ^. #api) "POST" (claimsPath <> "?dryRun=All") (Just body))

    listed :: Text -> Text -> Step [Value]
    listed what path = do
      (code, answer) <- ExceptT ((access ^. #api) "GET" path Nothing)
      case answer of
        Object root
          | code == 200
          , Just (Array items) <- KM.lookup "items" root
          , maybe True T.null (textAt ["metadata", "continue"] answer) ->
              pure (foldr (:) [] items)
        _ -> throwE ("the " <> what <> " could not be listed: the answer was " <> T.pack (show code))

    -- An object that is missing reads as nothing, which no judgement accepts.
    found' path = do
      (code, answer) <- ExceptT ((access ^. #api) "GET" path Nothing)
      case code of
        200 -> pure answer
        404 -> pure Null
        _ -> throwE (path <> " could not be read: the answer was " <> T.pack (show code))

    -- 'Nothing' lost to another write, or the object has gone.
    sent method path body = do
      (code, answer) <- ExceptT ((access ^. #api) method path (Just body))
      if code >= 200 && code < 300
        then pure (Just answer)
        else
          if code `elem` [404, 409]
            then pure Nothing
            else throwE (path <> " could not be written: the answer was " <> T.pack (show code))

traverse' :: (Applicative f) => [a] -> (a -> f b) -> f [b]
traverse' values act = traverse act values
