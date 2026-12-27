{-# LANGUAGE OverloadedStrings #-}

-- | Bounded, read-only collection of verified scheduled database backups
-- (EP-233). One cycle lists each backup key-space root once, so its cost
-- does not grow with the number of schedules; finds the complete
-- archive/receipt pairs newer than the activation baseline whose completion
-- is not yet known; verifies at most a budget of them at their exact listed
-- versions with the real receipt verifier, receipts first, so that only an
-- archive about to be read counts against the byte budget; and commits the verified ones as
-- one observation of the collector's chain, with its state, before anything
-- else counts them as seen.
--
-- The collector's authority is its 'CollectorOps': listing and exact reads
-- of the backup bucket, the accepted signing keys, and writes under the
-- lifecycle prefix's @receipts/@. It holds no inventory claim and can create,
-- ingest, restore or prune nothing. Observing a backup never accepts it.
--
-- A run that fails verification is never published as completed. It stays
-- pending with its reason, first-seen time and a growing backoff while later
-- runs progress; one invalid object cannot starve the rest. EP-276: a run
-- whose failure no later cycle can clear on its own (a bad signature, a
-- source that is not the recorded incarnation, changed bytes) is announced
-- once as @database.backup.failed@, and each schedule's freshness against its
-- signed recovery-point objective is graded every cycle and announced when it
-- moves, as @database.backup.freshness.changed@. EP-297: a receipt whose
-- metadata contradicts the accepted revision it names fails for good, once; one
-- whose metadata no accepted revision has waits until the schedule's accepted
-- evidence changes, and is not retried on a timer. A listing is
-- complete every cycle, so a receipt that appears late, behind any name
-- order, is found on the next cycle; the activation baseline, not a cursor,
-- decides what is new.
module Nagare.Events.BackupCollector
  ( CollectorState (..)
  , collectorStateVersion
  , Baseline (..)
  , PendingRun (..)
  , ScheduleFreshness (..)
  , VerifyFailure (..)
  , classifyFailure
  , CollectorOps (..)
  , CollectBudget (..)
  , defaultCollectBudget
  , CollectOutcome (..)
  , CollectError (..)
  , activateCollection
  , collectOnce
  , keySpaceRoot
  )
where

import Control.Concurrent.Async (mapConcurrently)
import Data.Containers.ListUtils (nubOrdOn)
import Data.Either (isRight)
import Data.Generics.Labels ()
import Data.List (nub, sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (NominalDiffTime, UTCTime, addUTCTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Nagare.Dsl.Prelude
import Nagare.Events.Backup
import Nagare.Events.BackupCollector.Selection
import Nagare.Events.BackupCollector.State
import Nagare.Events.Envelope (eventIdFor)
import Nagare.Events.Layout (lookupIds)
import Nagare.Events.Receipts
import Nagare.Events.Source
import Nagare.Events.Store
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..), ScheduledReceiptExpectation (..))
import Nagare.Inventory.BackupChain (resolveChainWith)
import Nagare.Inventory.BackupFreshness (BackupFreshness (..), RecoveryPointObjective (..), backupFreshness)
import Nagare.Inventory.ScheduledReceipt
import Nagare.Inventory.ScheduledStore (ObjectDigest, StoredObject, VersionedObject (..), VersionedReader (..))
import Nagare.Resource.Types

-- | Why a run did not verify: for good, for a reason a later cycle may clear
-- (an unreadable key, a receipt with no backup object yet, a race with an
-- upload), or because its metadata is no accepted revision's.
data VerifyFailure
  = TerminalFailure !BackupFailureReason !Text
  | RetryableFailure !Text
  | AwaitingEvidence !Text
  deriving stock (Eq, Show, Generic)

-- | The verifier's reasons, typed. A reason is terminal only when it is
-- listed here; every other one is retryable.
classifyFailure :: Text -> VerifyFailure
classifyFailure reason'
  | reason' `elem` ["scheduled receipt HMAC differs from the accepted signing key", "scheduled receipt has an invalid HMAC"] = TerminalFailure BadSignature reason'
  | reason' == "scheduled receipt source incarnation differs from accepted evidence" = TerminalFailure WrongSource reason'
  | reason' == "scheduled backup version, length, or checksum changed" = TerminalFailure ChangedBytes reason'
  | otherwise = RetryableFailure reason'

failureText :: VerifyFailure -> Text
failureText = \case
  TerminalFailure _ text -> text
  RetryableFailure text -> text
  AwaitingEvidence text -> text

-- | Whether a failure is remembered as a decision about the receipt's
-- metadata instead of retried on a timer.
isDecision :: VerifyFailure -> Bool
isDecision = \case
  TerminalFailure ScheduleMetadataMismatch _ -> True
  AwaitingEvidence _ -> True
  _ -> False

isTerminal :: VerifyFailure -> Bool
isTerminal = \case
  TerminalFailure _ _ -> True
  RetryableFailure _ -> False
  AwaitingEvidence _ -> False

-- | A failure, and what an operator log may say of it: the verifier's own
-- words, and never a provider's, which may hold anything.
data RunFailure = RunFailure
  { failure :: !VerifyFailure
  , summary :: !Text
  }
  deriving stock (Eq, Show, Generic)

receiptFailure :: ReceiptProblem -> RunFailure
receiptFailure = \case
  ReceiptUnreadable reason' -> RunFailure (RetryableFailure reason') "the receipt cannot be read"
  ReceiptRefused reason' -> RunFailure (classifyFailure reason') (if "scheduled receipt" `T.isPrefixOf` reason' then reason' else "the receipt is malformed")
  MetadataContradicted reason' -> RunFailure (TerminalFailure ScheduleMetadataMismatch reason') reason'
  MetadataUnresolved reason' -> RunFailure (AwaitingEvidence reason') reason'

