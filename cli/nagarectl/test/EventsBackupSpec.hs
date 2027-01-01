{-# LANGUAGE OverloadedStrings #-}

-- | EP-233: verified scheduled database backups become
-- @database.backup.completed@ events through the real receipt verifier and
-- the real feed materializer, over a faultable versioned bucket and a
-- virtual clock.
module EventsBackupSpec (eventsBackupTests) where

import AppDatabaseSpec (alpha, pgServer, scopeAndNative, snapshotWith)
import Control.Concurrent.Async (concurrently)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Either (isLeft, isRight)
import Data.Foldable (for_)
import Data.Generics.Labels ()
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), addUTCTime)
import Data.Traversable (for)
import Data.Vector qualified as V
import EventsScheduleHistorySpec (coveredAppDatabase)
import InventoryObjectOpsSpec (fakeObjectOps)
import InventoryTransactionSpec (fixtureBinding, preparedFixtureFrom)
import Nagare.Database.AppDatabase.Backup (AppDatabaseBackup (..))
import Nagare.Dsl.Database (Engine (..))
import Nagare.Dsl.Prelude
import Nagare.Events.Backup
import Nagare.Events.BackupCollector
import Nagare.Events.BackupSources (resolveSchedules)
import Nagare.Events.Envelope (encodeEnvelope, eventIdFor, eventIdText)
import Nagare.Events.Materialize
import Nagare.Events.Read
import Nagare.Events.Receipts (observeCollector, observedCollectorHead, replaceCollectorHead, stateKey)
import Nagare.Events.Source
import Nagare.Events.Store
import Nagare.Inventory.Actor (anonymousOperator)
import Nagare.Inventory.Adapter (AdapterExecution (AdapterEffectCompleted), RecoveryDecision (RecoverySafeToRetry))
import Nagare.Inventory.Backup (ScheduledReceiptExpectation (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.BackupReceipt (scheduledAppDatabaseReceiptExpectationFromCronJob)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute (TransactionResult (Converged), applyReviewed)
import Nagare.Inventory.Journal (mkTransactionId)
import Nagare.Inventory.ScheduledStatus (ScheduledStatusKind (..), scheduledStatusSources)
import Nagare.Inventory.ScheduledStore (VersionedObject (..))
import Nagare.Inventory.Store (InventoryStore, ScopeRevision (..), newObjectStore)
import Nagare.Inventory.Store.S3 (parseVersionListing)
import Nagare.Resource.Inventory (Declaration (Managed), declarations, scopeBundles, snapshotScopes)
import Nagare.Resource.Types
import Nagare.Test.DataFixtures (localMinioBackend)
import Nagare.Test.World.BackupBucket
import Test.Tasty
import Test.Tasty.HUnit

eventsBackupTests :: TestTree
eventsBackupTests =
  testGroup
    "Events.Backup"
    [ testCase "one verified scheduled PostgreSQL run is one completion event, after a restart too" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        outcome <- collect world
        (outcome ^. #verified, outcome ^. #published) @?= (1, 1)
        events <- publishedEvents world
        length events @?= 1
        case events of
          [BackupCompletedPayload completion] -> do
            completion ^. #origin @?= ScheduledBackup
            completion ^. #run @?= run1
            completion ^. #archive . #version @?= "v1"
            completion ^. #recoveryPoint @?= Just "2026-11-17T00:00:00Z"
            completion ^. #completedAt @?= Just "2026-11-17T00:01:01Z"
            completion ^. #backup @?= backupIdFor ScheduledBackup ownerScope run1 (StoredVersion (archiveAddress run1) "v1") (StoredVersion (receiptAddress run1) "v2")
          other -> assertFailure ("expected one completion, got " <> show other)
        again <- collect world
        (again ^. #published, again ^. #known, again ^. #wrote) @?= (0, 1, False)
        restarted <- restart world
        afterRestart <- collect restarted
        (afterRestart ^. #published, afterRestart ^. #known) @?= (0, 1)
        stillOne <- publishedEvents restarted
        length stillOne @?= 1
    , testCase "runs present at activation are the baseline; later receipts, even for an earlier archive, are announced" $ do
        world <- newWorld
        uploadRun world run4 (minutes 0) validRun
        uploadRun world run1 (minutes 1) validRun
        uploadArchiveOnly world run2 (minutes 2)
        activate world
        uploadReceiptFor world run2 (minutes 3)
        uploadRun world run3 (minutes 4) validRun
        outcome <- collect world
        outcome ^. #published @?= 2
        runs <- map completionRun <$> publishedEvents world
        runs @?= [Just run2, Just run3]
    , testCase "a run that fails verification stays pending with its reason and never starves a later valid run" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun {signingHex = T.replicate 64 "b"}
        uploadRun world run2 (minutes 2) validRun {pvc = otherUid}
        uploadRun world run3 (minutes 3) validRun {archiveBytes = "changed", signedArchive = "original"}
        uploadRun world run4 (minutes 4) validRun {archiveBytes = "trunc", signedArchive = "truncated archive"}
        uploadRun world run5 (minutes 5) validRun {metadataEdit = KeyMap.insert "keep" (Aeson.Number 3)}
        uploadReceiptOnly world run6 (minutes 6)
        uploadRun world run7 (minutes 7) validRun
        uploadRun world run8 (minutes 8) unknownRevision
        outcome <- collect world
        outcome ^. #published @?= 1
        map fst (outcome ^. #failures) @?= [run1, run2, run3, run4, run5, run8, run6]
        -- run5 contradicts the revision it names and is settled; run8 names one
        -- accepted history does not hold and waits for it. Neither is pending.
        (outcome ^. #pendingRuns, outcome ^. #waitingRuns) @?= (5, 1)
        outcome ^. #oldestPending @?= Just (minutes 10)
        assertBool "each reason is named" (all (not . T.null . snd) (outcome ^. #failures))
        published' <- publishedEvents world
        mapMaybe completionRun published' @?= [run7]
        -- EP-276: the failures no later cycle can clear are announced once;
        -- an unknown revision and a missing archive are not.
        failuresOf published' @?= [(run1, BadSignature), (run2, WrongSource), (run3, ChangedBytes), (run4, ChangedBytes), (run5, ScheduleMetadataMismatch)]
        -- Backoff: the next cycle five minutes later does not retry yet.
        advance world 60
        retry <- collect world
        (retry ^. #failures, retry ^. #pendingRuns, retry ^. #waitingRuns) @?= ([], 5, 1)
        -- A retry after the backoff, by a restarted collector, announces none again.
        advance world 3600
        restarted <- restart world
        again <- collect restarted
        map fst (again ^. #failures) @?= [run1, run2, run3, run4, run6]
        failuresOf <$> publishedEvents restarted >>= (@?= failuresOf published')
    , testCase "freshness moves fresh, deteriorating, breached and fresh again; a restart repeats none (EP-276)" $ do
        world <- newWorld
        activate world
        -- 00:10: a run whose point is 00:05 grades fresh, recorded without an event.
        uploadRun world run1 (minutes 6) validRun {pointAt = "2026-11-17T00:05:00Z"}
        _ <- collect world
        freshnessOf <$> publishedEvents world >>= (@?= [])
        -- Uploads stop: 00:40 passes the half-hour warning, 01:10 the hour.
        advance world 1800
        _ <- collect world
        restarted <- restart world
        _ <- collect restarted
        advance world 1800
        _ <- collect restarted
        _ <- collect restarted
        -- A new upload makes it fresh again.
        uploadRun world run2 (minutes 68) validRun {pointAt = "2026-11-17T01:08:00Z"}
        _ <- collect restarted
        _ <- collect restarted
        changes' <- freshnessOf <$> publishedEvents restarted
        map (\change -> (change ^. #from, change ^. #to)) changes'
          @?= [(GradeFresh, GradeDeteriorating), (GradeDeteriorating, GradeBreached), (GradeBreached, GradeFresh)]
        map (^. #newestRecoveryPoint) changes' @?= ["2026-11-17T00:05:00Z", "2026-11-17T00:05:00Z", "2026-11-17T01:08:00Z"]
        map (^. #objective) changes' @?= [HourlyObjective, HourlyObjective, HourlyObjective]
    , testCase "a point whose chain is broken does not refresh its schedule; an intact successor does (EP-288)" $ do
        world <- newWorld
        activate world
        let full = validRun {pointAt = "2026-11-17T00:05:00Z", chainAt = Just (chainOf run1 Nothing Nothing)}
            fullDigest = digestText (contentDigest (receiptBytes run1 full))
        uploadRun world run1 (minutes 6) full
        _ <- collect world
        -- 01:10: an increment whose base receipt is not the one listed.
        advance world 3600
        uploadRun world run2 (minutes 66) validRun {pointAt = "2026-11-17T01:05:00Z", chainAt = Just (chainOf run1 (Just run1) (Just (T.replicate 64 "0")))}
        _ <- collect world
        uploadRun world run3 (minutes 69) validRun {pointAt = "2026-11-17T01:08:00Z", chainAt = Just (chainOf run1 (Just run1) (Just fullDigest))}
        _ <- collect world
        changes' <- freshnessOf <$> publishedEvents world
        map (\change -> (change ^. #from, change ^. #to)) changes' @?= [(GradeFresh, GradeBreached), (GradeBreached, GradeFresh)]
        map (^. #newestRecoveryPoint) changes' @?= ["2026-11-17T00:05:00Z", "2026-11-17T01:08:00Z"]
    , testCase "a schedule the cycle is not given drops out, and a point in the future records nothing (EP-276)" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 6) validRun {pointAt = "2026-11-17T00:05:00Z"}
        _ <- collect world
        -- A cycle without the schedule forgets it, so it does not grade to
        -- breached when it is given again with no new run.
        _ <- collectOnce (world ^. #feed) fixtureBinding (ops world) defaultCollectBudget [] >>= either (assertFailure . show) pure
        advance world 7200
        _ <- collect world
        freshnessOf <$> publishedEvents world >>= (@?= [])
        future <- newWorld
        activate future
        uploadRun future run1 (minutes 6) validRun {pointAt = "2026-11-17T05:00:00Z"}
        _ <- collect future
        advance future 7200
        _ <- collect future
        freshnessOf <$> publishedEvents future >>= (@?= [])
    , testCase "a covered app database's schedule is collected but not graded (EP-290)" $ do
        base <- newWorld
        activate base
        let world = base & #schedules %~ map (#graded .~ False)
        uploadRun world run1 (minutes 6) validRun {pointAt = "2026-11-17T00:05:00Z"}
        _ <- collect world
        advance world 7200
        _ <- collect world
        published' <- publishedEvents world
        assertBool "the on-demand run's completion was not published" (not (null [() | BackupCompletedPayload _ <- published']))
        freshnessOf published' @?= []
    , testCase "a stored version 1 state keeps its pending runs and is written at version 3 (EP-276, EP-297)" $ do
        world <- newWorld
        activate world
        uploadReceiptOnly world run1 (minutes 1)
        _ <- collect world
        rewriteState world $ \fields -> KeyMap.insert "version" (Aeson.Number 1) (foldr KeyMap.delete fields ("freshness" : sinceVersion3))
        uploadRun world run2 (minutes 2) validRun
        outcome <- collect world
        (outcome ^. #published, outcome ^. #pendingRuns) @?= (1, 1)
        KeyMap.lookup "version" <$> storedState world >>= (@?= Just (Aeson.Number 3))
    , testCase "a pending run deleted by its owner leaves the pending set" $ do
        world <- newWorld
        activate world
        uploadReceiptOnly world run1 (minutes 1)
        first' <- collect world
        first' ^. #pendingRuns @?= 1
        deleteObject world (receiptKey run1)
        advance world 600
        second' <- collect world
        second' ^. #pendingRuns @?= 0
    , testCase "a signing Secret that is not the recorded incarnation verifies nothing" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        writeIORef (world ^. #secretUid) otherUid
        outcome <- collect world
        outcome ^. #published @?= 0
        map snd (outcome ^. #failures) @?= ["the signing Secret is not the recorded incarnation"]
    , testCase "a receipt of an earlier accepted schedule revision verifies under that revision" $ do
        world <- newWorldWith [currentExpectation, olderExpectation]
        activate world
        uploadRun world run1 (minutes 1) validRun {metadataEdit = const olderMetadata}
        outcome <- collect world
        outcome ^. #published @?= 1
    , testCase "Redis, ClickHouse and app-database runs verify under their own formats and key spaces" $
        for_ [redisVariant, clickhouseVariant, appDatabaseVariant] $ \v -> do
          world <- newWorldFor v
          activate world
          uploadRun world run1 (minutes 1) validRun
          -- A run under another schedule's key space is not this schedule's.
          putObjectAt world ("databases/other/" <> run2 <> ".sql.gz.receipt.json") (receiptBytes run2 validRun) (minutes 2)
          outcome <- collect world
          (v ^. #label, outcome ^. #published, outcome ^. #failures) @?= (v ^. #label, 1, [])
          archives <- map (fmap (^. #name) . completionArchive) <$> publishedEvents world
          archives @?= [Just ("s3://nagare-backups/" <> variantArchiveKey v run1)]
    , testCase "a collector that dies between its observation and its head write is adopted; the event appears once" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        armFault world "receipts/head.json" NotLanded 3
        failed <- collect' world
        assertBool "the cycle reports its failure" (isLeft failed)
        advance world 60
        recovered <- collect world
        recovered ^. #wrote @?= True
        events <- publishedEvents world
        map completionRun events @?= [Just run1]
    , testCase "a lost acknowledgement of the collector head is settled as written" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        armFault world "receipts/head.json" LandedLost 1
        _ <- collect world
        again <- collect world
        (again ^. #published, again ^. #wrote) @?= (0, False)
        events <- publishedEvents world
        length events @?= 1
    , testCase "overlapping collectors publish each backup once" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        uploadRun world run2 (minutes 2) validRun
        (left, right) <- concurrently (collect' world) (collect' world)
        assertBool "both cycles finish or contend" (isRight left || isRight right)
        _ <- collect world
        runs <- map completionRun <$> publishedEvents world
        runs @?= [Just run1, Just run2]
    , testCase "a cycle lists each key-space root once and downloads only unverified versions" $ do
        world <- newWorld
        for_ [1 .. 1000 :: Int] $ \n -> uploadRun world (runNumbered n) (addUTCTime (fromIntegral n) baseTime) validRun
        activate world
        resetCounters world
        uploadRun world run1 (minutes 1000) validRun
        outcome <- collect world
        outcome ^. #published @?= 1
        (lists, downloaded) <- counters world
        -- 2002 objects under one root: three pages of 1000.
        lists @?= 3
        downloaded @?= runBytes run1
        resetCounters world
        idle <- collect world
        idle ^. #published @?= 0
        (idleLists, idleBytes) <- counters world
        (idleLists, idleBytes) @?= (3, 0)
    , testCase "verification past the budget is deferred, not skipped" $ do
        world <- newWorld
        activate world
        for_ [run1, run2, run3] $ \run' -> uploadRun world run' (minutes 1) validRun
        first' <- collectWith world (defaultCollectBudget & #verifications .~ 2)
        (first' ^. #published, first' ^. #deferred) @?= (2, 1)
        second' <- collectWith world (defaultCollectBudget & #verifications .~ 2)
        (second' ^. #published, second' ^. #deferred) @?= (1, 0)
    , testCase "a listing failure changes nothing" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        writeIORef (world ^. #listFault) True
        failed <- collect' world
        case failed of
          Left (CollectListing _ _) -> pure ()
          other -> assertFailure ("expected a listing failure, got " <> show other)
        writeIORef (world ^. #listFault) False
        outcome <- collect world
        outcome ^. #published @?= 1
    , testCase "collection needs activation" $ do
        world <- newWorld
        outcome <- collect' world
        outcome @?= Left CollectNotActive
    , testCase "a published backup event carries no signing key, receipt body or credential" $ do
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        _ <- collect world
        _ <- publishedEvents world
        page <- readPage (world ^. #feed) fixtureBinding readRequest >>= either (assertFailure . show) pure
        let bodies = map (encodeEnvelope . (^. #envelope)) (page ^. #entries)
        length bodies @?= 1
        for_ bodies $ \body -> for_ [TE.encodeUtf8 signingKeyHex, "hmac", "HMAC", "jobUid", "signing"] $ \needle ->
          assertBool ("the event holds " <> show needle) (not (needle `BS.isInfixOf` body))
    , testCase "the collector resolves database and app-database schedules from recorded incarnations alone" $ do
        let (pgScope, _) = scopeAndNative pgServer (alpha Postgres)
            accepted = snapshotWith [pgServer] [pgScope]
            members = [m ^. #identity | (_, scope') <- Map.elems (snapshotScopes accepted), bundle <- scopeBundles scope', Managed m <- declarations bundle]
            recorded = Map.fromList [(resource, ok (mkPhysicalIdentity ("uid-" <> T.pack (show n)))) | (n, resource) <- zip [1 :: Int ..] members]
            expected = [status ^. #label | status <- scheduledStatusSources accepted, case status ^. #kind of VolumeStatus _ -> False; _ -> True]
            resolved = resolveSchedules accepted recorded
        map fst resolved @?= expected
        length expected @?= 2
        [(label', reason') | (label', Left reason') <- resolved] @?= []
        assertBool "an unrecorded source resolves nothing" (all (isLeft . snd) (resolveSchedules accepted Map.empty))
    , testCase "a backup's identity holds no route, and manual and scheduled runs never collide" $ do
        let archive = StoredVersion "s3://b/a" "1"
            receipt = StoredVersion "s3://b/a.receipt.json" "2"
        backupIdFor ScheduledBackup ownerScope "r" archive receipt @?= backupIdFor ScheduledBackup ownerScope "r" archive receipt
        assertBool "origins are separate key spaces" (backupIdFor ScheduledBackup ownerScope "r" archive receipt /= backupIdFor ManualBackup ownerScope "r" archive receipt)
        assertBool "versions are identity" (backupIdFor ScheduledBackup ownerScope "r" archive receipt {version = "3"} /= backupIdFor ScheduledBackup ownerScope "r" archive receipt)
    , testCase "a reviewed scheduled ingestion is one acceptance, and completes the backup under the collector's key, in either order" $ do
        -- Collector first: its completion is published, the ingestion's is the same event.
        world <- newWorld
        activate world
        uploadRun world run1 (minutes 1) validRun
        _ <- collect world
        _ <- publishedEvents world
        ingested <- ingestedInventory
        afterIngestion <- materializeWith world ingested
        kindsOf afterIngestion @?= [DatabaseBackupCompleted, ChangeApplied, DatabaseBackupAccepted]
        assertCrossReferenced afterIngestion
        -- Ingestion first: the collector's later completion is the same event.
        world' <- newWorld
        activate world'
        uploadRun world' run1 (minutes 1) validRun
        ingested' <- ingestedInventory
        _ <- materializeWith world' ingested'
        _ <- collect world'
        both <- materializeWith world' ingested'
        -- Facts are key-ordered: here the acceptance is published first, after
        -- the ingestion's change.applied.
        kindsOf both @?= [ChangeApplied, DatabaseBackupAccepted, DatabaseBackupCompleted]
        assertCrossReferenced both
    , testCase "a later revision keeping the pins, a volume run and a recorded manual receipt announce nothing; a new manual record announces completion and acceptance" $ do
        let input scopes' = SourceInput (fixtureBinding ^. #identity) (ok (mkTransactionId "tx-1")) (contentDigest "review") "operator-cli" Map.empty Map.empty Map.empty Map.empty Map.empty [] anonymousOperator Nothing Map.empty Map.empty [] Map.empty (Map.fromList scopes')
            revision = ScopeRevision (ok (mkScopeGeneration 2)) (contentDigest "scope")
            produced = (backupProducer ^. #produce) . input
            receiptScope = ok (mkScopeId Platform "receipt-1")
        produced [(receiptScope, ScopeView revision ingestionPins Nothing)] `lengthIs` 2
        -- A bulk ingestion: one acceptance per newly accepted backup.
        let secondRun = Map.insert "scheduled.backup.id" run2 (Map.insert "scheduled.backup.object.version" "v9" ingestionPins)
        produced [(receiptScope, ScopeView revision ingestionPins Nothing), (ok (mkScopeId Platform "receipt-2"), ScopeView revision secondRun Nothing)] `lengthIs` 4
        produced [(receiptScope, ScopeView revision ingestionPins (Just ingestionPins))] `lengthIs` 0
        produced [(receiptScope, ScopeView revision (Map.insert "scheduled.backup.source.kind" "volume" ingestionPins) Nothing)] `lengthIs` 0
        produced [(receiptScope, ScopeView revision manualRecord (Just (Map.delete "backup.record" manualRecord)))] `lengthIs` 2
        produced [(receiptScope, ScopeView revision manualRecord (Just manualRecord))] `lengthIs` 0
        case [candidate ^. #payload | PublicCandidate candidate <- produced [(receiptScope, ScopeView revision manualRecord Nothing)]] of
          [BackupCompletedPayload completion, BackupAcceptedPayload acceptance] -> do
            completion ^. #origin @?= ManualBackup
            acceptance ^. #backup @?= completion ^. #backup
            acceptance ^. #receiptScope @?= receiptScope
          other -> assertFailure ("expected a manual completion and acceptance, got " <> show other)
    , testCase "an S3 version listing keeps only live versions and names its next page" $ do
        let page =
              "<ListVersionsResult><IsTruncated>true</IsTruncated><NextKeyMarker>databases/x/b</NextKeyMarker><NextVersionIdMarker>v9</NextVersionIdMarker>"
                <> "<Version><Key>databases/x/a</Key><VersionId>v2</VersionId><IsLatest>true</IsLatest><LastModified>2026-11-17T00:00:01.000Z</LastModified><Size>3</Size></Version>"
                <> "<Version><Key>databases/x/a</Key><VersionId>v1</VersionId><IsLatest>false</IsLatest><LastModified>2026-11-17T00:00:00.000Z</LastModified><Size>2</Size></Version>"
                <> "<DeleteMarker><Key>databases/x/b</Key><VersionId>v9</VersionId><IsLatest>true</IsLatest><LastModified>2026-11-17T00:00:02.000Z</LastModified></DeleteMarker>"
                <> "<Version><Key>databases/x/b</Key><VersionId>v8</VersionId><IsLatest>false</IsLatest><LastModified>2026-11-17T00:00:00.000Z</LastModified><Size>4</Size></Version>"
                <> "</ListVersionsResult>"
        case parseVersionListing "databases/" page of
          Right (live, next) -> do
            map (\o -> (versionedKey o, versionedVersion o, versionedSize o)) live @?= [("databases/x/a", "v2", 3)]
            next @?= Just ("databases/x/b", "v9")
          Left reason -> assertFailure (T.unpack reason)
        assertBool "a page escaping its prefix refuses" (isLeft (parseVersionListing "other/" page))
        assertBool "a truncated page without markers refuses" (isLeft (parseVersionListing "databases/" "<ListVersionsResult><IsTruncated>true</IsTruncated></ListVersionsResult>"))
    , testGroup "IR68" fairnessTests
    , testGroup "turns" turnTests
    , testGroup "metadata" metadataTests
    ]

-- * Fair collection (IR-68)

fairnessTests :: [TestTree]
fairnessTests =
  [ testCase "64 runs no revision recognizes, each past the byte budget, delay no other schedule's run (AC-1)" $ do
      world <- sharedWorld
      for_ backlogRuns $ \n -> uploadLarge (on postgresVariant world) (runNumbered n) (seconds n) unknownRevision
      valid <- uploadCurrent world 500
      snapshots <- cyclesOf world 72
      assertEqual "every valid run is published by the second cycle" valid (completedIn (snapshots !! 1))
      assertEqual "and no other run is, ever" valid (completedIn (last snapshots))
  , testCase "64 archives past the byte budget that cannot be read delay no current run, across the six-hour retries (AC-1)" $ do
      world <- sharedWorld
      writeIORef (world ^. #unreadable) (\key -> "databases/mydb/" `T.isPrefixOf` key && not (".receipt.json" `T.isSuffixOf` key))
      for_ backlogRuns $ \n -> uploadLarge (on postgresVariant world) (runNumbered n) (seconds n) validRun
      valid <- uploadCurrent world 500
      snapshots <- cyclesOf world 60
      assertEqual "every valid run is published by the second cycle" valid (completedIn (snapshots !! 1))
      later <- uploadCurrent world 21900
      snapshots' <- cyclesOf world 12
      assertEqual "a batch that arrives as the retries recur is too" (Map.unionWith (+) valid later) (completedIn (snapshots' !! 1))
      assertEqual "each once" (Map.unionWith (+) valid later) (completedIn (last snapshots'))
  , testCase "a run refused from its receipt reads and charges none of its archive (AC-2)" $ do
      world <- sharedWorld
      uploadLarge (on postgresVariant world) run1 (minutes 1) unknownRevision
      uploadRun (on postgresVariant world) run2 (minutes 2) validRun
      _ <- collect world
      completedIn <$> drained world >>= (@?= Map.singleton run2 1)
      reads' <- readsByKey world
      Map.lookup (receiptKey run1) reads' @?= Just 1
      Map.lookup (archiveKey run1) reads' @?= Nothing
      Map.lookup (archiveKey run2) reads' @?= Just 1
  , testCase "each schedule's current run grades it fresh while its backlog waits (AC-3)" $ do
      world <- sharedWorld
      for_ (zip [1 ..] allVariants) $ \(n, v) -> uploadRun (on v world) (runNumbered (20000 + n)) (minutes 6) validRun {pointAt = "2026-11-17T00:05:00Z"}
      _ <- collect world
      advance world 7200
      _ <- collect world
      breached <- freshnessOf <$> drained world
      map (^. #to) breached @?= map (const GradeBreached) allVariants
      -- 02:10: more than a cycle's runs per schedule, and one current run each.
      for_ (zip [0 ..] allVariants) $ \(i, v) -> do
        for_ [1 .. 70] $ \n -> uploadRun (on v world) (runNumbered (30000 + 1000 * i + n)) (seconds (3600 + n)) validRun {pointAt = "2026-11-17T01:00:00Z"}
        uploadRun (on v world) (runNumbered (40000 + i)) (minutes 128) validRun {pointAt = "2026-11-17T02:07:00Z"}
      outcomes <- traverse (\_ -> collect world <* advance world 60) [1, 2 :: Int]
      assertBool "the backlog is still deferred" (all ((> 0) . (^. #deferred)) outcomes)
      moved <- drop (length allVariants) . freshnessOf <$> drained world
      map (\change -> (change ^. #from, change ^. #to, change ^. #newestRecoveryPoint)) moved
        @?= map (const (GradeBreached, GradeFresh, "2026-11-17T02:07:00Z")) allVariants
  ]

-- * Whose turn is next (EP-297)

turnTests :: [TestTree]
turnTests =
  [ testCase "a valid archive past the byte budget is read alone, amid steady small arrivals" $ do
      world <- sharedWorld
      uploadLarge (on postgresVariant world) run1 (minutes 1) validRun
      arrived <- for [0 .. 5] $ \n -> do
        small <- uploadCurrent world (600 + 360 * n)
        before <- readIORef (world ^. #readsOf)
        _ <- collect world
        after' <- readIORef (world ^. #readsOf)
        let archives = [key | ((key, _), _) <- Map.toList (Map.differenceWith (\now' then' -> if now' > then' then Just now' else Nothing) after' before), not (".receipt.json" `T.isSuffixOf` key)]
        assertBool ("a large archive shared its cycle: " <> show archives) (archiveKey run1 `notElem` archives || archives == [archiveKey run1])
        published' <- completedIn <$> drained world
        advance world 360
        pure (small, published')
      let (firstSmall, afterFirst) = head arrived
      assertEqual "the small runs go first" firstSmall afterFirst
      assertBool "the large one has the second cycle" (Map.member run1 (snd (arrived !! 1)))
      assertEqual "and nothing is left behind" (Map.insert run1 1 (Map.unions (map fst arrived))) (snd (last arrived))
  , testCase "archives past the byte budget, older than a small backlog, take none of its places and still have their turn" $ do
      world <- newWorld
      activate world
      for_ backlogRuns $ \n -> uploadLarge world (runNumbered n) (seconds n) validRun
      for_ [101 .. 170] $ \n -> uploadRun world (runNumbered n) (seconds n) validRun
      snapshots <- cyclesOf world 3
      let small = Map.fromList [(runNumbered n, 1) | n <- [101 .. 170]]
          smallIn = Map.size . Map.intersection small . completedIn
          largeIn events = Map.size (completedIn events) - smallIn events
      assertEqual "small and large runs published after each cycle" [(64, 0), (64, 1), (70, 1)] (map (\events -> (smallIn events, largeIn events)) snapshots)
  , testCase "a run that fills most of the budget delays the other schedules' runs by one cycle at most" $ do
      world <- sharedWorld
      -- The backlogged schedule sorts among the others and always has a large
      -- run waiting, a new 200 MiB one and old ones past the budget.
      for_ backlogRuns $ \n -> uploadLarge (on clickhouseVariant world) (runNumbered n) (seconds n) validRun
      for_ [0 .. 11] $ \n -> do
        let at' = 600 + 360 * n
            others = [(v, runNumbered (60000 + 10 * n + i)) | (i, v) <- zip [0 ..] [postgresVariant, redisVariant, appDatabaseVariant]]
        when (even n) $ do
          uploadSized (200 * mib) (on clickhouseVariant world) (runNumbered (70000 + n)) (seconds at') validRun
          for_ others $ \(v, run') -> uploadSized (85 * mib) (on v world) run' (seconds at') validRun
        _ <- collect world
        when (odd n) $ do
          published' <- completedIn <$> drained world
          let wanted = [runNumbered (60000 + 10 * (n - 1) + i) | i <- [0 .. 2]]
          assertBool ("cycle " <> show n <> " left a run out") (all (`Map.member` published') wanted)
        advance world 360
  , testCase "more schedules than a cycle has room for each get a turn before one gets a second, across restarts" $ do
      base <- newWorld
      let variants = [engineVariant ("db" <> T.justifyRight 2 '0' (T.pack (show n))) Redis "8" "rdb.gz" | n <- [1 .. 7 :: Int]]
          world = base & #schedules .~ map scheduleFor variants
          -- Every receipt has the same time: names decide.
          runs = [(v, runNumbered (100 * i + n)) | (i, v) <- zip [1 ..] variants, n <- [1 .. 4]]
      activate world
      for_ runs $ \(v, run') -> uploadRun (on v world) run' (minutes 1) validRun
      let labelOf run' = head [v ^. #label | (v, other) <- runs, other == run']
          go _ 0 = pure []
          go current left = do
            restarted <- restart current
            already <- completedIn <$> drained restarted
            _ <- collectWith restarted (defaultCollectBudget & #verifications .~ 3)
            now' <- completedIn <$> drained restarted
            advance restarted 360
            (map labelOf (Map.keys (Map.difference now' already)) :) <$> go restarted (left - 1 :: Int)
      cycles' <- go world 10
      let servedBy n = Map.fromListWith (+) [(label', 1 :: Int) | label' <- concat (take n cycles')]
      assertEqual "three cycles serve every schedule" (map (^. #label) variants) (Map.keys (servedBy 3))
      for_ [1 .. 9] $ \n -> do
        let counts = [Map.findWithDefault 0 (v ^. #label) (servedBy n) | v <- variants]
        assertBool ("after " <> show n <> " cycles the turns are " <> show counts) (maximum counts - minimum counts <= 2)
      assertEqual "every run completes" (length runs) (sum (servedBy 10))
  , testCase "retries due at once share their turns with older untried runs" $ do
      world <- newWorld
      activate world
      writeIORef (world ^. #unreadable) (`elem` map (archiveKey . runNumbered) [1 .. 6])
      for_ [1 .. 6] $ \n -> uploadRun world (runNumbered n) (seconds n) validRun
      _ <- collect world
      writeIORef (world ^. #unreadable) (const False)
      advance world 600
      for_ [11 .. 20] $ \n -> uploadRun world (runNumbered n) (seconds n) validRun
      _ <- collectWith world (defaultCollectBudget & #verifications .~ 5)
      completedIn <$> drained world >>= (@?= Map.fromList [(runNumbered n, 1) | n <- [20, 11, 1, 12, 2]])
      _ <- collectWith world (defaultCollectBudget & #verifications .~ 2)
      -- The current run, then the class that did not start last time.
      completedIn <$> drained world >>= (@?= Map.fromList [(runNumbered n, 1) | n <- [20, 11, 1, 12, 2, 19, 3]])
  , testCase "a cycle that deferred runs names the schedule and reason that hold them back" $ do
      world <- newWorld
      activate world
      for_ [1 .. 4] $ \n -> uploadRun world (runNumbered n) (seconds n) validRun
      budgetOnly <- collectWith world (defaultCollectBudget & #verifications .~ 1)
      budgetOnly ^. #blocking @?= Just ("personal/mydb", "the cycle's budget of 1 runs is used up")
      writeIORef (world ^. #unreadable) (const True)
      failing <- collectWith world (defaultCollectBudget & #verifications .~ 1)
      -- The provider's own words stay out of it.
      failing ^. #blocking @?= Just ("personal/mydb", "the receipt cannot be read")
      map snd (failing ^. #failures) @?= ["injected read failure"]
  ]

-- * Receipts whose metadata matches no revision (EP-297)

metadataTests :: [TestTree]
metadataTests =
  [ testCase "a schedule revision determines its metadata: the producer changes one with the other" $ do
      let backups =
            [ AppDatabaseBackup "personal" "notes" server Postgres image databases (T.replicate 64 declaration) owner
            | server <- ["pg", "pg2"]
            , image <- ["postgres:17", "postgres:18"]
            , databases <- [["notes"], ["notes", "ledger"]]
            , declaration <- ["d", "e"]
            , owner <- [Nothing, Just "notes_owner"]
            ]
          natives = [appDatabaseNative objective backup keep | objective <- [HourlyRecoveryPoint, DailyRecoveryPoint], backup <- backups, keep <- [5, 7]]
          found = [ok (scheduledAppDatabaseReceiptExpectationFromCronJob localMinioBackend "personal" "notes" statefulIncarnation claimIncarnation native) | native <- natives]
          byRevision = Map.fromListWith (<>) [(digestText (scheduledPolicyRevision e), [scheduledMetadataDigest e]) | e <- found]
      Map.size byRevision @?= length natives
      assertBool "one revision has two metadata digests" (all ((== 1) . length) byRevision)
  , testCase "a run of an unknown revision waits without being read again, until accepted evidence changes" $ do
      world <- newWorld
      activate world
      uploadRun world run1 (minutes 1) validRun {metadataEdit = const olderMetadata}
      waiting' <- collect world
      (waiting' ^. #waitingRuns, waiting' ^. #pendingRuns, waiting' ^. #deferred) @?= (1, 0, 0)
      resetReads world
      restarted <- restart world
      for_ [1 .. 3 :: Int] $ \_ -> do
        advance restarted 21600
        idle <- collect restarted
        (idle ^. #waitingRuns, idle ^. #failures, idle ^. #wrote) @?= (1, [], False)
      readsByKey restarted >>= (@?= Map.empty)
      -- The same expectations in another order are the same evidence.
      let known expectations' = restarted & #schedules %~ map (#expectations .~ expectations')
      unrelated <- collect (known [currentExpectation, currentExpectation])
      unrelated ^. #wrote @?= False
      -- The older revision becomes usable: one completion.
      done <- collect (known [currentExpectation, olderExpectation])
      (done ^. #published, done ^. #waitingRuns) @?= (1, 0)
      again <- collect (known [currentExpectation, olderExpectation])
      again ^. #wrote @?= False
      completedIn <$> drained restarted >>= (@?= Map.singleton run1 1)
      failuresOf <$> drained restarted >>= (@?= [])
  , testCase "a revision whose bytes were missing is evidence too: restoring them reads the waiting run again" $ do
      world <- newWorld
      let missing = world & #schedules %~ map (#unusable .~ [(contentDigest "older cron", "its native bytes are missing")])
      activate missing
      uploadRun world run1 (minutes 1) validRun {metadataEdit = const olderMetadata}
      _ <- collect missing
      resetReads world
      _ <- collect missing
      readsByKey world >>= (@?= Map.empty)
      _ <- collect world
      readsByKey world >>= (@?= Map.singleton (receiptKey run1) 1)
  , testCase "a run that contradicts the revision it names fails once, and a replaced receipt still verifies" $ do
      world <- newWorld
      activate world
      uploadRun world run1 (minutes 1) contradiction
      armFault world "receipts/head.json" NotLanded 3
      failed <- collect' world
      assertBool "the first cycle is lost after its observation" (isLeft failed)
      advance world 60
      restarted <- restart world
      armFault restarted "receipts/head.json" LandedLost 1
      _ <- collect restarted
      _ <- concurrently (collect' restarted) (collect' restarted)
      resetReads restarted
      advance restarted 86400
      idle <- restart restarted >>= collect
      (idle ^. #pendingRuns, idle ^. #waitingRuns, idle ^. #wrote, idle ^. #failures) @?= (0, 0, False, [])
      readsByKey restarted >>= (@?= Map.empty)
      failuresOf <$> drained restarted >>= (@?= [(run1, ScheduleMetadataMismatch)])
      -- Another version of the receipt is another receipt; the same failure of
      -- the same run is still one event.
      putObjectAt restarted (receiptKey run1) (receiptBytes run1 contradiction {pointAt = "2026-11-17T00:00:30Z"}) (minutes 20)
      _ <- collect restarted
      failuresOf <$> drained restarted >>= (@?= [(run1, ScheduleMetadataMismatch)])
      putObjectAt restarted (receiptKey run1) (receiptBytes run1 validRun) (minutes 21)
      replaced <- collect restarted
      replaced ^. #published @?= 1
      completedIn <$> drained restarted >>= (@?= Map.singleton run1 1)
  , testCase "a matched historical revision reports its archive's own failure" $ do
      world <- newWorldWith [currentExpectation, olderExpectation]
      activate world
      uploadRun world run1 (minutes 1) validRun {metadataEdit = const olderMetadata, archiveBytes = "changed", signedArchive = "original"}
      outcome <- collect world
      outcome ^. #failures @?= [(run1, "scheduled backup version, length, or checksum changed")]
      failuresOf <$> drained world >>= (@?= [(run1, ChangedBytes)])
  , testCase "300 waiting runs survive restarts, deletions and a change of evidence" $ do
      world <- newWorld
      activate world
      let runs = map runNumbered [1 .. 300]
      for_ (zip [1 ..] runs) $ \(n, run') -> uploadRun world run' (seconds n) validRun {metadataEdit = const olderMetadata}
      outcomes <- traverse (\_ -> restart world >>= collect) [1 .. 5 :: Int]
      map (^. #waitingRuns) outcomes @?= [64, 128, 192, 256, 300]
      resetReads world
      idle <- restart world >>= collect
      (idle ^. #waitingRuns, idle ^. #deferred, idle ^. #wrote) @?= (300, 0, False)
      readsByKey world >>= (@?= Map.empty)
      -- One more run rewrites only its own page.
      uploadRun world (runNumbered 301) (seconds 301) validRun {metadataEdit = const olderMetadata}
      before <- stateObjects world
      _ <- collect world
      after' <- stateObjects world
      after' - before @?= 2
      for_ (take 50 runs) $ \run' -> deleteObject world (receiptKey run') >> deleteObject world (archiveKey run')
      pruned <- collect world
      pruned ^. #waitingRuns @?= 251
      let known = world & #schedules %~ map (#expectations .~ [currentExpectation, olderExpectation])
      for_ [1 .. 4 :: Int] $ \_ -> collect known
      finished <- collect known
      (finished ^. #waitingRuns, finished ^. #deferred, finished ^. #wrote) @?= (0, 0, False)
      completed <- completedIn <$> drained known
      (Map.size completed, sum completed) @?= (251, 251)
  , testCase "a page that cannot be read fails the cycle and changes nothing" $ do
      world <- newWorld
      activate world
      for_ [1 .. 70] $ \n -> uploadRun world (runNumbered n) (seconds n) unknownRevision
      _ <- collect world >> collect world
      before <- storedState world
      writeIORef (world ^. #hidden) True
      blocked <- restart world >>= collect'
      case blocked of
        Left (CollectFeed _) -> pure ()
        other -> assertFailure ("expected a store failure, got " <> show other)
      writeIORef (world ^. #hidden) False
      storedState world >>= (@?= before)
  , testCase "a version 2 state's metadata failures are decided once, whatever their timer" $ do
      world <- newWorld
      activate world
      -- Two runs left pending by an earlier release, due in six hours.
      uploadRun world run1 (minutes 1) contradiction
      uploadRun world run2 (minutes 2) unknownRevision
      writeIORef (world ^. #unreadable) (const True)
      _ <- collect world
      writeIORef (world ^. #unreadable) (const False)
      rewriteState world $ \fields ->
        KeyMap.insert "version" (Aeson.Number 2) (foldr KeyMap.delete fields sinceVersion3)
          & adjusting "pending" (overArray (KeyMap.insert "retryAfter" "2026-11-17T06:10:00Z" . KeyMap.insert "reason" "scheduled receipt schedule metadata differs from accepted native evidence"))
      decided <- collect world
      (decided ^. #pendingRuns, decided ^. #waitingRuns) @?= (0, 1)
      failuresOf <$> drained world >>= (@?= [(run1, ScheduleMetadataMismatch)])
      again <- restart world >>= collect
      (again ^. #wrote, again ^. #failures) @?= (False, [])
  , testCase "a slower collector neither revives what another decided nor undoes its turns" $ do
      world <- newWorld
      activate world
      uploadRun world run1 (minutes 1) validRun
      uploadRun world run2 (minutes 2) unknownRevision
      uploadRun world run3 (minutes 3) contradiction
      uploadRun world run4 (minutes 4) validRun {signingHex = T.replicate 64 "b"}
      other <- restart world
      -- While the first collector fetches its key, the second runs a whole
      -- cycle and commits; the first then cannot read any archive.
      once <- newIORef True
      let slow =
            (ops world)
              { signingKey = \_ -> do
                  interrupt <- atomicModifyIORef' once (False,)
                  when interrupt $ do
                    _ <- collect other
                    writeIORef (world ^. #unreadable) (const True)
                  Right . (,) signingKeyHex <$> readIORef (world ^. #secretUid)
              }
      _ <- collectOnce (world ^. #feed) fixtureBinding slow defaultCollectBudget (world ^. #schedules) >>= either (assertFailure . show) pure
      writeIORef (world ^. #unreadable) (const False)
      settled <- collect world
      (settled ^. #pendingRuns, settled ^. #waitingRuns, settled ^. #known) @?= (1, 1, 1)
      pendingAttempts <- KeyMap.lookup "pending" <$> storedState world
      case pendingAttempts of
        Just (Aeson.Array entries) | [Aeson.Object entry] <- V.toList entries -> KeyMap.lookup "attempts" entry @?= Just (Aeson.Number 1)
        found -> assertFailure ("expected one pending run, got " <> show found)
      published' <- drained world
      completedIn published' @?= Map.singleton run1 1
      failuresOf published' @?= [(run3, ScheduleMetadataMismatch), (run4, BadSignature)]
  , testCase "an app database's earlier runs verify through accepted history after its schedule changed and was suspended; a reviewed revision authorizes nothing" $ do
      history <- coveredAppDatabase localMinioBackend
      schedule' <- case [found | found <- history ^. #resolved, found ^. #kind == AppDatabaseSchedule] of
        [found] -> pure found
        found -> assertFailure ("expected one app-database schedule, got " <> show (map (^. #label) found))
      schedule' ^. #graded @?= False
      schedule' ^. #unusable @?= []
      base <- newWorld
      expectation <- maybe (assertFailure "the schedule has no expectation") pure (listToMaybe (schedule' ^. #expectations))
      secret <- pure (schedule' ^. #signing . #incarnation)
      writeIORef (base ^. #secretUid) secret
      let variantOf native = Variant AppDatabaseSchedule (schedule' ^. #label) (schedule' ^. #keyPrefix) "dump.gz" (metadataOf native) (schedule' ^. #expectations)
          world = base & #schedules .~ [schedule']
          spec = validRun {stateful = fromMaybe otherUid (scheduledStatefulUid expectation), pvc = scheduledPvcUid expectation}
      activate world
      for_ (zip [1 ..] (history ^. #convergedNative)) $ \(n, native) -> uploadRun (on (variantOf native) world) (runNumbered n) (seconds n) spec
      uploadRun (on (variantOf (history ^. #reviewedOnly)) world) run8 (minutes 2) spec
      outcome <- collect world
      (outcome ^. #failures, outcome ^. #waitingRuns) @?= ([(run8, "scheduled receipt schedule metadata differs from accepted native evidence")], 1)
      published' <- drained world
      completedIn published' @?= Map.fromList [(runNumbered n, 1) | (n, _) <- zip [1 ..] (history ^. #convergedNative)]
      advance world 7200
      _ <- collect world
      freshnessOf <$> drained world >>= (@?= [])
  ]
  where
    contradiction = validRun {metadataEdit = KeyMap.insert "keep" (Aeson.Number 3)}

sinceVersion3 :: [Key.Key]
sinceVersion3 = ["announced", "turns", "waiting", "settled"]

adjusting :: Key.Key -> (Aeson.Value -> Aeson.Value) -> KeyMap.KeyMap Aeson.Value -> KeyMap.KeyMap Aeson.Value
adjusting key change fields = maybe fields (\value -> KeyMap.insert key (change value) fields) (KeyMap.lookup key fields)

overArray :: (KeyMap.KeyMap Aeson.Value -> KeyMap.KeyMap Aeson.Value) -> Aeson.Value -> Aeson.Value
overArray change = \case
  Aeson.Array entries -> Aeson.Array (V.map (\case Aeson.Object entry -> Aeson.Object (change entry); other -> other) entries)
  other -> other

resetReads :: World -> IO ()
resetReads world = writeIORef (world ^. #readsOf) Map.empty

-- | The state object the collector head names.
storedState :: World -> IO (KeyMap.KeyMap Aeson.Value)
storedState world = do
  observed <- observeCollector (world ^. #feed) fixtureBinding >>= either (assertFailure . show) pure
  headValue <- maybe (assertFailure "no collector head") pure (observedCollectorHead observed)
  stored <- readFeedObject (world ^. #feed) stateKey (headValue ^. #state) >>= either (assertFailure . show) pure
  case Aeson.decodeStrict stored of
    Just (Aeson.Object fields) -> pure fields
    _ -> assertFailure "the state is not an object"

-- | Commit an edited state, as an earlier release would have written it.
rewriteState :: World -> (KeyMap.KeyMap Aeson.Value -> KeyMap.KeyMap Aeson.Value) -> IO ()
rewriteState world change = do
  fields <- storedState world
  digest <- publishFeedObject (world ^. #feed) stateKey (canonical (Aeson.Object (change fields))) >>= either (assertFailure . show) pure
  observed <- observeCollector (world ^. #feed) fixtureBinding >>= either (assertFailure . show) pure
  headValue <- maybe (assertFailure "no collector head") pure (observedCollectorHead observed)
  void (replaceCollectorHead (world ^. #feed) observed (headValue & #generation %~ (+ 1) & #state .~ digest) >>= either (assertFailure . show) pure)

-- | How many state objects and pages the collector ever wrote.
stateObjects :: World -> IO Int
stateObjects world = readIORef (world ^. #statePuts)

backlogRuns :: [Int]
backlogRuns = [1 .. 64]

allVariants :: [Variant]
allVariants = [postgresVariant, redisVariant, clickhouseVariant, appDatabaseVariant]

-- | Four schedules over one bucket, collection active and nothing uploaded.
sharedWorld :: IO World
sharedWorld = do
  base <- newWorld
  let world = base & #schedules .~ map scheduleFor allVariants
  activate world
  pure world

-- | The world as one schedule's producer sees it.
on :: Variant -> World -> World
on v world = world & #variant .~ v

seconds :: Int -> UTCTime
seconds n = addUTCTime (fromIntegral n) baseTime

-- | One small valid run for each schedule but the first; how often each is
-- expected in the feed.
uploadCurrent :: World -> Int -> IO (Map Text Int)
uploadCurrent world at' = do
  let runs = [(v, runNumbered (50000 + at' + i)) | (i, v) <- zip [0 ..] (drop 1 allVariants)]
  for_ runs $ \(v, run') -> uploadRun (on v world) run' (seconds at') validRun
  pure (Map.fromList [(run', 1) | (_, run') <- runs])

mib, fourGiB :: Integer
mib = 1024 * 1024
fourGiB = 4 * 1024 * mib

-- | A run whose archive the bucket lists at 4 GiB.
uploadLarge :: World -> Text -> UTCTime -> RunSpec -> IO ()
uploadLarge = uploadSized fourGiB

-- | A run whose archive the bucket lists at the given size.
uploadSized :: Integer -> World -> Text -> UTCTime -> RunSpec -> IO ()
uploadSized size world run' at' spec = do
  uploadRun world run' at' spec
  modifyIORef' (world ^. #sizes) (Map.insert (variantArchiveKey (world ^. #variant) run') size)

-- | A receipt that names a schedule revision accepted history does not hold.
unknownRevision :: RunSpec
unknownRevision = validRun {metadataEdit = KeyMap.insert "scheduleRevision" (Aeson.String (T.replicate 64 "f"))}

-- | The whole feed after each of @count@ cycles six minutes apart.
cyclesOf :: World -> Int -> IO [[EventPayload]]
cyclesOf world count = traverse (\_ -> (collect world >> drained world) <* advance world 360) [1 .. count]

completedIn :: [EventPayload] -> Map Text Int
completedIn payloads = Map.fromListWith (+) [(run', 1) | Just run' <- map completionRun payloads]

readsByKey :: World -> IO (Map Text Int)
readsByKey world = Map.mapKeysWith (+) fst <$> readIORef (world ^. #readsOf)

-- | Materialize everything committed, then every page of the feed.
drained :: World -> IO [EventPayload]
drained world = do
  materialized <- materializeOnce (world ^. #inventory) (world ^. #feed) fixtureBinding defaultBudget (pure "2026-11-17T01:00:00Z") >>= either (assertFailure . show) pure
  if materialized ^. #behind then drained world else pages Nothing
  where
    pages after' = do
      page <- readPage (world ^. #feed) fixtureBinding (readRequest & #limit .~ 100 & #after .~ after') >>= either (assertFailure . show) pure
      let here = [entry ^. #envelope . #payload | entry <- page ^. #entries]
      if page ^. #more then (here <>) <$> pages (page ^. #scannedTo) else pure here

-- * Acceptance fixtures

-- | An inventory whose one converged transaction is a reviewed ingestion of
-- run1 at the versions the world uploads (the fixture's changed scope
-- carries the ingestion pins).
ingestedInventory :: IO InventoryStore
ingestedInventory = do
  ops' <- fakeObjectOps
  store <- newObjectStore ops' fixtureBinding "client-a" Nothing >>= either (assertFailure . show) pure
  (reviewed, registry) <- preparedFixtureFrom "test/fixtures/inventory/valid-backup-ingestion.json" "operator-cli" id store (\_ _ -> pure AdapterEffectCompleted) (\_ _ -> pure RecoverySafeToRetry) (\_ r -> r)
  applied <- applyReviewed store registry reviewed >>= either (assertFailure . show) pure
  case applied of
    Converged _ -> pure store
    other -> assertFailure ("the ingestion did not converge: " <> show other)

materializeWith :: World -> InventoryStore -> IO [EventPayload]
materializeWith world store = do
  _ <- materializeOnce store (world ^. #feed) fixtureBinding defaultBudget (pure "2026-11-17T01:00:00Z") >>= either (assertFailure . show) pure
  page <- readPage (world ^. #feed) fixtureBinding readRequest >>= either (assertFailure . show) pure
  pure [entry ^. #envelope . #payload | entry <- page ^. #entries]

kindsOf :: [EventPayload] -> [EventKind]
kindsOf = map payloadKind

assertCrossReferenced :: [EventPayload] -> Assertion
assertCrossReferenced payloads = case ([c | BackupCompletedPayload c <- payloads], [a | BackupAcceptedPayload a <- payloads]) of
  ([completion], [acceptance]) -> do
    completion ^. #backup @?= backupIdFor ScheduledBackup ownerScope run1 (StoredVersion (archiveAddress run1) "v1") (StoredVersion (receiptAddress run1) "v2")
    acceptance ^. #backup @?= completion ^. #backup
    acceptance ^. #completion @?= eventIdText (eventIdFor (fixtureBinding ^. #identity) (completionKey (completion ^. #backup)))
  _ -> assertFailure ("expected one completion and one acceptance, got " <> show payloads)

lengthIs :: [a] -> Int -> Assertion
lengthIs items n = length items @?= n

ingestionPins, manualRecord :: Map Text Text
ingestionPins =
  Map.fromList
    [ ("scheduled.backup.id", run1)
    , ("scheduled.backup.object", archiveAddress run1)
    , ("scheduled.backup.object.version", "v1")
    , ("scheduled.backup.object.length", "13")
    , ("scheduled.backup.object.sha256", T.replicate 64 "a")
    , ("scheduled.backup.receipt", receiptAddress run1)
    , ("scheduled.backup.receipt.version", "v2")
    , ("scheduled.backup.receipt.digest", T.replicate 64 "b")
    , ("scheduled.backup.source.scope", "platform:database-mydb")
    ]
manualRecord =
  Map.fromList
    [ ("backup.record", "verified-v1")
    , ("backup.id", "manual-1")
    , ("backup.source.scope", "platform:database-mydb")
    , ("backup.object", "s3://nagare-backups/manual-databases/personal/mydb/manual-1.sql.gz")
    , ("backup.object.version", "m1")
    , ("backup.object.length", "10")
    , ("backup.object.sha256", T.replicate 64 "c")
    , ("backup.receipt", "s3://nagare-backups/manual-databases/personal/mydb/manual-1.sql.gz.receipt.json")
    , ("backup.receipt.version", "m2")
    , ("backup.receipt.digest", T.replicate 64 "d")
    ]
