-- | EP-183 M2 (ADR 28): scheduled backup retention as a graded target with a
-- reviewed prune. The policy, the prune selection, admission's retention
-- check, the status count, and a prune stopped at every operation.
module Nagare.Test.Backup.Retention
  ( backupRetentionTests
  )
where

import Control.Monad (forM_, when)
import Data.Aeson qualified as Aeson
import Data.Either (isLeft, isRight)
import Data.Generics.Labels ()
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), addDays, addUTCTime, defaultTimeLocale, formatTime, fromGregorian, getCurrentTime, secondsToDiffTime)
import InventoryTransactionSpec (fixtureBinding, recordingRegistryWith)
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapter
import Nagare.Inventory.BackupChain (resolveChain)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..), recoveryPointThresholds)
import Nagare.Inventory.BackupRetention
import Nagare.Inventory.Digest
import Nagare.Inventory.Execute
import Nagare.Inventory.Journal (OperationId, TransactionId, operationIdText)
import Nagare.Inventory.Lifecycle (decideRetirementAndCollection)
import Nagare.Inventory.Plan
import Nagare.Inventory.ScheduledPrune
import Nagare.Inventory.ScheduledPruneChain (orderChainPrunes)
import Nagare.Inventory.ScheduledReceipt (acceptedChainRun)
import Nagare.Inventory.ScheduledStore (ListedObject (..))
import Nagare.Inventory.Store
import Nagare.Resource.Inventory
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

backupRetentionTests :: [TestTree]
backupRetentionTests =
  [ testCase "retention keeps every point for 48 hours, the newest of each day for 30 days, and the newest" policyKeeps
  , testCase "retention keeps ties and the newest point however old, and refuses a future point" policyEdges
  , testCase "retention never places a point within any objective's breach window past policy" policyWindow
  , testCase "scheduled prune selects only accepted exact pairs past the retention policy" selection
  , testCase "admission refuses a prune of the newest, a recent, a day's newest, or an unsigned run" admissionRefuses
  , testCase "admission checks only new prunes, under the release policy, of one source's unpruned runs" admissionScope
  , testCase "server status counts accepted unpruned runs past policy" statusCount
  , testCase "a volume's scheduled run is pruned only under its own volume's prefix" volumePruneCompiles
  , testCase "F132: an app database's scheduled run is pruned under its own prefix and scope names" appDatabasePruneCompiles
  , testCase "a stopped volume prune stays recoverable after an application deploy (ADR 26)" volumeRecoveryAfterDeploy
  , testCase "a saved prune of an expired run is admitted and converges; pruning it again is refused" admittedPrune
  , testCase "a saved prune of the newest run refuses admission before any adapter effect" refusedNewest
  , testCase "a prune stopped at each operation closes by per-operation proof; its receipt recovery passes admission" stoppedPrunes
  , testCase "cleanup retires a run's scopes once its prune or recovery converged, never after a closed failure, and collects only retained Jobs" cleanupSelection
  , testCase "cleanup retires in the next prune review and collects in the two after, alone or beside a new prune, at every stop" laggedCleanup
  , testCase "IR-56 AC-4: a prune keeps every base of a kept point and takes a whole past-policy chain, dependants first" chainedPrune
  ]