archiveFailure :: ArchiveProblem -> RunFailure
archiveFailure = \case
  ArchiveUnreadable reason' -> RunFailure (RetryableFailure reason') "the archive cannot be read"
  ArchiveRefused reason' -> RunFailure (classifyFailure reason') reason'

data CollectorOps = CollectorOps
  { objects :: !VersionedReader
  , bucketAddress :: !Text
  -- ^ The full address of the bucket's root, as receipts name objects:
  -- @gs://BUCKET/@ or @s3://BUCKET/@.
  , signingKey :: !(SigningRef -> IO (Either Text (Text, PhysicalIdentity)))
  -- ^ The HMAC key a signing Secret holds and that Secret's live UID.
  , clock :: !(IO UTCTime)
  }
  deriving stock (Generic)

-- | At most @verifications@ runs and @bytes@ archive bytes verified per
-- cycle, @concurrency@ at a time. A run refused from its receipt counts as a
-- run but not its archive's bytes; an archive larger than @bytes@ is read only
-- as a cycle's single archive. A run past the budget is deferred, never
-- skipped: "Nagare.Events.BackupCollector.Selection" says whose turn is next.
data CollectBudget = CollectBudget
  { verifications :: !Int
  , bytes :: !Integer
  , concurrency :: !Int
  }
  deriving stock (Eq, Show, Generic)

defaultCollectBudget :: CollectBudget
defaultCollectBudget = CollectBudget 64 (256 * 1024 * 1024) 4

data CollectOutcome = CollectOutcome
  { listed :: !Int
  -- ^ Objects the cycle's listings returned.
  , verified :: !Int
  , published :: !Int
  , known :: !Int
  , deferred :: !Int
  , pendingRuns :: !Int
  , waitingRuns :: !Int
  -- ^ Runs whose metadata no accepted revision has, waiting for one.
  , oldestPending :: !(Maybe UTCTime)
  , failures :: ![(Text, Text)]
  -- ^ This cycle's verification failures: run and reason.
  , blocking :: !(Maybe (Text, Text))
  -- ^ The schedule and reason that held back most of this cycle, when it
  -- deferred runs: its commonest failure, or else the budget that ran out.
  , wrote :: !Bool
  }
  deriving stock (Eq, Show, Generic)

data CollectError
  = CollectNotActive
  | CollectFeed !FeedError
  | CollectListing !Text !Text
  | CollectContended
  deriving stock (Eq, Show)

-- | The first segment of a bucket-relative prefix: @databases/@ for
-- @databases/mydb/@. Each root is listed once per cycle.
keySpaceRoot :: Text -> Text
keySpaceRoot prefix = fst (T.breakOn "/" prefix) <> "/"