-- | EP-288: chain A's newest-of-day point ten days ago depends on two
-- earlier runs of that day; chain B is forty days old.
chainedPrune :: Assertion
chainedPrune = do
  let chained name point full base =
        withScopeOverrides
          ( Map.union
              ( Map.fromList
                  ( ("scheduled.backup.chain.full", runId full)
                      : concat [[("scheduled.backup.chain.base", runId b), ("scheduled.backup.chain.base.receipt.digest", T.replicate 64 "b")] | Just b <- [base]]
                  )
              )
              (receiptFields name (Just point))
          )
          (scopeOf (receiptOwner name) [member (receiptOwner name) "receipt"])
      scopes =
        [ chained "a-full" (tenDaysAt 8) "a-full" Nothing
        , chained "a-1" (tenDaysAt 9) "a-full" (Just "a-full")
        , chained "a-2" (tenDaysAt 20) "a-full" (Just "a-1")
        , chained "b-full" (hoursAgo (40 * 24)) "b-full" Nothing
        , chained "b-1" (hoursAgo (40 * 24 - 1)) "b-full" (Just "b-full")
        , receiptScope "one-hour" (Just (hoursAgo 1))
        ]
      listed = concat [[ListedObject (objectKey name) (hoursAgo 0), ListedObject (receiptKey name) (hoursAgo 0)] | name <- ["a-full", "a-1", "a-2", "b-full", "b-1", "one-hour"]]
      select protected = selectScheduledPruneCandidates sourceScope scheduleId bucketAddress (bucketAddress <> keyPrefix) "sql.gz" standardRetention HourlyRecoveryPoint now protected scopes listed
      admit' = scheduledPruneRetentionAdmission standardRetention now (acceptedOf scopes)
  candidates <- expectRight (select Set.empty)
  Set.fromList (map scheduledPruneId candidates) @?= Set.fromList (map runId ["b-full", "b-1"])
  -- A run an accepted restore names keeps its base too.
  protectedB <- expectRight (select (Set.singleton (scopeIdText (receiptOwner "b-1"))))
  map scheduledPruneId protectedB @?= []
  forM_ ["a-full", "a-1"] $ \name ->
    assertBool ("admission removed " <> T.unpack name <> ", a base of a kept point") (isLeft (admit' [pruneScope name []]))
  admit' [pruneScope "b-full" [], pruneScope "b-1" []] @?= Right ()
  acceptedPastPolicy standardRetention now sourceScope scheduleId scopes @?= Right [receiptOwner "b-full", receiptOwner "b-1"]
  -- After chain B is pruned, every kept point still resolves to its full.
  let pruned = [receiptOwner "b-full", receiptOwner "b-1"]
      remaining = Map.fromList [(entry ^. #run, entry) | scope <- scopes, scopeId scope `notElem` pruned, Just entry <- [acceptedChainRun scope]]
  fmap (map (^. #run)) (resolveChain remaining (runId "a-2")) @?= Right (map runId ["a-full", "a-1", "a-2"])
  -- A base's prune runs after its dependant's.
  ordered <- either (assertFailure . T.unpack) pure (orderChainPrunes scopes [(receiptOwner name, (pruneScope name [], Map.empty)) | name <- ["b-full", "b-1"]])
  let jobOf scope = case [value | bundle <- scopeBundles scope, Managed value <- declarations bundle] of
        value : _ -> value
        [] -> error "a prune scope has a Job"
  case ordered of
    [(fullPrune, _), (dependantPrune, _)] -> do
      assertBool "a base's prune is not ordered after its dependant's" (OrderedAfter (jobOf dependantPrune ^. #identity) `elem` (jobOf fullPrune ^. #dependencies))
      jobOf dependantPrune ^. #dependencies @?= jobOf (pruneScope "b-1" []) ^. #dependencies
      scopeOverrides fullPrune @?= scopeOverrides (pruneScope "b-full" [])
    _ -> assertFailure "orderChainPrunes changed the number of prunes"

-- | EP-183 M2 (decided 2026-10-10): which scopes the next prune review
-- retires and which retained Jobs the one after collects.
cleanupSelection :: Assertion
cleanupSelection = do
  let revision n = ScopeRevision (ok (mkScopeGeneration n)) (contentDigest (TE.encodeUtf8 (T.pack (show n))))
      accepted scopes = Map.fromList [(scopeId scope, (revision 1, scope)) | scope <- scopes]
      prune = pruneScope "forty-days" []
      recovery = withScopeOverrides (Map.insert "scheduled.prune.recovery.review" "failed" (scopeOverrides prune)) (ok (mkScopeDeclaration (ok (mkScopeId Standalone "database-scheduled-prune-recovery-personal-mydb-forty-days")) []))
      cleanupOf scopes converged retained = scheduledPruneCleanup "personal" (DatabasePruneSource "mydb") sourceScope scheduleId (accepted scopes) converged retained
      withPrune = receiptScopes <> [prune]
  -- Converged at its accepted revision: the receipt and its prune go together.
  retire (cleanupOf withPrune (Map.singleton (scopeId prune) (revision 1)) Map.empty)
    @?= [scopeId prune, receiptOwner "forty-days"]
  -- Closed after a failure (accepted, never converged), or converged at an
  -- older revision: the run stays for recovery.
  retire (cleanupOf withPrune Map.empty Map.empty) @?= []
  retire (cleanupOf withPrune (Map.singleton (scopeId prune) (revision 2)) Map.empty) @?= []
  -- A converged receipt recovery finishes the run: all three scopes go.
  Set.fromList (retire (cleanupOf (withPrune <> [recovery]) (Map.singleton (scopeId recovery) (revision 1)) Map.empty))
    @?= Set.fromList [scopeId recovery, scopeId prune, receiptOwner "forty-days"]
  -- Another source's prunes are not this source's cleanup.
  retire (scheduledPruneCleanup "personal" (DatabasePruneSource "mydb") (ok (mkScopeId Standalone "other-source")) scheduleId (accepted withPrune) (Map.singleton (scopeId prune) (revision 1)) Map.empty) @?= []
  -- Nor are another schedule's of the same scope (another volume, EP-183 M3).
  retire (scheduledPruneCleanup "personal" (DatabasePruneSource "mydb") sourceScope otherSchedule (accepted withPrune) (Map.singleton (scopeId prune) (revision 1)) Map.empty) @?= []
  -- Only Jobs an accepted retirement of this source's scopes retained.
  let retainedBy owner =
        ( Nagare.Inventory.Store.RetainedIncarnation owner (revision 1) (ok (mkPhysicalIdentity "uid")) "t" Nothing Nothing
        , case member owner "job" of
            Managed value -> value
            _ -> error "member is managed"
        )
      receiptJob = declarationId (member (receiptOwner "forty-days") "job")
      otherJob = declarationId (member (ok (mkScopeId Standalone "database-scheduled-receipt-personal-otherdb-x")) "job")
      retained = Map.fromList [(receiptJob, retainedBy (receiptOwner "forty-days")), (otherJob, retainedBy (ok (mkScopeId Standalone "database-scheduled-receipt-personal-otherdb-x")))]
  collect (cleanupOf receiptScopes Map.empty retained) @?= [receiptJob]

-- | The lagged cleanup end to end: review k prunes, review k+1 retires the
-- run's scopes (alone, or beside a new prune stopped at each of its
-- operations), review k+2 collects the retained prune Job and review k+3 the
-- ingestion Job, each stopped at each of its deletes. A run's receipt and
-- prune scopes are always retired together.
laggedCleanup :: Assertion
laggedCleanup = do
  -- k+1 alone: a retirement has no operations; it applies at admission.
  (store, _) <- prunedStore
  cleanup1 <- cleanupNow store
  retire cleanup1 @?= [scopeId (pruneScope "forty-days" []), receiptOwner "forty-days"]
  collect cleanup1 @?= []
  retirement <- reviewChanges store [RetireScope owner RetainResources | owner <- retire cleanup1]
  reviewOperations (reviewedDocument retirement) @?= []
  converge store retirement
  -- k+2 collects the prune Job; k+3 the ingestion Job it ran after, which
  -- collection refuses while a retained consumer remains.
  let pruneJob = declarationId (member (scopeId (pruneScope "forty-days" [])) "prune-job")
      receiptJob = declarationId (member (receiptOwner "forty-days") "receipt")
  cleanup2 <- cleanupNow store
  retire cleanup2 @?= []
  collect cleanup2 @?= [pruneJob]
  reviewChanges store [CollectRetained pruneJob] >>= converge store
  cleanup3 <- cleanupNow store
  collect cleanup3 @?= [receiptJob]
  reviewChanges store [CollectRetained receiptJob] >>= converge store
  cleanupNow store >>= (@?= ScheduledCleanup [] [])
  (historyRetained <$> (loadInventoryHistory store >>= expectRight)) >>= (@?= Map.empty)
  -- Each collection review stopped at each of its deletes, resumed after
  -- proof, and the remaining steps then finish the run.
  forM_ [1 :: Int, 2] $ \stage -> do
    (sizing, _) <- prunedStore
    advance sizing stage
    stageReview <- cleanupNow sizing >>= \c -> reviewChanges sizing [CollectRetained resource | resource <- collect c]
    forM_ (map (plannedOperationId . reviewPlannedOperation) (reviewOperations (reviewedDocument stageReview))) $ \stopAt -> do
      (fresh, _) <- prunedStore
      advance fresh stage
      reviewed <- cleanupNow fresh >>= \c -> reviewChanges fresh [CollectRetained resource | resource <- collect c]
      stopAndResume fresh reviewed stopAt
      finish fresh
      cleanupNow fresh >>= (@?= ScheduledCleanup [] [])
      (historyRetained <$> (loadInventoryHistory fresh >>= expectRight)) >>= (@?= Map.empty)
  -- k+1 beside a new prune, stopped at each of the prune's operations.
  (probe, _) <- prunedStore
  probeCleanup <- cleanupNow probe
  beside <- reviewChanges probe (ReplaceScope (pruneScope "ten-days-morning" []) : [RetireScope owner RetainResources | owner <- retire probeCleanup])
  forM_ (map (plannedOperationId . reviewPlannedOperation) (reviewOperations (reviewedDocument beside))) $ \stopAt -> forM_ [False, True] $ \terminal -> do
    (fresh, _) <- prunedStore
    freshCleanup <- cleanupNow fresh
    reviewed <- reviewChanges fresh (ReplaceScope (pruneScope "ten-days-morning" []) : [RetireScope owner RetainResources | owner <- retire freshCleanup])
    if terminal then stopAndClose fresh reviewed stopAt else stopAndResume fresh reviewed stopAt
    history <- loadInventoryHistory fresh >>= expectRight
    let pair = [scopeId (pruneScope "forty-days" []), receiptOwner "forty-days"]
        acceptedNow owner = Map.member owner (historyAccepted history)
    assertBool "a run's receipt and prune scopes were split" (all acceptedNow pair || not (any acceptedNow pair))
    -- Whatever the stop left, the next cleanup is consistent with it.
    next <- cleanupNow fresh
    assertBool "cleanup offered a retired scope again" (all acceptedNow (retire next))
    -- A prune stopped and closed is left for recovery, never retired.
    when terminal $
      assertBool
        "a closed prune's run was offered for retirement"
        (receiptOwner "ten-days-morning" `notElem` retire next)

-- | Run the cleanup's review steps up to the given collection stage: the
-- retirement, then each earlier collection.
advance :: InventoryStore -> Int -> IO ()
advance store stage = do
  first' <- cleanupNow store
  reviewChanges store [RetireScope owner RetainResources | owner <- retire first'] >>= converge store
  forM_ [2 .. stage] $ \_ -> cleanupNow store >>= \c -> reviewChanges store [CollectRetained resource | resource <- collect c] >>= converge store

-- | Every remaining cleanup step, one review each.
finish :: InventoryStore -> IO ()
finish store = do
  next <- cleanupNow store
  case [RetireScope owner RetainResources | owner <- retire next] <> [CollectRetained resource | resource <- collect next] of
    [] -> pure ()
    changes -> reviewChanges store changes >>= converge store >> finish store

-- | A store with every run's receipt accepted and forty-days pruned (review k).
prunedStore :: IO (InventoryStore, ReviewedPlan)
prunedStore = do
  wall <- getCurrentTime
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "cleanup-test" >>= expectRight
  forM_ (receiptScopesAt wall) $ \scope -> reviewChanges store [ReplaceScope scope] >>= converge store
  prune <- reviewChanges store [ReplaceScope (pruneScope "forty-days" [])]
  converge store prune
  pure (store, prune)

cleanupNow :: InventoryStore -> IO ScheduledCleanup
cleanupNow store = do
  history <- loadInventoryHistory store >>= expectRight
  pure (scheduledPruneCleanup "personal" (DatabasePruneSource "mydb") sourceScope scheduleId (historyAccepted history) (headConverged (historyHead history)) (historyRetained history))

converge :: InventoryStore -> ReviewedPlan -> IO ()
converge store reviewed = do
  registry <- worldRegistry store (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (RecoveryProvedComplete (proof operation)))
  applyReviewed store registry reviewed >>= expectRight >>= \case
    Converged _ -> pure ()
    other -> assertFailure ("the review did not converge: " <> show other)

-- | Stop at one operation with the provider unreachable; once it answers with
-- proof, resume converges.
stopAndResume :: InventoryStore -> ReviewedPlan -> OperationId -> IO ()
stopAndResume store reviewed stopAt = do
  registry <- worldRegistry store (interruptAt stopAt) (\operation _ -> pure (if plannedOperationId operation == stopAt then RecoveryUnresolved "provider unreachable" else RecoveryProvedComplete (proof operation)))
  transaction <- stopped store registry reviewed stopAt
  answering <- worldRegistry store (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (RecoveryProvedComplete (proof operation)))
  resumeTransaction store answering transaction >>= expectRight >>= \case
    Converged _ -> pure ()
    other -> assertFailure ("resume after proof did not converge at " <> T.unpack (operationIdText stopAt) <> ": " <> show other)

-- | Stop at one operation; the provider then reports a terminal failure that
-- took effect, and close ends the transaction.
stopAndClose :: InventoryStore -> ReviewedPlan -> OperationId -> IO ()
stopAndClose store reviewed stopAt = do
  registry <- worldRegistry store (interruptAt stopAt) (\operation _ -> pure (if plannedOperationId operation == stopAt then RecoveryUnresolved "provider unreachable" else RecoveryProvedComplete (proof operation)))
  transaction <- stopped store registry reviewed stopAt
  answering <- worldRegistry store (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (if plannedOperationId operation == stopAt then RecoveryTerminalFailure (ok (mkPhysicalIdentity "failed-job")) else RecoveryProvedComplete (proof operation)))
  _ <- closeTransaction store answering (CloseInput transaction (reviewDigestOf reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused at " <> T.unpack (operationIdText stopAt) <> ": " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing

stopped :: InventoryStore -> AdapterRegistry -> ReviewedPlan -> OperationId -> IO TransactionId
stopped store registry reviewed stopAt =
  applyReviewed store registry reviewed >>= expectRight >>= \case
    StoppedAmbiguous tx _ _ -> pure tx
    other -> assertFailure ("the review did not stop at " <> T.unpack (operationIdText stopAt) <> ": " <> show other) >> pure (error "unreachable")

interruptAt :: OperationId -> PlannedOperation -> PreparedNative -> IO AdapterExecution
interruptAt stopAt operation _ = pure (if plannedOperationId operation == stopAt then AdapterEffectAmbiguous "interrupted" else AdapterEffectCompleted)

-- | A recording registry whose provider holds, at the moment it is asked,
-- exactly the members of the store's accepted scopes and its retained
-- incarnations, each at a fixed identity. Admission activates the desired
-- scopes before execution, so a created member is present when convergence
-- records its incarnation, and a retired one stays present until collected.
worldRegistry :: InventoryStore -> (PlannedOperation -> PreparedNative -> IO AdapterExecution) -> (PlannedOperation -> PreparedNative -> IO RecoveryDecision) -> IO AdapterRegistry
worldRegistry store execution recovery = do
  let base = recordingRegistryWith (\_ _ -> pure (Right ())) execution recovery
      observe resources = do
        history <- loadInventoryHistory store >>= expectRight
        let present =
              Set.fromList
                ( [declarationId declared | (_, scope) <- Map.elems (historyAccepted history), bundle <- scopeBundles scope, declared@(Managed _) <- declarations bundle]
                    <> Map.keys (historyRetained history)
                )
        pure (observationSet [(resource, if Set.member resource present then ObservedPresent (identityOf resource) else ConfirmedAbsent (contentDigest "absent")) | resource <- resources])
  pure (ok (mkAdapterRegistry [(ok (lookupAdapter base KubernetesExecutor)) {adapterObserve = observe}]))

identityOf :: ResourceId -> PhysicalIdentity
identityOf resource = ok (mkPhysicalIdentity (T.take 36 (digestText (contentDigest (TE.encodeUtf8 (resourceIdText resource))))))

-- | As `db prune-scheduled-backups` plans: compose, observe what the review
-- requires, decide retirements and collections, plan, publish.
reviewChanges :: InventoryStore -> [ScopeChange] -> IO ReviewedPlan
reviewChanges store changes = do
  history <- loadInventoryHistory store >>= expectRight
  selected <- maybe (assertFailure "no changes to review" >> pure (error "unreachable")) pure (NE.nonEmpty changes)
  let accepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding accepted (historyReservations history))) selected)
  planning <- loadInventoryPlanningHistory store candidate >>= expectRight
  registry <- worldRegistry store (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (RecoveryProvedComplete (proof operation)))
  observations <- observeWithRegistry registry (requirementsByExecutor (observationRequirements candidate planning)) >>= expectRight
  decisions <- expectRight (decideRetirementAndCollection candidate planning observations)
  proposal <- expectRight (planChanges candidate decisions planning observations)
  snapshot <- readStoreSnapshot store >>= expectRight
  bundle <- prepareReview registry snapshot proposal >>= expectRight
  _ <- publishReview store bundle >>= expectRight
  published <- readStoreSnapshot store >>= expectRight
  expectRight (verifyReview published bundle)

-- The fixed clock of the pure tests. The end-to-end tests place the same runs
-- relative to the wall clock, which admission reads.
now :: UTCTime
now = UTCTime (fromGregorian 2026 10 10) (secondsToDiffTime (12 * 3600))

hoursBefore :: UTCTime -> Integer -> UTCTime
hoursBefore clock hours = addUTCTime (fromInteger (negate (hours * 3600))) clock

hoursAgo :: Integer -> UTCTime
hoursAgo = hoursBefore now

-- | Ten days before, at this hour of that day.
tenDaysAt :: Integer -> UTCTime
tenDaysAt = tenDaysBefore now

tenDaysBefore :: UTCTime -> Integer -> UTCTime
tenDaysBefore clock hour = UTCTime (addDays (-10) (utctDay clock)) (secondsToDiffTime (hour * 3600))

-- | Name, signed recovery point (Nothing: a v4 receipt), past policy.
runsAt :: UTCTime -> [(Text, Maybe UTCTime, Bool)]
runsAt clock =
  [ ("forty-days", Just (hoursBefore clock (40 * 24)), True)
  , ("ten-days-morning", Just (tenDaysBefore clock 8), True)
  , ("ten-days-evening", Just (tenDaysBefore clock 20), False)
  , ("three-days", Just (hoursBefore clock 72), False)
  , ("forty-seven-hours", Just (hoursBefore clock 47), False)
  , ("one-hour", Just (hoursBefore clock 1), False)
  , ("unsigned", Nothing, False)
  ]

runs :: [(Text, Maybe UTCTime, Bool)]
runs = runsAt now

signedRuns :: [(Text, UTCTime)]
signedRuns = [(name, time) | (name, Just time, _) <- runs]

policyKeeps :: Assertion
policyKeeps = do
  split <- expectRight (splitByRetention standardRetention HourlyRecoveryPoint now signedRuns)
  pastPolicy split @?= ["forty-days", "ten-days-morning"]
  kept split @?= ["one-hour", "forty-seven-hours", "three-days", "ten-days-evening"]
  retentionPolicyText standardRetention @?= "all-172800s,daily-2592000s,newest"

policyEdges :: Assertion
policyEdges = do
  splitByRetention standardRetention HourlyRecoveryPoint now ([] :: [(Text, UTCTime)]) @?= Right (RetentionSplit [] [])
  -- The newest point is kept even when every point is older than 30 days.
  old <- expectRight (splitByRetention standardRetention DailyRecoveryPoint now [("a" :: Text, hoursAgo 1000), ("b", hoursAgo 2000)])
  old @?= RetentionSplit ["a"] ["b"]
  -- Two points tied for a day's newest time are both kept.
  tied <- expectRight (splitByRetention standardRetention HourlyRecoveryPoint now [("x" :: Text, tenDaysAt 20), ("y", tenDaysAt 20), ("z", tenDaysAt 1), ("n", hoursAgo 1)])
  pastPolicy tied @?= ["z"]
  assertBool "a future point was graded" (isLeft (splitByRetention standardRetention HourlyRecoveryPoint now [("f" :: Text, addUTCTime 60 now)]))

-- A policy shorter than an objective's breach window still keeps that window.
policyWindow :: Assertion
policyWindow = forM_ [minBound .. maxBound] $ \objective -> do
  let (_, breach) = recoveryPointThresholds objective
      short = RetentionPolicy {keepAllFor = 60, keepDailyFor = 0}
      young = [(T.pack (show minutes), addUTCTime (fromInteger (negate (minutes * 60))) now) | minutes <- [1, 30 .. breach `div` 60 - 1]]
  split <- expectRight (splitByRetention short objective now young)
  pastPolicy split @?= []
  assertBool "the standard keep-all window is shorter than a breach window" (keepAllFor standardRetention >= fromInteger breach)

-- Receipt scopes as ingestion accepts them.
sourceScope :: ScopeId
sourceScope = ok (mkScopeId Standalone "scheduled-prune-source")

-- | The schedule every fixture run was taken under, and another schedule of
-- the same scope (an application's second backed-up volume).
scheduleId, otherSchedule :: ResourceId
scheduleId = mintResourceId sourceScope (ok (mkLogicalKey "backup")) (ok (mkName "cronjob"))
otherSchedule = mintResourceId sourceScope (ok (mkLogicalKey "other")) (ok (mkName "cronjob"))

-- | A run's Job UID: lower-case hex in UUID form.
runId :: Text -> Text
runId name = T.intercalate "-" [T.take 8 raw, T.take 4 (T.drop 8 raw), T.take 4 (T.drop 12 raw), T.take 4 (T.drop 16 raw), T.take 12 (T.drop 20 raw)]
  where
    raw = digestText (contentDigest (TE.encodeUtf8 name))

bucketAddress, keyPrefix :: Text
bucketAddress = "s3://backups/"
keyPrefix = "databases/mydb/"

objectKey, receiptKey :: Text -> Text
objectKey name = keyPrefix <> runId name <> ".sql.gz"
receiptKey name = objectKey name <> ".receipt.json"

receiptOwner :: Text -> ScopeId
receiptOwner name = ok (mkScopeId Standalone ("database-scheduled-receipt-personal-mydb-" <> name))

receiptFields :: Text -> Maybe UTCTime -> Map.Map Text Text
receiptFields name point =
  Map.fromList
    ( [ ("scheduled.backup.source.scope", scopeIdText sourceScope)
      , ("scheduled.backup.schedule", resourceIdText scheduleId)
      , ("scheduled.backup.id", runId name)
      , ("scheduled.backup.object", bucketAddress <> objectKey name)
      , ("scheduled.backup.object.version", "object-version-" <> name)
      , ("scheduled.backup.object.length", "123")
      , ("scheduled.backup.object.sha256", T.replicate 64 "a")
      , ("scheduled.backup.receipt", bucketAddress <> receiptKey name)
      , ("scheduled.backup.receipt.version", "receipt-version-" <> name)
      , ("scheduled.backup.receipt.length", "456")
      , ("scheduled.backup.receipt.digest", T.replicate 64 "b")
      ]
        <> [("scheduled.backup.recovery.point", T.pack (formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" time)) | Just time <- [point]]
    )

receiptScope :: Text -> Maybe UTCTime -> ScopeDeclaration
receiptScope name point = withScopeOverrides (receiptFields name point) (scopeOf (receiptOwner name) [member (receiptOwner name) "receipt"])

receiptScopesAt :: UTCTime -> [ScopeDeclaration]
receiptScopesAt clock = [receiptScope name point | (name, point, _) <- runsAt clock]

receiptScopes :: [ScopeDeclaration]
receiptScopes = receiptScopesAt now

selection :: Assertion
selection = do
  let listedFor name =
        [ ListedObject (objectKey name) (hoursAgo 0)
        , ListedObject (receiptKey name) (hoursAgo 0)
        ]
      listed = concatMap (\(name, _, _) -> listedFor name) runs
      select protected scopes entries =
        selectScheduledPruneCandidates sourceScope scheduleId bucketAddress (bucketAddress <> keyPrefix) "sql.gz" standardRetention HourlyRecoveryPoint now protected scopes entries
  candidates <- expectRight (select Set.empty receiptScopes listed)
  map scheduledPruneId candidates @?= map runId ["forty-days", "ten-days-morning"]
  -- Another schedule's runs (EP-183 M3: another volume) are neither listed
  -- under this prefix nor candidates.
  withOther <- expectRight (select Set.empty (receiptScopes <> [otherVolumeRun]) listed)
  map scheduledPruneId withOther @?= map scheduledPruneId candidates
  map scheduledPruneObjectVersion candidates @?= ["object-version-forty-days", "object-version-ten-days-morning"]
  assertBool
    "an unknown object passed the complete-listing guard"
    (isLeft (select Set.empty receiptScopes (listed <> [ListedObject (keyPrefix <> "stray") now])))
  assertBool "a missing receipt passed the complete-listing guard" (isLeft (select Set.empty receiptScopes (drop 1 listed)))
  -- A run uploaded after the newest accepted one is tolerated and never a
  -- candidate; an older un-ingested run refuses until it is ingested.
  let uningested time = [ListedObject (objectKey "uningested") time, ListedObject (receiptKey "uningested") time]
  meanwhile <- expectRight (select Set.empty receiptScopes (listed <> uningested (addUTCTime 60 (hoursAgo 0))))
  map scheduledPruneId meanwhile @?= map scheduledPruneId candidates
  assertBool "an older un-ingested run was tolerated" (isLeft (select Set.empty receiptScopes (listed <> uningested (hoursAgo 1))))
  -- A run an accepted restore depends on stays, and an independent one goes.
  protectedOnly <- expectRight (select (Set.singleton (scopeIdText (receiptOwner "forty-days"))) receiptScopes listed)
  map scheduledPruneId protectedOnly @?= [runId "ten-days-morning"]
  -- A malformed signed time refuses rather than counting as unsigned.
  let malformed = withScopeOverrides (Map.insert "scheduled.backup.recovery.point" "yesterday" (receiptFields "one-hour" Nothing)) (scopeOf (receiptOwner "one-hour") [])
  assertBool "a malformed recovery point was trusted" (isLeft (select Set.empty (malformed : filter ((/= receiptOwner "one-hour") . scopeId) receiptScopes) listed))

-- | A prune scope as `db prune-scheduled-backups` compiles it, reduced to the
-- fields admission reads, with one Job and its prune proof.
pruneScope :: Text -> [(Text, Text)] -> ScopeDeclaration
pruneScope name extra =
  withScopeOverrides
    ( Map.fromList
        ( [ ("scheduled.prune.backup.scope", scopeIdText (receiptOwner name))
          , ("scheduled.prune.policy.scope", scopeIdText sourceScope)
          , ("scheduled.prune.policy.retention", retentionPolicyText standardRetention)
          ]
            <> extra
        )
    )
    (ok (mkScopeDeclaration owner [ResourceBundle [job] [] [] [] [proofOperation] []]))
  where
    owner = ok (mkScopeId Standalone ("database-scheduled-prune-personal-mydb-" <> name))
    -- The prune Job runs after the run's ingestion Job, as compiled.
    job = case member owner "prune-job" of
      Managed value -> Managed (value {dependencies = [OrderedAfter (declarationId (member (receiptOwner name) "receipt"))]})
      other -> other
    proofOperation =
      DeclaredOperation
        (mintResourceId owner (ok (mkLogicalKey "prune")) (ok (mkName "prune")))
        (declarationId job :| [])
        [ContentInput (contentDigest (TE.encodeUtf8 name))]
        OperatorRecovery
        PruneData

acceptedOf :: [ScopeDeclaration] -> Map.Map ScopeId (ScopeRevision, ScopeDeclaration)
acceptedOf scopes = Map.fromList [(scopeId scope, (ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest (TE.encodeUtf8 (scopeIdText (scopeId scope)))), scope)) | scope <- scopes]

admissionRefuses :: Assertion
admissionRefuses = do
  let admit' reviewed = scheduledPruneRetentionAdmission standardRetention now (acceptedOf receiptScopes) reviewed
  forM_ [(name, past) | (name, _, past) <- runs] $ \(name, past) ->
    assertBool
      ("admission of " <> T.unpack name <> " was " <> show (admit' [pruneScope name []]))
      ((if past then isRight else isLeft) (admit' [pruneScope name []]))
  -- Several expired runs prune together; one kept run refuses the whole review.
  admit' [pruneScope "forty-days" [], pruneScope "ten-days-morning" []] @?= Right ()
  assertBool "a kept run rode along with an expired one" (isLeft (admit' [pruneScope "forty-days" [], pruneScope "one-hour" []]))

admissionScope :: Assertion
admissionScope = do
  let admit' accepted reviewed = scheduledPruneRetentionAdmission standardRetention now (acceptedOf accepted) reviewed
      recovery = pruneScope "one-hour" [("scheduled.prune.recovery.review", digestText (contentDigest "failed"))]
  -- Receipt recovery of an admitted partial prune is not a new prune.
  admit' receiptScopes [recovery] @?= Right ()
  assertBool "another policy was admitted" (isLeft (admit' receiptScopes [pruneScope "forty-days" [("scheduled.prune.policy.retention", "all-3600s,daily-0s,newest")]]))
  assertBool "another source was admitted" (isLeft (admit' receiptScopes [pruneScope "forty-days" [("scheduled.prune.policy.scope", "elsewhere")]]))
  assertBool "an unaccepted run was admitted" (isLeft (admit' receiptScopes [pruneScope "never-ingested" []]))
  -- Once an accepted prune names a run, it is neither pruned again nor counted:
  -- with the evening run pruned, the morning run is that day's newest.
  let prunedEvening = receiptScopes <> [pruneScope "ten-days-evening" []]
  assertBool "a pruned run was pruned again" (isLeft (admit' prunedEvening [pruneScope "ten-days-evening" []]))
  assertBool "a day's surviving newest run was prunable" (isLeft (admit' prunedEvening [pruneScope "ten-days-morning" []]))
  -- EP-183 M3: a run is ranked only against its own schedule's runs. The
  -- only run of a second volume's schedule is that schedule's newest, however
  -- much newer the first volume's runs in the same scope are.
  assertBool "another schedule's newest run was prunable" (isLeft (admit' (receiptScopes <> [otherVolumeRun]) [pruneScope "other-volume" []]))
  admit' (receiptScopes <> [otherVolumeRun]) [pruneScope "forty-days" []] @?= Right ()

-- | EP-183 M3: a volume's run is pruned under its own volume's prefix and
-- scope names; a database's or another volume's prefix refuses.
volumePruneCompiles :: Assertion
volumePruneCompiles = do
  let run = runId "volume-run"
      volumeObject = "gs://bucket/scheduled-volumes/personal/web/uploads/" <> run <> ".tar.gz"
      owner = ok (mkScopeId Standalone ("volume-scheduled-receipt-personal-nagare-volbackup-web-uploads-" <> run))
      jobValue = Aeson.object ["apiVersion" Aeson..= ("batch/v1" :: Text), "kind" Aeson..= ("Job" :: Text), "metadata" Aeson..= Aeson.object ["name" Aeson..= ("ingest" :: Text), "namespace" Aeson..= ("personal" :: Text)]]
      jobBytes = ok (canonicalValue jobValue)
      job = case member owner "ingest" of
        Managed declared -> declared & #spec .~ NativeObject (contentDigest jobBytes)
        _ -> error "ingestion Job fixture is not managed"
      fields =
        Map.union
          (Map.fromList [("scheduled.backup.object", volumeObject), ("scheduled.backup.receipt", volumeObject <> ".receipt.json"), ("scheduled.backup.source.kind", "volume"), ("scheduled.backup.source.pvc", resourceIdText claimId)])
          (receiptFields "volume-run" (Just (hoursAgo 1000)))
      backup = withScopeOverrides fields (scopeOf owner [Managed job])
      candidate =
        ScheduledPruneCandidate owner run volumeObject "object-version-volume-run" 123 (T.replicate 64 "a") (volumeObject <> ".receipt.json") "receipt-version-volume-run" 456 (T.replicate 64 "b") (hoursAgo 1000)
      revision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "revision")
      volumePin = ClaimSchedulePin claimId (ok (mkPhysicalIdentity "claim-uid")) scheduleId (contentDigest "schedule-spec")
      request source pin =
        ScheduledPruneRequest source "personal" candidate revision (ok (mkPhysicalIdentity "ingest-uid")) sourceScope pin standardRetention (GcsBackend "project" "bucket") (SourceLocation "test" run)
      native = Map.singleton (job ^. #identity) (job, jobBytes)
      compiled source pin = compileScheduledPruneScope (request source pin) backup native
  failed <- case compiled (VolumePruneSource "web" "uploads") volumePin of
    Right (scope, _) -> do
      scopeIdText (scopeId scope) @?= "standalone:volume-scheduled-prune-personal-nagare-volbackup-web-uploads-" <> run
      Map.lookup "scheduled.prune.policy.revision" (scopeOverrides scope) @?= Nothing
      pure scope
    Left errors -> assertFailure ("a volume run's prune was refused: " <> show errors) >> pure (error "unreachable")
  assertBool "a volume run was pruned as a database run" (isLeft (compiled (DatabasePruneSource "web") (PolicyRevisionPin revision)))
  assertBool "a volume run was pruned as another volume's" (isLeft (compiled (VolumePruneSource "web" "other") volumePin))
  assertBool "a volume prune pinned a database's scope revision" (isLeft (compiled (VolumePruneSource "web" "uploads") (PolicyRevisionPin revision)))
  assertBool "a volume prune pinned another claim" (isLeft (compiled (VolumePruneSource "web" "uploads") (ClaimSchedulePin scheduleId (ok (mkPhysicalIdentity "claim-uid")) scheduleId (contentDigest "schedule-spec"))))
  -- ADR 26: its recovery pins the same claim and schedule, whatever the
  -- application scope's revision is now, and refuses a changed schedule.
  let recovery pin = compileScheduledPruneRecoveryScope (request (VolumePruneSource "web" "uploads") pin) backup native failed (ok (mkPhysicalIdentity "failed-uid")) (contentDigest "failed review")
  assertBool "the recovery of a stopped volume prune was refused" (isRight (recovery volumePin))
  assertBool "a recovery under a changed schedule was admitted" (isLeft (recovery (ClaimSchedulePin claimId (ok (mkPhysicalIdentity "claim-uid")) scheduleId (contentDigest "changed"))))
  assertBool "a recovery after the claim was replaced was admitted" (isLeft (recovery (ClaimSchedulePin claimId (ok (mkPhysicalIdentity "new-claim")) scheduleId (contentDigest "schedule-spec"))))

-- | F132: an app database's run is pruned under its own key space and scope
-- names, pinned to its scope revision as a database's is; a database's or
-- another app database's source refuses.
appDatabasePruneCompiles :: Assertion
appDatabasePruneCompiles = do
  let run = runId "appdb-run"
      object = "gs://bucket/app-databases/personal/alpha-pg/" <> run <> ".dump"
      owner = ok (mkScopeId Standalone ("appdb-scheduled-receipt-personal-alpha-pg-" <> run))
      jobValue = Aeson.object ["apiVersion" Aeson..= ("batch/v1" :: Text), "kind" Aeson..= ("Job" :: Text), "metadata" Aeson..= Aeson.object ["name" Aeson..= ("ingest" :: Text), "namespace" Aeson..= ("personal" :: Text)]]
      jobBytes = ok (canonicalValue jobValue)
      job = case member owner "ingest" of
        Managed declared -> declared & #spec .~ NativeObject (contentDigest jobBytes)
        _ -> error "ingestion Job fixture is not managed"
      fields =
        Map.union
          (Map.fromList [("scheduled.backup.object", object), ("scheduled.backup.receipt", object <> ".receipt.json")])
          (receiptFields "appdb-run" (Just (hoursAgo 1000)))
      backup = withScopeOverrides fields (scopeOf owner [Managed job])
      candidate =
        ScheduledPruneCandidate owner run object "object-version-appdb-run" 123 (T.replicate 64 "a") (object <> ".receipt.json") "receipt-version-appdb-run" 456 (T.replicate 64 "b") (hoursAgo 1000)
      revision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "revision")
      request source pin =
        ScheduledPruneRequest source "personal" candidate revision (ok (mkPhysicalIdentity "ingest-uid")) sourceScope pin standardRetention (GcsBackend "project" "bucket") (SourceLocation "test" run)
      compiled source pin = compileScheduledPruneScope (request source pin) backup (Map.singleton (job ^. #identity) (job, jobBytes))
  pruneSourceOwner "receipt" "personal" (AppDatabasePruneSource "alpha-pg") run @?= "appdb-scheduled-receipt-personal-alpha-pg-" <> run
  case compiled (AppDatabasePruneSource "alpha-pg") (PolicyRevisionPin revision) of
    Right (scope, _) -> do
      scopeIdText (scopeId scope) @?= "standalone:appdb-scheduled-prune-personal-alpha-pg-" <> run
      Map.lookup "scheduled.prune.policy.revision" (scopeOverrides scope) @?= Just (digestText (revisionDigest revision))
    Left errors -> assertFailure ("an app database run's prune was refused: " <> show errors)
  assertBool "an app database run was pruned as a database run" (isLeft (compiled (DatabasePruneSource "alpha-pg") (PolicyRevisionPin revision)))
  assertBool "an app database run was pruned as another app database's" (isLeft (compiled (AppDatabasePruneSource "beta-pg") (PolicyRevisionPin revision)))
  assertBool "an app database prune pinned a claim" (isLeft (compiled (AppDatabasePruneSource "alpha-pg") (ClaimSchedulePin claimId (ok (mkPhysicalIdentity "claim-uid")) scheduleId (contentDigest "schedule-spec"))))

-- | EP-183 (ADR 26): a volume prune stopped by a failed Job is closed; an
-- application deploy then moves its policy source's revision. Its recovery
-- review is still available and closes the run by per-operation proof, and
-- the deploy was refused only while the stopped transaction was open.
volumeRecoveryAfterDeploy :: Assertion
volumeRecoveryAfterDeploy = do
  store <- seededStore
  let pins = [("scheduled.prune.policy.claim", resourceIdText claimId), ("scheduled.prune.policy.claim.uid", "claim-uid"), ("scheduled.prune.policy.schedule", resourceIdText scheduleId), ("scheduled.prune.policy.schedule.spec", digestText (contentDigest "schedule-spec"))]
      failedPrune = pruneScope "forty-days" pins
      stopping = recordingRegistryWith (\_ _ -> pure (Right ())) (\_ _ -> pure (AdapterEffectAmbiguous "interrupted")) (\_ _ -> pure (RecoveryUnresolved "provider unreachable"))
      failing = recordingRegistryWith (\_ _ -> pure (Right ())) (\_ _ -> pure AdapterEffectCompleted) (\_ _ -> pure (RecoveryTerminalFailure (ok (mkPhysicalIdentity "failed-prune-job"))))
      deploy images = scopeOf sourceScope [member sourceScope image | image <- images]
      deployed images =
        reviewScope store completing (deploy images) >>= applyReviewed store completing >>= expectRight >>= \case
          Converged _ -> pure ()
          other -> assertFailure ("a deploy did not converge: " <> show other)
  -- The application (the volume's policy source) exists when the prune is
  -- reviewed.
  deployed ["web-v1"]
  reviewed <- reviewScope store stopping failedPrune
  transaction <-
    applyReviewed store stopping reviewed >>= expectRight >>= \case
      StoppedAmbiguous tx _ _ -> pure tx
      other -> assertFailure ("the volume prune did not stop: " <> show other) >> pure (error "unreachable")
  -- While the stopped prune is open, no other review applies.
  open <- loadInventoryHistory store >>= expectRight
  let openAccepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted open)
      deployCandidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding openAccepted (historyReservations open))) (ReplaceScope (deploy ["web-v1", "web-v2"]) :| []))
  openPlanning <- loadInventoryPlanningHistory store deployCandidate >>= expectRight
  case planChanges deployCandidate noLifecycleDecisions openPlanning (ok (observationSet [])) of
    Left errors -> assertBool "planning beside an open prune did not refuse for the active transaction" ("active-transaction" `elem` map planErrorCode (NE.toList errors))
    Right _ -> assertFailure "a deploy was planned while a stopped prune was open"
  record <- closeTransaction store failing (CloseInput transaction (reviewDigestOf reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  Map.elems (closedScopes record) @?= [KeepDesired]
  -- Once closed, an application deploy applies and moves the policy
  -- source's revision.
  deployed ["web-v1", "web-v2"]
  history <- loadInventoryHistory store >>= expectRight
  let document = reviewedDocument reviewed
      accepted = headAccepted (historyHead history)
  assertBool "the deploy did not move the policy source's revision" (Map.lookup sourceScope accepted /= Map.lookup sourceScope (reviewBaseRevisions document) && Map.member sourceScope (reviewBaseRevisions document))
  scheduledPruneRecoveryBasis (reviewBaseRevisions document) (reviewDesiredRevisions document) failedPrune accepted @?= Right ()
  -- The recovery review is admitted and closes the run by per-operation proof.
  wall <- getCurrentTime
  let recovery = pruneScope "forty-days" (pins <> [("scheduled.prune.recovery.review", digestText (reviewDigestOf reviewed))])
  scheduledPruneRetentionAdmission standardRetention wall (historyAccepted history) [recovery] @?= Right ()
  recovered <- reviewScope store completing recovery
  applyReviewed store completing recovered >>= expectRight >>= \case
    Converged _ -> pure ()
    other -> assertFailure ("the recovery did not converge: " <> show other)

-- | The claim of the fixture's volume runs.
claimId :: ResourceId
claimId = mintResourceId sourceScope (ok (mkLogicalKey "uploads")) (ok (mkName "pvc"))

-- | The only, 40-day-old run of a second schedule in the fixture scope.
otherVolumeRun :: ScopeDeclaration
otherVolumeRun =
  withScopeOverrides
    (Map.insert "scheduled.backup.schedule" (resourceIdText otherSchedule) (receiptFields "other-volume" (Just (hoursBefore now (40 * 24)))))
    (scopeOf (receiptOwner "other-volume") [member (receiptOwner "other-volume") "receipt"])

statusCount :: Assertion
statusCount = do
  acceptedPastPolicy standardRetention now sourceScope scheduleId receiptScopes @?= Right (map receiptOwner ["forty-days", "ten-days-morning"])
  acceptedPastPolicy standardRetention now sourceScope scheduleId (receiptScopes <> [pruneScope "forty-days" []]) @?= Right [receiptOwner "ten-days-morning"]
  acceptedPastPolicy standardRetention now (ok (mkScopeId Standalone "other-source")) scheduleId receiptScopes @?= Right []
  acceptedPastPolicy standardRetention now sourceScope otherSchedule receiptScopes @?= Right []
  retentionDetail "db prune-scheduled-backups" standardRetention 2 @?= "2 accepted scheduled recovery point(s) past policy (all-172800s,daily-2592000s,newest); review them with db prune-scheduled-backups"

-- End to end through the shared admission, with a recording registry.

-- | A store whose accepted history holds every run's receipt scope, the runs
-- placed relative to the wall clock.
seededStore :: IO InventoryStore
seededStore = do
  wall <- getCurrentTime
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "retention-test" >>= expectRight
  forM_ (receiptScopesAt wall) $ \scope -> do
    reviewed <- reviewScope store completing scope
    applyReviewed store completing reviewed >>= expectRight >>= \case
      Converged _ -> pure ()
      other -> assertFailure ("seeding a receipt did not converge: " <> show other)
  pure store

completing :: AdapterRegistry
completing = recordingRegistryWith (\_ _ -> pure (Right ())) (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (RecoveryProvedComplete (proof operation)))

admittedPrune :: Assertion
admittedPrune = do
  store <- seededStore
  calls <- newIORef (0 :: Int)
  let registry = recordingRegistryWith (\_ _ -> pure (Right ())) (\_ _ -> modifyIORef' calls (+ 1) >> pure AdapterEffectCompleted) (\operation _ -> pure (RecoveryProvedComplete (proof operation)))
  reviewed <- reviewScope store registry (pruneScope "forty-days" [])
  applyReviewed store registry reviewed >>= expectRight >>= \case
    Converged _ -> pure ()
    other -> assertFailure ("the expired prune did not converge: " <> show other)
  readIORef calls >>= assertBool "the prune ran no operation" . (> 0)
  again <- reviewScope store registry (pruneScope "forty-days" [("prune.again", "1")])
  applyReviewed store registry again >>= \case
    Left errors -> map admissionErrorCode (NE.toList errors) @?= ["retention-policy"]
    Right other -> assertFailure ("a pruned run was pruned again: " <> show other)

refusedNewest :: Assertion
refusedNewest = do
  store <- seededStore
  calls <- newIORef (0 :: Int)
  let registry = recordingRegistryWith (\_ _ -> modifyIORef' calls (+ 1) >> pure (Right ())) (\_ _ -> modifyIORef' calls (+ 1) >> pure AdapterEffectCompleted) (\_ _ -> pure (RecoveryUnresolved "no recovery"))
  forM_ ["one-hour", "forty-seven-hours", "ten-days-evening", "unsigned"] $ \name -> do
    reviewed <- reviewScope store registry (pruneScope name [])
    applyReviewed store registry reviewed >>= \case
      Left errors -> map admissionErrorCode (NE.toList errors) @?= ["retention-policy"]
      Right other -> assertFailure ("a kept run's prune was admitted: " <> T.unpack name <> " " <> show other)
  readIORef calls >>= (@?= 0)

-- | ADR 26: stop the prune at each of its operations, as an interrupted
-- provider leaves it, then take the exit per-operation proof selects. An
-- operation the provider proves complete resumes to convergence; a Job that
-- failed after deleting the object closes, keeping the prune scope. Either
-- way no transaction stays active, and the receipt recovery of a partial prune
-- is not a new prune, so retention admission lets it through.
stoppedPrunes :: Assertion
stoppedPrunes = do
  probe <- seededStore
  reviewedProbe <- reviewScope probe completing (pruneScope "forty-days" [])
  let operations = map (plannedOperationId . reviewPlannedOperation) (reviewOperations (reviewedDocument reviewedProbe))
  assertBool "the prune review has no operations" (not (null operations))
  forM_ operations $ \stopAt -> forM_ [False, True] $ \terminal -> do
    store <- seededStore
    -- The provider is unreachable when the operation stops, and answers later.
    let interrupted operation _ = pure (if plannedOperationId operation == stopAt then AdapterEffectAmbiguous "interrupted" else AdapterEffectCompleted)
        unreachable operation _ = pure (if plannedOperationId operation == stopAt then RecoveryUnresolved "provider unreachable" else RecoveryProvedComplete (proof operation))
        answer operation
          | plannedOperationId operation /= stopAt = RecoveryProvedComplete (proof operation)
          | terminal = RecoveryTerminalFailure (ok (mkPhysicalIdentity "failed-prune-job"))
          | otherwise = RecoveryProvedComplete (proof operation)
        registry = recordingRegistryWith (\_ _ -> pure (Right ())) interrupted unreachable
        answering = recordingRegistryWith (\_ _ -> pure (Right ())) (\_ _ -> pure AdapterEffectCompleted) (\operation _ -> pure (answer operation))
        label = T.unpack (operationIdText stopAt) <> (if terminal then " (terminal)" else " (proved)")
    reviewed <- reviewScope store registry (pruneScope "forty-days" [])
    transaction <-
      applyReviewed store registry reviewed >>= expectRight >>= \case
        StoppedAmbiguous tx _ _ -> pure tx
        other -> assertFailure ("the prune did not stop at " <> label <> ": " <> show other) >> pure (error "unreachable")
    if terminal
      then do
        record <- closeTransaction store answering (CloseInput transaction (reviewDigestOf reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused at " <> label <> ": " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
        Map.elems (closedScopes record) @?= [KeepDesired]
      else
        resumeTransaction store answering transaction >>= expectRight >>= \case
          Converged _ -> pure ()
          other -> assertFailure ("the proved prune did not resume at " <> label <> ": " <> show other)
    after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
    headActiveTransaction after @?= Nothing
    history <- loadInventoryHistory store >>= expectRight
    wall <- getCurrentTime
    assertBool ("the prune scope is not accepted at " <> label) (Map.member (scopeId (pruneScope "forty-days" [])) (historyAccepted history))
    scheduledPruneRetentionAdmission standardRetention wall (historyAccepted history) [pruneScope "forty-days" [("scheduled.prune.recovery.review", digestText (reviewDigestOf reviewed))]]
      @?= Right ()
    assertBool ("a stopped prune's run was prunable again at " <> label) (isLeft (scheduledPruneRetentionAdmission standardRetention wall (historyAccepted history) [pruneScope "forty-days" []]))

-- Review helpers.

reviewScope :: InventoryStore -> AdapterRegistry -> ScopeDeclaration -> IO ReviewedPlan
reviewScope store registry scope = do
  history <- loadInventoryHistory store >>= expectRight
  let accepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding accepted (historyReservations history))) (ReplaceScope scope :| []))
      facts = [(declarationId declared, ConfirmedAbsent (contentDigest "absent")) | bundle <- scopeBundles scope, declared@(Managed _) <- declarations bundle]
  planning <- loadInventoryPlanningHistory store candidate >>= expectRight
  proposal <- expectRight (planChanges candidate noLifecycleDecisions planning (ok (observationSet facts)))
  snapshot <- readStoreSnapshot store >>= expectRight
  bundle <- prepareReview registry snapshot proposal >>= expectRight
  _ <- publishReview store bundle >>= expectRight
  published <- readStoreSnapshot store >>= expectRight
  expectRight (verifyReview published bundle)

reviewDigestOf :: ReviewedPlan -> ContentDigest
reviewDigestOf = contentDigest . encodeReviewDocument . reviewedDocument

scopeOf :: ScopeId -> [Declaration] -> ScopeDeclaration
scopeOf owner members = ok (mkScopeDeclaration owner [ResourceBundle members [] [] [] [] []])

-- | A completed Job as ingestion and pruning compile them: deleted when
-- unreferenced, stateless, so a retired one is collectable.
member :: ScopeId -> Text -> Declaration
member owner role =
  Managed
    ManagedResource
      { identity = mintResourceId owner (ok (mkLogicalKey role)) (ok (mkName "resource"))
      , owner = owner
      , executor = KubernetesExecutor
      , address = Kubernetes cluster "batch" (ok (mkName "job")) (Just (ok (mkName "personal"))) (ok (mkName (nameText (scopeName owner) <> "-" <> role)))
      , aliases = []
      , spec = NativeObject (contentDigest (TE.encodeUtf8 role))
      , lifecycle = DeleteWhenUnreferenced
      , dataPolicy = Stateless
      , sensitivity = Public
      , dependencies = []
      , delegations = []
      , source = SourceLocation "test" role
      }
  where
    cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))

proof :: PlannedOperation -> ContentDigest
proof = contentDigest . TE.encodeUtf8 . operationIdText . plannedOperationId

ok :: (Show e) => Either e a -> a
ok = either (error . show) id

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (\err -> assertFailure (show err) >> pure (error "unreachable")) pure