-- | Start collection for a context: pin the receipts present now as the
-- baseline. Activating an active collector returns its head unchanged.
activateCollection :: FeedStore -> ContextBinding -> CollectorOps -> [BackupSchedule] -> IO (Either CollectError CollectorHead)
activateCollection store binding ops schedules = do
  observed <- observeCollector store binding
  case observed of
    Left err -> pure (Left (CollectFeed err))
    Right current | Just headValue <- observedCollectorHead current -> pure (Right headValue)
    Right current -> do
      listing <- listRoots ops schedules
      case listing of
        Left err -> pure (Left err)
        Right objectsListed -> do
          now <- ops ^. #clock
          let receipts = [object' | object' <- objectsListed, ".receipt.json" `T.isSuffixOf` versionedKey object']
              through = if null receipts then Nothing else Just (maximum (map versionedModified receipts))
              tied = [address ops (versionedKey object') | object' <- receipts, Just (versionedModified object') == through]
              state' = initialState now (Baseline through tied)
          stored <- publishFeedObject store stateKey (encodeState state')
          case stored of
            Left err -> pure (Left (CollectFeed err))
            Right digest -> do
              let headValue = CollectorHead collectorHeadVersion binding 0 initialCheckpoint digest
              replaced <- replaceCollectorHead store current headValue
              case replaced of
                Left err -> pure (Left (CollectFeed err))
                Right Replaced -> pure (Right headValue)
                Right Superseded -> do
                  again <- observeCollector store binding
                  pure (either (Left . CollectFeed) (maybe (Left CollectContended) Right . observedCollectorHead) again)

-- | A run found in a listing: its receipt version and, when uploaded, its
-- archive version.
data Found = Found
  { schedule :: !BackupSchedule
  , run :: !Text
  , receipt :: !VersionedObject
  , archive :: !(Maybe VersionedObject)
  }
  deriving stock (Generic)

-- | What a cycle found out about one due run.
data Finding
  = Verified !VerifiedRun
  | Failed !RunFailure

-- | One collection cycle.
collectOnce :: FeedStore -> ContextBinding -> CollectorOps -> CollectBudget -> [BackupSchedule] -> IO (Either CollectError CollectOutcome)
collectOnce store binding ops budget schedules = do
  loaded <- loadCollector store binding
  case loaded of
    Left err -> pure (Left err)
    Right (_, headValue, state') -> do
      decisionsRead <- readDecisions store schedules state'
      listing <- listRoots ops schedules
      case (,) <$> first CollectFeed decisionsRead <*> listing of
        Left err -> pure (Left err)
        Right (decisions, objectsListed) -> do
          now <- ops ^. #clock
          feedIds <- either (const Nothing) (^. #ids) <$> readFeedHead store binding
          let found = discover objectsListed
              fresh = sortOn (versionedModified . (^. #receipt)) [candidate | candidate <- found, isNew (state' ^. #baseline) candidate]
              recentSet = Set.fromList (state' ^. #recent)
              pendingBy = Map.fromList [(pendingKey entry, entry) | entry <- state' ^. #pending]
              due candidate = maybe True (\entry -> entry ^. #retryAfter <= now) (Map.lookup (foundKey candidate) pendingBy)
              unseen = [candidate | candidate <- fresh, maybe True (`Set.notMember` recentSet) (backupOf candidate)]
              eventOf = eventIdFor (binding ^. #identity) . completionKey
          inFeed <- lookupIds store feedIds [eventOf backup | Just backup <- map backupOf unseen]
          case inFeed of
            Left err -> pure (Left (CollectFeed err))
            Right present -> do
              let seenInFeed candidate = maybe False (\backup -> Map.member (eventOf backup) present) (backupOf candidate)
                  open' = [candidate | candidate <- unseen, not (seenInFeed candidate)]
                  known' = length fresh - length open'
                  (missingArchive, complete) = partitionArchive (filter due (filter (not . isDecided decisions . foundKey) open'))
                  byKey = Map.fromList [(foundKey candidate, candidate) | candidate <- complete]
                  dueRuns = [dueRun pendingBy candidate archive' | candidate <- complete, Just archive' <- [candidate ^. #archive]]
              work <- workThrough byKey (state' ^. #turns) dueRuns
              -- Oldest receipt first, whichever finished first.
              let results = sortOn (\(candidate, _) -> (versionedModified (candidate ^. #receipt), stored (candidate ^. #receipt))) [(candidate, finding) | (key', finding) <- work ^. #findings, Just candidate <- [Map.lookup key' byKey]]
                  successes = [(candidate, run') | (candidate, Verified run') <- results]
                  typed = [(candidate, failed) | (candidate, Failed failed) <- results] <> [(candidate, RunFailure (RetryableFailure noArchive) noArchive) | candidate <- missingArchive]
                  events' = [scheduledCompletion (candidate ^. #schedule) run' | (candidate, run') <- successes]
                  retried = [(candidate, failureText why) | (candidate, RunFailure why _) <- typed, not (isDecision why)]
                  -- A terminal failure is announced when it is first recorded:
                  -- a retry, or a restarted collector, finds it pending.
                  failures' =
                    [ event
                    | (candidate, RunFailure (TerminalFailure why detail') _) <- typed
                    , maybe True (not . isTerminal . classifyFailure . (^. #reason)) (Map.lookup (foundKey candidate) pendingBy)
                    , Right event <- [failureEvent candidate why detail']
                    ]
                  listedKeys = Set.fromList (map foundKey found)
                  -- Verified, already known, or no longer listed: nothing is pending.
                  resolved =
                    Set.fromList
                      ( map (foundKey . fst) successes
                          <> [foundKey candidate | candidate <- found, Just backup <- [backupOf candidate], Set.member backup recentSet || seenInFeed candidate]
                          <> [key' | key' <- Map.keys pendingBy, Set.notMember key' listedKeys]
                      )
                  taken = map fst (work ^. #findings)
              points <- chainedPoints now (work ^. #keys) found successes
              committed <-
                commit
                  store
                  binding
                  now
                  CycleResult
                    { startedAt = headValue ^. #generation
                    , started = state'
                    , startedDecisions = decisions
                    , candidates = events' <> failures'
                    , freshen = gradeSchedules now schedules points
                    , updates = Map.fromList [(foundKey candidate, failedEntry pendingBy now (foundKey candidate) candidate reason') | (candidate, reason') <- retried]
                    , backups = Map.fromList [(foundKey candidate, backup) | (candidate, _) <- typed, Just backup <- [backupOf candidate]]
                    , resolved
                    , listedKeys
                    , waits = Set.fromList [foundKey candidate | (candidate, RunFailure (AwaitingEvidence _) _) <- typed]
                    , settles = Set.fromList [foundKey candidate | (candidate, RunFailure (TerminalFailure ScheduleMetadataMismatch _) _) <- typed]
                    , evidences = decisions ^. #evidences
                    , taken = Set.fromList taken
                    , turnsAfter = work ^. #turns
                    }
              pure $ do
                (wrote', stateAfter, waiting') <- committed
                let deferred' = length dueRuns - length taken
                pure
                  CollectOutcome
                    { listed = length objectsListed
                    , verified = length successes
                    , published = length events'
                    , known = known'
                    , deferred = deferred'
                    , pendingRuns = length (stateAfter ^. #pending) + stateAfter ^. #dropped
                    , waitingRuns = waiting'
                    , oldestPending = if null (stateAfter ^. #pending) then Nothing else Just (minimum (map (^. #firstSeen) (stateAfter ^. #pending)))
                    , failures = [(candidate ^. #run, failureText (failed ^. #failure)) | (candidate, failed) <- typed]
                    , blocking =
                        if deferred' == 0
                          then Nothing
                          else
                            commonest [(candidate ^. #schedule . #label, failed ^. #summary) | (candidate, failed) <- typed]
                              <|> listToMaybe [(run' ^. #schedule, work ^. #limit) | run' <- dueRuns, runKey run' `notElem` taken]
                    , wrote = wrote'
                    }
  where
    noArchive = "the receipt has no backup object"
    -- Check receipts, then read the archives that fit. A run in neither
    -- 'findings' was deferred.
    workThrough byKey turns dueRuns = do
      let plan = planCycle (budget ^. #verifications) (budget ^. #bytes) turns dueRuns
          labels run' = maybe [] (\candidate -> [candidate ^. #schedule]) (Map.lookup (runKey run') byKey)
          -- The reserved run's archive, when it takes the whole cycle.
          takesAll run' = run' ^. #size > budget ^. #bytes
      firstKeys <- signingKeys (concatMap labels (maybe [] pure (plan ^. #first')))
      reserved' <- traverse (\run' -> (,) run' <$> checkFound firstKeys byKey run') (plan ^. #first')
      case reserved' of
        Just (run', Right checked) | takesAll run' -> do
          finding <- readArchive byKey run' checked
          pure (worked plan turns dueRuns firstKeys [] [(runKey run', finding)] (Just run') bytesSpent)
        _ -> do
          keys <- signingKeys (nubOrdOn (^. #label) (concatMap labels (maybe [] pure (plan ^. #first') <> plan ^. #order)))
          others <- inWaves (max 1 (budget ^. #concurrency)) (\run' -> (,) run' <$> checkFound keys byKey run') (plan ^. #order)
          let checks = maybe [] pure reserved' <> others
              passed = Map.fromList [(runKey run', checked) | (run', Right checked) <- checks]
              refused = [(runKey run', Failed failed) | (run', Left failed) <- checks]
              admission = admit (budget ^. #bytes) turns [run' | (run', Right _) <- checks]
          read' <- inWaves (max 1 (budget ^. #concurrency)) (\run' -> traverse (fmap (runKey run',) . readArchive byKey run') (Map.lookup (runKey run') passed)) (admission ^. #admitted)
          let limit = if length (admission ^. #admitted) < Map.size passed then bytesSpent else runsSpent
          pure (worked plan turns dueRuns keys (plan ^. #order) (refused <> catMaybes read') (admission ^. #alone) limit)
    worked plan turns dueRuns keys examined findings alone' limit =
      Worked
        { findings
        , keys
        , turns = nextTurns (budget ^. #bytes) turns plan examined (Set.fromList (map fst findings)) alone' dueRuns
        , limit
        }
    bytesSpent = "the cycle's budget of " <> T.pack (show (budget ^. #bytes `div` (1024 * 1024))) <> " MiB of archives is used up"
    runsSpent = "the cycle's budget of " <> T.pack (show (budget ^. #verifications)) <> " runs is used up"
    dueRun pendingBy candidate archive' =
      DueRun
        { schedule = candidate ^. #schedule . #label
        , receipt = stored (candidate ^. #receipt)
        , archive = stored archive'
        , modified = versionedModified (candidate ^. #receipt)
        , size = versionedSize archive'
        , retryAt = (^. #retryAfter) <$> Map.lookup (foundKey candidate) pendingBy
        }
    checkFound keys byKey run' = case Map.lookup (runKey run') byKey of
      Nothing -> pure (Left (RunFailure (RetryableFailure noArchive) noArchive))
      Just candidate -> case Map.lookup (run' ^. #schedule) keys of
        Just (Right key) ->
          first receiptFailure
            <$> checkScheduledReceiptAt
              (readAt ops)
              (candidate ^. #schedule . #expectations)
              key
              ListedRun
                { run = candidate ^. #run
                , objectAddress = run' ^. #archive . #name
                , objectVersion = run' ^. #archive . #version
                , receiptVersion = run' ^. #receipt . #version
                }
        Just (Left failed) -> pure (Left failed)
        Nothing -> pure (Left (RunFailure (RetryableFailure "the signing key was not read") "the signing key cannot be read"))
    readArchive byKey run' checked = either (Failed . archiveFailure) verifiedRun <$> verifyCheckedArchiveAt (digestAt ops) checked
      where
        verifiedRun evidence = Verified (VerifiedRun evidence (versionedModified . (^. #receipt) <$> Map.lookup (runKey run') byKey))
    -- EP-288: each schedule's newest verified point counts only when every
    -- run it depends on is listed with its archive and an authenticated
    -- receipt, so the freshness event agrees with @server status@. A broken
    -- point records nothing new; the schedule ages from its last intact one.
    chainedPoints now keys found successes = do
      let newestOf =
            Map.fromListWith
              (\left right -> if fst left >= fst right then left else right)
              [ (candidate ^. #schedule . #label, (point, (candidate, run')))
              | (candidate, run') <- successes
              , Just point <- [scheduledRecoveryPoint (scheduledReceipt (run' ^. #evidence))]
              , point <= now
              ]
      checked <- traverse (\(point, (candidate, run')) -> (point,) <$> chainHolds keys found candidate run') newestOf
      pure (Map.mapMaybe (\(point, holds) -> if holds then Just point else Nothing) checked)
    chainHolds keys found candidate run' = case (Map.lookup label keys, start ^. #link >>= (^. #base)) of
      (_, Nothing) -> pure True
      (Just (Right key), Just _) -> isRight <$> resolveChainWith (lookupRun key) start
      _ -> pure False
      where
        label = candidate ^. #schedule . #label
        start = receiptChainRun (run' ^. #evidence)
        lookupRun key selected = case [other | other <- found, other ^. #schedule . #label == label, other ^. #run == selected, isJust (other ^. #archive)] of
          [other] ->
            listedChainRun
              (\fullAddress version path -> maybe (pure (Left "no version")) (\exact -> readAt ops fullAddress exact path) version)
              key
              (address ops (versionedKey (other ^. #receipt)))
              (Just (versionedVersion (other ^. #receipt)))
              selected
          _ -> pure Nothing
    discover objectsListed =
      let byKey = Map.fromList [(versionedKey object', object') | object' <- objectsListed]
       in [ Found schedule' run' receipt' (Map.lookup archiveKey byKey)
          | schedule' <- schedules
          , receipt' <- objectsListed
          , Just rest <- [T.stripPrefix (schedule' ^. #keyPrefix) (versionedKey receipt')]
          , Just archiveRest <- [T.stripSuffix ".receipt.json" rest]
          , let run' = fst (T.breakOn "." archiveRest)
                archiveKey = schedule' ^. #keyPrefix <> archiveRest
          , not (T.null run') && not ("/" `T.isInfixOf` archiveRest)
          ]
    isNew baselineValue candidate =
      let modified = versionedModified (candidate ^. #receipt)
       in case baselineValue ^. #through of
            Nothing -> True
            Just through'
              | modified > through' -> True
              | modified == through' -> address ops (versionedKey (candidate ^. #receipt)) `notElem` baselineValue ^. #at
              | otherwise -> False
    backupOf candidate = do
      archive' <- candidate ^. #archive
      pure (backupIdFor ScheduledBackup (candidate ^. #schedule . #owner) (candidate ^. #run) (stored archive') (stored (candidate ^. #receipt)))
    stored object' = StoredVersion (address ops (versionedKey object')) (versionedVersion object')
    failureEvent candidate why detail' = do
      key <- mkSourceKey ("database.backup.failed:" <> candidate ^. #schedule . #label <> ":" <> candidate ^. #run)
      pure
        EventCandidate
          { key
          , resource = candidate ^. #schedule . #source
          , occurredAt = Just (stamp (versionedModified (candidate ^. #receipt)))
          , evidence = []
          , payload =
              BackupFailedPayload
                BackupFailure
                  { schedule = candidate ^. #schedule . #label
                  , run = candidate ^. #run
                  , receipt = stored (candidate ^. #receipt)
                  , archive = stored <$> candidate ^. #archive
                  , reason = why
                  , detail = detail'
                  }
          }
    foundKey candidate = (candidate ^. #schedule . #label, stored (candidate ^. #receipt))
    partitionArchive candidates = ([c | c <- candidates, isNothing (c ^. #archive)], [c | c <- candidates, isJust (c ^. #archive)])
    signingKeys chosenSchedules = do
      fetched <- traverse (\schedule' -> (,) (schedule' ^. #label) <$> checkedKey schedule') chosenSchedules
      pure (Map.fromList fetched)
    checkedKey schedule' = do
      answer <- (ops ^. #signingKey) (schedule' ^. #signing)
      pure $ case answer of
        Left reason' -> Left (RunFailure (RetryableFailure ("the signing key cannot be read: " <> reason')) "the signing key cannot be read")
        Right (key, uid)
          | uid == schedule' ^. #signing . #incarnation -> Right key
          | otherwise -> Left (RunFailure (RetryableFailure wrongSecret) wrongSecret)
    wrongSecret = "the signing Secret is not the recorded incarnation"

-- | What a cycle did with its due runs: those it finished with, the signing
-- keys it read, whose turn is next and the budget that ran out.
data Worked = Worked
  { findings :: ![((Text, StoredVersion), Finding)]
  , keys :: !(Map Text (Either RunFailure Text))
  , turns :: !Turns
  , limit :: !Text
  }
  deriving stock (Generic)

-- | The pair named most often, the first of them in label order.
commonest :: [(Text, Text)] -> Maybe (Text, Text)
commonest pairs = listToMaybe (map fst (sortOn (Down . snd) (Map.toAscList (Map.fromListWith (+) [(pair, 1 :: Int) | pair <- pairs]))))

-- | Bucket-relative key to the full object address receipts use.
address :: CollectorOps -> Text -> Text
address ops key = ops ^. #bucketAddress <> key

readAt :: CollectorOps -> Text -> Text -> FilePath -> IO (Either Text StoredObject)
readAt ops fullAddress version path = withinBucket ops fullAddress (\key -> readVersionToFile (ops ^. #objects) key version path)

digestAt :: CollectorOps -> Text -> Text -> IO (Either Text ObjectDigest)
digestAt ops fullAddress version = withinBucket ops fullAddress (\key -> digestVersion (ops ^. #objects) key version)

withinBucket :: CollectorOps -> Text -> (Text -> IO (Either Text a)) -> IO (Either Text a)
withinBucket ops fullAddress continue =
  maybe (pure (Left "a receipt names an object outside the backup bucket")) continue (T.stripPrefix (ops ^. #bucketAddress) fullAddress)

-- | Every live object under the schedules' key-space roots, one complete
-- listing per root.
listRoots :: CollectorOps -> [BackupSchedule] -> IO (Either CollectError [VersionedObject])
listRoots ops schedules = go [] (nub (map (keySpaceRoot . (^. #keyPrefix)) schedules))
  where
    go acc [] = pure (Right (concat (reverse acc)))
    go acc (root : rest) = do
      listedObjects <- listLiveVersions (ops ^. #objects) root
      case listedObjects of
        Left reason' -> pure (Left (CollectListing root reason'))
        Right entries -> go (entries : acc) rest

inWaves :: Int -> (a -> IO b) -> [a] -> IO [b]
inWaves _ _ [] = pure []
inWaves width action items = do
  let (wave, rest) = splitAt width items
  done <- mapConcurrently action wave
  (done <>) <$> inWaves width action rest

pendingKey :: PendingRun -> (Text, StoredVersion)
pendingKey entry = (entry ^. #schedule, entry ^. #receipt)

-- | A failure doubles its run's backoff from five minutes, up to six hours.
failedEntry :: Map (Text, StoredVersion) PendingRun -> UTCTime -> (Text, StoredVersion) -> Found -> Text -> PendingRun
failedEntry existing now key' candidate reason' =
  let previous' = Map.lookup key' existing
      attempts' = maybe 1 ((+ 1) . (^. #attempts)) previous'
      backoff = min (6 * 3600) (300 * 2 ^ min 7 (attempts' - 1)) :: NominalDiffTime
   in PendingRun
        { schedule = fst key'
        , run = candidate ^. #run
        , receipt = snd key'
        , reason = reason'
        , firstSeen = maybe now (^. #firstSeen) previous'
        , attempts = attempts'
        , retryAfter = addUTCTime backoff now
        }

loadCollector :: FeedStore -> ContextBinding -> IO (Either CollectError (ObservedCollector, CollectorHead, CollectorState))
loadCollector store binding = do
  observed <- observeCollector store binding
  case observed of
    Left err -> pure (Left (CollectFeed err))
    Right current -> case observedCollectorHead current of
      Nothing -> pure (Left CollectNotActive)
      Just headValue -> do
        bytes' <- readFeedObject store stateKey (headValue ^. #state)
        pure $ case bytes' >>= decodeState of
          Left err -> Left (CollectFeed err)
          Right state' -> Right (current, headValue, state')

-- | The receipts whose metadata was decided, for the schedules of a cycle:
-- those waiting under each schedule's present accepted evidence, and those
-- settled. A group waiting under other evidence is due again.
data Decisions = Decisions
  { evidences :: !(Map Text ContentDigest)
  , waiting :: !(Map Text (Set Text))
  , settled :: !(Map Text (Set Text))
  }
  deriving stock (Eq, Generic)

readDecisions :: FeedStore -> [BackupSchedule] -> CollectorState -> IO (Either FeedError Decisions)
readDecisions store schedules state' = do
  waiting' <- traverse (readReceiptSet store . (^. #receipts)) (Map.filterWithKey (\label group' -> Map.lookup label evidences' == Just (group' ^. #evidence)) (state' ^. #waiting))
  settled' <- traverse (readReceiptSet store) (Map.restrictKeys (state' ^. #settled) (Map.keysSet evidences'))
  pure (Decisions evidences' <$> sequence waiting' <*> sequence settled')
  where
    evidences' = Map.fromList [(schedule' ^. #label, acceptedEvidence schedule') | schedule' <- schedules]

isDecided :: Decisions -> (Text, StoredVersion) -> Bool
isDecided decisions (label, receipt') = any (maybe False (Set.member (receiptFingerprint receipt')) . Map.lookup label) [decisions ^. #waiting, decisions ^. #settled]

-- | What a cycle found, to be committed on the head it started from or, when
-- another collector replaced that one, reconciled with what it wrote.
data CycleResult = CycleResult
  { startedAt :: !Integer
  , started :: !CollectorState
  , startedDecisions :: !Decisions
  , candidates :: ![EventCandidate]
  , freshen :: !(Map Text ScheduleFreshness -> (Map Text ScheduleFreshness, [EventCandidate]))
  , updates :: !(Map (Text, StoredVersion) PendingRun)
  , backups :: !(Map (Text, StoredVersion) Text)
  -- ^ The backup each run that failed would complete.
  , resolved :: !(Set (Text, StoredVersion))
  , listedKeys :: !(Set (Text, StoredVersion))
  , waits :: !(Set (Text, StoredVersion))
  , settles :: !(Set (Text, StoredVersion))
  , evidences :: !(Map Text ContentDigest)
  , taken :: !(Set (Text, StoredVersion))
  , turnsAfter :: !Turns
  }
  deriving stock (Generic)

-- | Commit a cycle on the current head: an observation at the chain's next
-- sequence, adopting an orphan there first, then the new state's pages, the
-- state, and the head over both in one conditional write. A head another
-- collector replaced is reread and the cycle reconciled with it, at most
-- three times: candidates it already observed are dropped, a run it verified
-- or decided is not made pending again, and its turns stand.
commit :: FeedStore -> ContextBinding -> UTCTime -> CycleResult -> IO (Either CollectError (Bool, CollectorState, Int))
commit store binding now result = attempt' (3 :: Int)
  where
    attempt' remaining = do
      loaded <- loadCollector store binding
      case loaded of
        Left err -> pure (Left err)
        Right (observed, headValue, state') -> do
          let moved = headValue ^. #generation /= result ^. #startedAt
          reconciled <- reconcile moved state'
          case reconciled of
            Left err -> pure (Left (CollectFeed err))
            Right (withPending, wanted, waitingCount) ->
              if null wanted && withPending == state'
                then pure (Right (False, state', waitingCount))
                else do
                  appended <- appendObservation headValue wanted
                  case appended of
                    Left err -> pure (Left err)
                    Right (chain', added) -> do
                      let keysOf which = mapMaybe which added
                          state'' =
                            withPending
                              { recent = take recentBound (keysOf backupIdOf <> state' ^. #recent)
                              , announced = take recentBound (keysOf failureKeyOf <> state' ^. #announced)
                              }
                      stored <- publishFeedObject store stateKey (encodeState state'')
                      case stored of
                        Left err -> pure (Left (CollectFeed err))
                        Right digest -> do
                          replaced <- replaceCollectorHead store observed headValue {generation = headValue ^. #generation + 1, chain = chain', state = digest}
                          case replaced of
                            Left err -> pure (Left (CollectFeed err))
                            Right Replaced -> pure (Right (True, state'', waitingCount))
                            Right Superseded
                              | remaining > 1 -> attempt' (remaining - 1)
                              | otherwise -> pure (Left CollectContended)
    -- The state after this cycle on the head just read, and the events to
    -- observe with it. The pages the state names are published here.
    reconcile moved state' = do
      feedIds <- either (const Nothing) (^. #ids) <$> readFeedHead store binding
      let eventOf = eventIdFor (binding ^. #identity)
          backupIds = if moved then Map.elems (result ^. #backups) else []
      looked <- lookupIds store feedIds ([eventOf (candidate ^. #key) | candidate <- result ^. #candidates, isJust (failureKeyOf candidate)] <> map (eventOf . completionKey) backupIds)
      case looked of
        Left err -> pure (Left err)
        Right inFeed -> do
          let recentSet = Set.fromList (state' ^. #recent)
              announcedSet = Set.fromList (state' ^. #announced)
              observedBefore candidate = case (backupIdOf candidate, failureKeyOf candidate) of
                (Just backup, _) -> Set.member backup recentSet
                (_, Just key') -> Set.member key' announcedSet || Map.member (eventOf (candidate ^. #key)) inFeed
                _ -> False
              (graded, freshnessEvents) = (result ^. #freshen) (state' ^. #freshness)
              wanted = [candidate | candidate <- result ^. #candidates, not (observedBefore candidate)] <> freshnessEvents
              -- Runs another collector completed meanwhile.
              completed = Map.keysSet (Map.filter (\backup -> Set.member backup recentSet || Map.member (eventOf (completionKey backup)) inFeed) (result ^. #backups))
          decided <- decide moved state' completed
          pure $ do
            (waiting', settled', isDecidedNow, waitingCount) <- decided
            let before = Map.fromList [(pendingKey entry, entry) | entry <- result ^. #started . #pending]
                latest = Map.fromList [(pendingKey entry, entry) | entry <- state' ^. #pending]
                -- An entry another collector changed since this cycle began is newer than ours.
                untouched key' = not moved || Map.lookup key' latest == Map.lookup key' before
                ours = Map.filterWithKey (\key' _ -> untouched key' && Set.notMember key' completed) (result ^. #updates)
                theirs = Map.filterWithKey (\key' _ -> Set.notMember key' (result ^. #resolved)) latest
                merged = Map.filterWithKey (\key' _ -> not (isDecidedNow key')) (Map.union ours theirs)
                (kept, overflow) = splitAt pendingBound (sortOn (^. #firstSeen) (Map.elems merged))
            pure
              ( state'
                  { pending = kept
                  , dropped = length overflow
                  , freshness = graded
                  , turns = turnsOn state'
                  , waiting = waiting'
                  , settled = settled'
                  }
              , wanted
              , waitingCount
              )
    turnsOn state'
      | state' ^. #turns == result ^. #started . #turns = result ^. #turnsAfter
      | otherwise = state' ^. #turns & #reserved %~ (>>= \wanted -> if Set.member (wanted ^. #schedule, wanted ^. #receipt) (result ^. #taken) then Nothing else Just wanted)
    -- The waits and final decisions after this cycle. One is forgotten when a
    -- complete listing no longer shows its receipt; a schedule this cycle was
    -- not given keeps its own unread.
    decide moved state' completed = do
      let labels = Map.toList (result ^. #evidences)
          -- Evidence another collector recorded meanwhile, that is neither
          -- what this cycle started from nor its own, is newer than ours.
          newer label theirs = moved && Just theirs /= Map.lookup label (result ^. #evidences) && Just theirs /= (Map.lookup label (result ^. #started . #waiting) <&> (^. #evidence))
          mine :: (CycleResult -> Set (Text, StoredVersion)) -> Text -> Set Text
          mine field label = Set.fromList [receiptFingerprint receipt' | key'@(label', receipt') <- Set.toList (field result), label' == label, Set.notMember key' completed]
          listedNow = Map.fromListWith Set.union [(label, Set.singleton (receiptFingerprint receipt')) | (label, receipt') <- Set.toList (result ^. #listedKeys)]
          stillThere startedWith label entry = Set.member entry (Map.findWithDefault Set.empty label listedNow) || (moved && Set.notMember entry (Map.findWithDefault Set.empty label startedWith))
          decideOne (label, evidence') = do
            let group' = Map.lookup label (state' ^. #waiting)
                stale = maybe False (newer label . (^. #evidence)) group'
                settledBefore = Map.findWithDefault emptyReceiptSet label (state' ^. #settled)
            settledRead <- readReceiptSet store settledBefore
            waitingRead <- maybe (pure (Right Set.empty)) (readReceiptSet store . (^. #receipts)) group'
            case (,) <$> settledRead <*> waitingRead of
              Left err -> pure (Left err)
              Right (settledHeld, waitingHeld) -> do
                let settledNow = Set.filter (stillThere (result ^. #startedDecisions . #settled) label) settledHeld <> mine (^. #settles) label
                    current = if fmap (^. #evidence) group' == Just evidence' then Set.filter (stillThere (result ^. #startedDecisions . #waiting) label) waitingHeld else Set.empty
                    waitingNow = (if stale then waitingHeld else (current <> mine (^. #waits) label) Set.\\ mine (^. #resolved) label) Set.\\ settledNow
                    evidenceNow = maybe evidence' (\held -> if stale then held ^. #evidence else evidence') group'
                settledSet <- writeReceiptSet store settledBefore settledNow
                waitingSet <- writeReceiptSet store (maybe emptyReceiptSet (^. #receipts) group') waitingNow
                pure ((\s w -> (label, WaitGroup evidenceNow w, s, waitingNow, settledNow)) <$> settledSet <*> waitingSet)
      done <- traverse decideOne labels
      pure $ do
        entries <- sequence done
        let given = Map.keysSet (result ^. #evidences)
            others :: Map Text a -> Map Text a
            others = (`Map.withoutKeys` given)
            decidedBy = Map.fromList [(label, waitingNow <> settledNow) | (label, _, _, waitingNow, settledNow) <- entries]
        pure
          ( others (state' ^. #waiting) <> Map.fromList [(label, group') | (label, group', _, waitingNow, _) <- entries, not (Set.null waitingNow)]
          , others (state' ^. #settled) <> Map.fromList [(label, held) | (label, _, held, _, settledNow) <- entries, not (Set.null settledNow)]
          , \(label, receipt') -> maybe False (Set.member (receiptFingerprint receipt')) (Map.lookup label decidedBy)
          , sum [Set.size waitingNow | (_, _, _, waitingNow, _) <- entries]
          )
    -- An orphan at the next sequence is committed history: its candidates
    -- were verified. It is appended over first, then ours after it.
    appendObservation headValue wanted
      | null wanted = pure (Right (headValue ^. #chain, []))
      | otherwise = go (headValue ^. #chain) [] wanted (3 :: Int)
      where
        go position added pendingCandidates budgetLeft = do
          let observation = Observation observationVersion (position ^. #next) (position ^. #previous) (stamp now) pendingCandidates
          outcome <- publishObservation store observation
          case outcome of
            Left err -> pure (Left (CollectFeed err))
            Right Published -> pure (Right (advance position observation, pendingCandidates <> added))
            Right (Orphan orphan)
              | budgetLeft <= 1 -> pure (Left CollectContended)
              | otherwise -> do
                  let adopted = orphan ^. #events
                      identities = Set.fromList (mapMaybe onceKey adopted)
                      remaining' = [candidate | candidate <- pendingCandidates, maybe True (`Set.notMember` identities) (onceKey candidate)]
                      position' = advance position orphan
                  if null remaining'
                    then pure (Right (position', adopted <> added))
                    else go position' (adopted <> added) remaining' (budgetLeft - 1)
    advance position observation = SourceCheckpoint (position ^. #next + 1) (Just (observationDigest observation))
    -- A completion and a failure are observed once; a grade may move again.
    onceKey candidate = backupIdOf candidate <|> failureKeyOf candidate
    backupIdOf candidate = case candidate ^. #payload of
      BackupCompletedPayload completion -> Just (completion ^. #backup)
      _ -> Nothing
    failureKeyOf candidate = case candidate ^. #payload of
      BackupFailedPayload _ -> Just (sourceKeyText (candidate ^. #key))
      _ -> Nothing

-- | Grade each schedule the cycle was given from its newest verified
-- recovery point, and the events of the grades that moved. A schedule the
-- cycle was not given drops out, so a retired database never grades to
-- breached; one with no verified point, no objective or only a point in the
-- future records nothing new; a first grade is recorded without an event.
gradeSchedules :: UTCTime -> [BackupSchedule] -> Map Text UTCTime -> Map Text ScheduleFreshness -> (Map Text ScheduleFreshness, [EventCandidate])
gradeSchedules now schedules points recorded =
  (Map.fromList [(label, entry) | (label, entry, _) <- graded], [event | (_, _, Just event) <- graded])
  where
    graded = mapMaybe gradeOne (filter (^. #graded) schedules)
    gradeOne schedule' = do
      let label = schedule' ^. #label
          earlier = Map.lookup label recorded
      newest' <- maximumMaybe (maybe [] (\entry -> [entry ^. #newest]) earlier <> maybe [] pure (Map.lookup label points))
      let previous' = earlier >>= (^. #grade)
          keep = (label, ScheduleFreshness newest' previous', Nothing)
      pure $ case (listToMaybe (map scheduledObjective (schedule' ^. #expectations)), previous') of
        (Nothing, _) -> keep
        (Just objective', _) -> case gradeOf (backupFreshness objective' now [newest']) of
          Nothing -> keep
          Just (current, _) | previous' == Nothing || previous' == Just current -> (label, ScheduleFreshness newest' (Just current), Nothing)
          Just (current, age) -> case (previous', changeEvent schedule' objective' newest' current age) of
            (Just from', Right event) -> (label, ScheduleFreshness newest' (Just current), Just (event from'))
            -- A key the alphabet refuses records nothing new.
            _ -> keep
    gradeOf = \case
      Fresh age -> Just (GradeFresh, age)
      Deteriorating age -> Just (GradeDeteriorating, age)
      Breached age -> Just (GradeBreached, age)
      NoRecoveryPoint -> Nothing
      FutureRecoveryPoint -> Nothing
    changeEvent schedule' objective' newest' current age = do
      key <- mkSourceKey ("database.backup.freshness:" <> schedule' ^. #label <> ":" <> freshnessGradeText current <> ":" <> T.toLower (T.pack (formatTime defaultTimeLocale "%Y%m%dT%H%M%SZ" newest')))
      pure $ \from' ->
        EventCandidate
          { key
          , resource = schedule' ^. #source
          , occurredAt = Nothing
          , evidence = []
          , payload =
              FreshnessChangedPayload
                FreshnessChange
                  { schedule = schedule' ^. #label
                  , from = from'
                  , to = current
                  , objective = case objective' of
                      HourlyRecoveryPoint -> HourlyObjective
                      DailyRecoveryPoint -> DailyObjective
                  , newestRecoveryPoint = stamp newest'
                  , ageSeconds = age
                  }
          }
    maximumMaybe = \case
      [] -> Nothing
      values -> Just (maximum values)

recentBound, pendingBound :: Int
recentBound = 256
pendingBound = 256

stamp :: UTCTime -> Text
stamp = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ"
