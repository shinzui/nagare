-- | Data / ScheduledPrune. Executable-private CLI boundary.
module Nagare.Cli.Data.ScheduledPrune
  ( runReviewedScheduledPrunePlan
  , runReviewedScheduledPruneRecoveryPlan
  )
where

import Control.Monad (forM, forM_)
import Data.ByteString qualified as BS
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Nagare.Cli.Data.ScheduleObservation
  ( scheduledProducerInFlight
  )
import Nagare.Cli.Inventory.Adapters (inventoryKubernetesAdapter)
import Nagare.Cli.Inventory.Planning
  ( inventoryPlanRegistryWithNative
  )
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.ObjectStore (resolveStoreBackend)
import Nagare.Cli.Runtime.Target
  ( activeTarget
  , resolvePlatformWorkspace
  )
import Nagare.Cluster.GcsJob (storeObjectUrl)
import Nagare.Cluster.Kubeconfig (kubeconfigPath)
import Nagare.Database.Backup (volumeBackupScheduleName)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (pvcName)
import Nagare.Inventory.Adapter qualified as InventoryAdapter
import Nagare.Inventory.Adapters.Kubernetes
  ( KubernetesState (KubernetesFailed, KubernetesPresent)
  , kubernetesObserve
  )
import Nagare.Inventory.Adapters.KubernetesRuntime
  ( KubernetesRuntimeConfig (KubernetesRuntimeConfig)
  , mkKubernetesRuntimeOpsWithCacheKey
  )
import Nagare.Inventory.AppDatabase (AppDatabaseScheduleSource (..), appDatabaseScheduleSource)
import Nagare.Inventory.Backup
  ( ScheduledReceiptExpectation
      ( scheduledFormat
      , scheduledObjectPrefix
      , scheduledObjective
      , scheduledPolicyRevision
      )
  , scheduledAppDatabaseReceiptExpectationFromCronJob
  , scheduledReceiptExpectationFromCronJob
  , scheduledVolumeReceiptExpectationFromCronJob
  )
import Nagare.Inventory.BackupRetention (retentionPolicyText, standardRetention)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.DataService (acceptedFoundationNamespace)
import Nagare.Inventory.Digest qualified as InventoryDigest
import Nagare.Inventory.KubernetesReview
  ( kubernetesSpecsFromReview
  )
import Nagare.Inventory.Lifecycle (decideRetirementAndCollection)
import Nagare.Inventory.Plan qualified as InventoryPlan
import Nagare.Inventory.ScheduledGcs (withScheduledObjectStore)
import Nagare.Inventory.ScheduledPrune
  ( PrunePolicyPin (..)
  , PruneSource (..)
  , ScheduledCleanup (..)
  , ScheduledPruneCandidate (..)
  , ScheduledPruneRequest (..)
  , classifyStoppedPrune
  , compileScheduledPruneRecoveryScope
  , compileScheduledPruneScope
  , notYetIngestedRuns
  , pruneSourceOwner
  , recoverScheduledPruneCandidate
  , scheduledPruneCleanup
  , scheduledPruneRecoveryBasis
  , selectScheduledPruneCandidates
  )
import Nagare.Inventory.ScheduledPruneChain (orderChainPrunes)
import Nagare.Inventory.ScheduledStore
  ( ListedObject (listedKey, listedModified)
  , ObjectReader
    ( listObjectEntries
    , listObjectVersions
    , readObjectToFile
    )
  , StoredObject (storedLength, storedVersion)
  )
import Nagare.Inventory.Status qualified as InventoryStatus
import Nagare.Inventory.Store qualified as InventoryStore
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Policy (RetirementIntent (RetainResources))
import Nagare.Resource.Reference qualified as ResourceReference
import Nagare.Resource.Types qualified as Resource
import Nagare.Resource.Wire qualified as ResourceWire
import Nagare.Target (Mode (Local), contextNameText)
import System.Directory (doesFileExist)
import System.Environment (setEnv)
import System.IO.Temp (withSystemTempDirectory)

-- | EP-183 M2: review the accepted scheduled runs of one database that the
-- retention policy (ADR 28) places past policy, one exact prune scope each.
-- Admission re-evaluates the policy against the accepted receipts before any
-- effect. Both backends: GCS deletes are generation-pinned, and a failed Job
-- is finished by `db recover-scheduled-prune`. EP-183 M3: the same review for
-- one backup-included volume of an application (`storage
-- prune-scheduled-backups`), whose runs are ranked only against the runs of
-- that volume's schedule.
runReviewedScheduledPrunePlan :: Maybe String -> PruneSource -> Text -> Maybe String -> FilePath -> IO ()
runReviewedScheduledPrunePlan mctx runSource namespaceName bucketArg output = do
  active <- activeTarget mctx
  when (active ^. #profile . #mode == Local) $ do
    selectedKubeconfig <- kubeconfigPath (active ^. #contextName)
    exists <- doesFileExist selectedKubeconfig
    unless exists (dieT "reviewed local scheduled prune kubeconfig is missing")
    setEnv "KUBECONFIG" selectedKubeconfig
  (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
  snapshot <- Inventory.loadTargetSnapshot active
  (cluster, _) <- either dieT pure (acceptedFoundationNamespace snapshot namespaceName)
  let findAddress api kind name = either dieT pure (Resource.kubernetesAddress cluster api kind (Just namespaceName) name)
      members scope address =
        [ member
        | bundle <- ResourceInventory.scopeBundles scope
        , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
        , member ^. #address == address
        ]
      scopes = map snd (Map.elems (ResourceInventory.snapshotScopes snapshot))
      unique sourceScope label address = case members sourceScope address of
        [single] -> pure single
        _ -> dieT ("scheduled prune requires one accepted " <> label)
  -- A database's source is its StatefulSet's scope; a volume's is the scope of
  -- its schedule, ordered after exactly the one claim it archives.
  (sourceScope, stateful, pvc, cron, signing) <- case runSource of
    DatabasePruneSource database -> do
      statefulAddress <- findAddress "apps/v1" "StatefulSet" database
      (sourceScope, stateful) <- case [(scope, member) | scope <- scopes, member <- members scope statefulAddress] of
        [single] -> pure single
        _ -> dieT "scheduled prune requires one accepted database source"
      pvc <- unique sourceScope "database PVC" =<< findAddress "v1" "PersistentVolumeClaim" (dbPvcName database)
      cron <- unique sourceScope "backup CronJob" =<< findAddress "batch/v1" "CronJob" ("nagare-dbbackup-" <> database)
      signing <- unique sourceScope "backup signing Secret" =<< findAddress "v1" "Secret" ("nagare-dbbackup-" <> database <> "-signing")
      pure (sourceScope, Just stateful, pvc, cron, signing)
    VolumePruneSource app volume -> do
      let schedule = volumeBackupScheduleName app volume
      cronAddress <- findAddress "batch/v1" "CronJob" schedule
      (sourceScope, cron) <- case [(scope, member) | scope <- scopes, member <- members scope cronAddress] of
        [single] -> pure single
        _ -> dieT "scheduled prune requires one accepted volume backup CronJob"
      signing <- unique sourceScope "backup signing Secret" =<< findAddress "v1" "Secret" (schedule <> "-signing")
      pvc <- unique sourceScope "volume claim" =<< findAddress "v1" "PersistentVolumeClaim" (pvcName app volume)
      unless
        (ResourceReference.OrderedAfter (pvc ^. #identity) `elem` (cron ^. #dependencies))
        (dieT "scheduled volume backup is not ordered after the volume's accepted claim")
      pure (sourceScope, Nothing, pvc, cron, signing)
    -- EP-202 (F132): an app database's schedule is its own scope's; its
    -- source is its server's StatefulSet and claim.
    AppDatabasePruneSource appDatabase -> do
      found <- either dieT pure (appDatabaseScheduleSource snapshot cluster namespaceName appDatabase)
      pure (found ^. #scope, Just (found ^. #statefulSet), found ^. #claim, found ^. #schedule, found ^. #signing)
  store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
  history <- InventoryPlan.loadInventoryHistory store >>= either (dieT . T.pack . show) pure
  let acceptedRevision scope = case Map.lookup (ResourceInventory.scopeId scope) (InventoryPlan.historyAccepted history) of
        Just (revision, accepted) | accepted == scope -> pure revision
        _ -> dieT "scheduled prune source or receipt differs from accepted history"
  sourceRevision <- acceptedRevision sourceScope
  acceptedInventory <- either (dieT . T.pack . show) pure (ResourceInventory.composeSnapshot snapshot)
  (acceptedNative, _) <- InventoryStatus.loadAcceptedNative store history acceptedInventory >>= either dieT pure
  let sourceIds = map (^. #identity) (maybe [] pure stateful <> [pvc, cron, signing])
      sourceNative = Map.restrictKeys acceptedNative (Set.fromList sourceIds)
  unless (Map.size sourceNative == length sourceIds) (dieT "scheduled prune source lacks accepted private native evidence")
  sourceAdapter <-
    inventoryKubernetesAdapter
      active
      (ResourceInventory.snapshotBinding snapshot)
      (\_ -> pure (Left "scheduled prune source observation does not use a cache key"))
      sourceNative
  observed <- InventoryAdapter.adapterObserve sourceAdapter sourceIds >>= either dieT pure
  let physical resource = case Map.lookup resource (InventoryAdapter.observationMap observed) of
        Just (InventoryAdapter.ObservedPresent uid) -> pure uid
        _ -> dieT "scheduled prune source, schedule, or signing key is absent or drifted"
  statefulUid <- traverse (physical . (^. #identity)) stateful
  pvcUid <- physical (pvc ^. #identity)
  cronUid <- physical (cron ^. #identity)
  _ <- physical (signing ^. #identity)
  inFlight <- scheduledProducerInFlight (contextNameText (active ^. #contextName)) namespaceName cronUid
  when inFlight (dieT "scheduled backup producer has not completed successfully")
  (_, cronBytes) <- maybe (dieT "accepted CronJob lacks private native bytes") pure (Map.lookup (cron ^. #identity) sourceNative)
  backend <- resolveStoreBackend mctx bucketArg
  expectation <- either dieT pure $ case (runSource, statefulUid) of
    (DatabasePruneSource database, Just uid) -> scheduledReceiptExpectationFromCronJob backend namespaceName database uid pvcUid cronBytes
    (VolumePruneSource app volume, Nothing) -> scheduledVolumeReceiptExpectationFromCronJob backend namespaceName (volumeBackupScheduleName app volume) pvcUid cronBytes
    (AppDatabasePruneSource appDatabase, Just uid) -> scheduledAppDatabaseReceiptExpectationFromCronJob backend namespaceName appDatabase uid pvcUid cronBytes
    _ -> Left "scheduled prune source has another shape than its kind"
  let bucketAddress = storeObjectUrl backend ""
      prefix = scheduledObjectPrefix expectation
  keyPrefix <- maybe (dieT "accepted schedule has another bucket") pure (T.stripPrefix bucketAddress prefix)
  listedResult <- withScheduledObjectStore (contextNameText (active ^. #contextName)) backend (\reader -> listObjectEntries reader keyPrefix)
  listed <- either dieT pure listedResult >>= either dieT pure
  let receiptScopes =
        [ scope
        | scope <- scopes
        , Map.lookup "scheduled.backup.source.scope" (ResourceInventory.scopeOverrides scope)
            == Just (Resource.scopeIdText (ResourceInventory.scopeId sourceScope))
        , Map.lookup "scheduled.backup.schedule" (ResourceInventory.scopeOverrides scope)
            == Just (Resource.resourceIdText (cron ^. #identity))
        ]
      -- A scope that records the run's scope or its receipt depends on it: a
      -- scratch restore names the run's scope, a rebuild restore its receipt.
      dependsOn backup scope =
        let backupId = Resource.scopeIdText (ResourceInventory.scopeId backup)
            backupMembers =
              [ member ^. #identity
              | bundle <- ResourceInventory.scopeBundles backup
              , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
              ]
         in ResourceInventory.scopeId scope /= ResourceInventory.scopeId backup
              && Map.notMember "scheduled.prune.backup.scope" (ResourceInventory.scopeOverrides scope)
              -- EP-288: a later run of the schedule orders its ingestion after
              -- its base's; retention keeps a kept run's bases, and a whole
              -- past-policy chain is pruned together.
              && ResourceInventory.scopeId scope `notElem` map ResourceInventory.scopeId receiptScopes
              && ( backupId `elem` Map.elems (ResourceInventory.scopeOverrides scope)
                     || any (`elem` Map.elems (ResourceInventory.scopeOverrides scope)) (Map.lookup "scheduled.backup.receipt" (ResourceInventory.scopeOverrides backup))
                     || or
                       [ ResourceReference.OrderedAfter identity `elem` (member ^. #dependencies)
                       | bundle <- ResourceInventory.scopeBundles scope
                       , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                       , identity <- backupMembers
                       ]
                 )
      -- An accepted restore that depends on a run keeps that run.
      protected =
        Set.fromList
          [ Resource.scopeIdText (ResourceInventory.scopeId backup)
          | backup <- receiptScopes
          , any (dependsOn backup) scopes
          ]
  forM_ receiptScopes $ \receiptScope -> do
    let fields = ResourceInventory.scopeOverrides receiptScope
        alreadyPruned =
          any
            ( \scope ->
                Map.lookup "scheduled.prune.backup.scope" (ResourceInventory.scopeOverrides scope)
                  == Just (Resource.scopeIdText (ResourceInventory.scopeId receiptScope))
            )
            scopes
        -- EP-183 M3: an application's scope revision moves with every
        -- deploy, so a volume run is current while it was taken from the
        -- current claim incarnation. A database's or an app database's scope
        -- revision moves with every declaration change, so its run is current
        -- while taken from the current server incarnations (EP-207). Its
        -- schedule revision may be any converged one: ingestion verified it.
        currentClaim = Map.lookup "scheduled.backup.source.pvc.uid" fields == Just (Resource.physicalIdentityText pvcUid)
        currentServer = currentClaim && Map.lookup "scheduled.backup.source.statefulset.uid" fields == (Resource.physicalIdentityText <$> statefulUid)
        currentSource = case runSource of
          DatabasePruneSource _ -> currentServer
          VolumePruneSource _ _ -> currentClaim
          AppDatabasePruneSource _ -> currentServer
    unless
      (alreadyPruned || currentSource)
      (dieT "scheduled backup was admitted from another source incarnation; it is not pruned under this one")
  now <- getCurrentTime
  candidates <-
    either
      dieT
      pure
      ( selectScheduledPruneCandidates
          (ResourceInventory.scopeId sourceScope)
          (cron ^. #identity)
          bucketAddress
          prefix
          (scheduledFormat expectation)
          standardRetention
          (scheduledObjective expectation)
          now
          protected
          scopes
          listed
      )
  let knownRuns =
        Set.fromList [run | scope <- receiptScopes, Just run <- [Map.lookup "scheduled.backup.id" (ResourceInventory.scopeOverrides scope)]]
      prunedNames =
        Set.fromList [selected | scope <- scopes, Just selected <- [Map.lookup "scheduled.prune.backup.scope" (ResourceInventory.scopeOverrides scope)]]
      expectedKeys =
        Set.fromList
          [ key
          | scope <- receiptScopes
          , Set.notMember (Resource.scopeIdText (ResourceInventory.scopeId scope)) prunedNames
          , field <- ["scheduled.backup.object", "scheduled.backup.receipt"]
          , Just address <- [Map.lookup field (ResourceInventory.scopeOverrides scope)]
          , Just key <- [T.stripPrefix bucketAddress address]
          ]
  pending <- either dieT pure (notYetIngestedRuns keyPrefix (scheduledFormat expectation) knownRuns expectedKeys listed)
  forM_ pending $ \run -> TIO.putStrLn ("Not yet ingested, newer than every accepted run, kept: " <> run)
  -- EP-183 M2: each prune review also carries the lagged cleanup of runs
  -- pruned by earlier reviews; a review may carry only that cleanup.
  let cleanup =
        scheduledPruneCleanup
          namespaceName
          runSource
          (ResourceInventory.scopeId sourceScope)
          (cron ^. #identity)
          (InventoryPlan.historyAccepted history)
          (InventoryStore.headConverged (InventoryPlan.historyHead history))
          (InventoryPlan.historyRetained history)
  when
    (null candidates && null (retire cleanup) && null (collect cleanup))
    (dieT ("no accepted scheduled backup is past the retention policy (" <> retentionPolicyText standardRetention <> ") and nothing pruned earlier awaits cleanup"))
  policyPin <- case runSource of
    VolumePruneSource _ _ -> case cron ^. #spec of
      ResourceInventory.NativeObject spec -> pure (ClaimSchedulePin (pvc ^. #identity) pvcUid (cron ^. #identity) spec)
      _ -> dieT "accepted volume backup CronJob has no native spec"
    _ -> pure (PolicyRevisionPin sourceRevision)
  let contextName = contextNameText (active ^. #contextName)
  context <- either dieT pure (Resource.mkContextId contextName)
  let config = KubernetesRuntimeConfig context contextName (fmap (fmap (const ())) (guardKubernetesContext active))
  compiledRuns <- forM candidates $ \selected -> do
    backup <- case [scope | scope <- receiptScopes, ResourceInventory.scopeId scope == scheduledPruneScope selected] of
      [single] -> pure single
      _ -> dieT "selected scheduled receipt is no longer unique"
    backupRevision <- acceptedRevision backup
    ingestionJob <- case [ member
                         | bundle <- ResourceInventory.scopeBundles backup
                         , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                         , case member ^. #address of
                             Resource.Kubernetes _ "batch" kind (Just ns) _ ->
                               Resource.nameText kind == "job" && Resource.nameText ns == namespaceName
                             _ -> False
                         ] of
      [single] -> pure single
      _ -> dieT "selected scheduled receipt lacks one ingestion Job"
    backupNative <- case Map.lookup (ingestionJob ^. #identity) acceptedNative of
      Just pair | fst pair == ingestionJob -> pure (Map.singleton (ingestionJob ^. #identity) pair)
      _ -> dieT "selected scheduled receipt lacks private native evidence"
    let ops =
          mkKubernetesRuntimeOpsWithCacheKey
            config
            (\_ -> pure (Left "scheduled receipt Job observation does not use a cache key"))
            backupNative
    state <- kubernetesObserve ops (ingestionJob ^. #identity)
    backupUid <- case (state, Map.lookup (ingestionJob ^. #identity) backupNative) of
      (KubernetesPresent uid _ (Just owner) digest, Just (_, bytes))
        | owner == ingestionJob ^. #identity && digest == InventoryDigest.contentDigest bytes -> pure uid
      _ -> dieT "scheduled receipt ingestion Job is absent, incomplete, or drifted"
    let request =
          ScheduledPruneRequest
            { scheduledPruneFrom = runSource
            , scheduledPruneNamespace = namespaceName
            , scheduledPruneCandidate = selected
            , scheduledPruneBackupRevision = backupRevision
            , scheduledPruneBackupJobUid = backupUid
            , scheduledPrunePolicyScope = ResourceInventory.scopeId sourceScope
            , scheduledPrunePolicyPin = policyPin
            , scheduledPruneRetention = standardRetention
            , scheduledPruneBackend = backend
            , scheduledPruneSource = Resource.SourceLocation (pruneCommand runSource) (scheduledPruneId selected)
            }
    (pruneScope, pruneNative) <- either (dieT . T.pack . show) pure (compileScheduledPruneScope request backup backupNative)
    case Map.lookup (ResourceInventory.scopeId pruneScope) (ResourceInventory.snapshotScopes snapshot) of
      Just (_, prior) | prior /= pruneScope -> dieT "scheduled prune review for this run has another accepted intent"
      _ -> pure ()
    pure (ResourceInventory.scopeId backup, (pruneScope, Map.union pruneNative backupNative))
  -- EP-288: a base is pruned after every dependant pruned in this review.
  compiled <- either dieT pure (orderChainPrunes receiptScopes compiledRuns)
  replacements <-
    maybe
      (dieT "no scheduled prune or cleanup change")
      pure
      ( NE.nonEmpty
          ( [ResourceInventory.ReplaceScope scope | (scope, _) <- compiled]
              <> [ResourceInventory.RetireScope owner RetainResources | owner <- retire cleanup]
              <> [ResourceInventory.CollectRetained resource | resource <- collect cleanup]
          )
      )
  candidate <- either (dieT . T.pack . show) pure (ResourceInventory.composeInventory snapshot replacements)
  let native = Map.unions (sourceNative : map snd compiled)
  Inventory.planInventoryCandidateWithDecider
    (inventoryPlanRegistryWithNative active workspace native)
    (\planning observations -> decideRetirementAndCollection candidate planning observations)
    active
    candidate
    output
  TIO.putStrLn
    ( "Saved exact scheduled pruning review: "
        <> T.pack (show (length candidates))
        <> " run(s) past the retention policy; retiring "
        <> T.pack (show (length (retire cleanup)))
        <> " scope(s) of runs pruned earlier; collecting "
        <> T.pack (show (length (collect cleanup)))
        <> " retained Job(s)."
    )

-- | Where a review came from: the command and its source.
pruneCommand, recoverCommand :: PruneSource -> Text
pruneCommand = \case
  DatabasePruneSource database -> "db prune-scheduled-backups/" <> database
  VolumePruneSource app volume -> "storage prune-scheduled-backups/" <> app <> "/" <> volume
  AppDatabasePruneSource appDatabase -> "db app-database prune-scheduled-backups/" <> appDatabase
recoverCommand = \case
  DatabasePruneSource database -> "db recover-scheduled-prune/" <> database
  VolumePruneSource app volume -> "storage recover-scheduled-prune/" <> app <> "/" <> volume
  AppDatabasePruneSource appDatabase -> "db app-database recover-scheduled-prune/" <> appDatabase

runReviewedScheduledPruneRecoveryPlan ::
  Maybe String ->
  PruneSource ->
  Text ->
  Text ->
  Maybe String ->
  FilePath ->
  FilePath ->
  IO ()
runReviewedScheduledPruneRecoveryPlan
  mctx
  runSource
  namespaceName
  backupId
  bucketArg
  failedDirectory
  output = do
    active <- activeTarget mctx
    when (active ^. #profile . #mode == Local) $ do
      selectedKubeconfig <- kubeconfigPath (active ^. #contextName)
      exists <- doesFileExist selectedKubeconfig
      unless exists (dieT "reviewed local prune recovery kubeconfig is missing")
      setEnv "KUBECONFIG" selectedKubeconfig
    (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
    snapshot <- Inventory.loadTargetSnapshot active
    store <-
      Inventory.openTargetStoreReadOnly active
        >>= either (dieT . T.pack . show) pure
    history <-
      InventoryPlan.loadInventoryHistory store
        >>= either (dieT . T.pack . show) pure
    unless
      ( isNothing
          ( InventoryStore.headActiveTransaction
              (InventoryPlan.historyHead history)
          )
      )
      (dieT "scheduled prune recovery requires the failed transaction to be abandoned")
    localReview <- InventoryPlan.loadReviewBundle failedDirectory >>= either dieT pure
    let reviewDigest = InventoryPlan.reviewDigest localReview
    published <-
      InventoryPlan.loadPublishedReview store reviewDigest
        >>= either (dieT . T.pack . show) pure
    unless
      ( InventoryPlan.reviewBundleDocument localReview
          == InventoryPlan.reviewBundleDocument published
          && InventoryPlan.reviewBundleScopes localReview
            == InventoryPlan.reviewBundleScopes published
      )
      (dieT "failed scheduled prune review differs from its published members")
    let document = InventoryPlan.reviewBundleDocument published
    reviewedScopes <-
      traverse
        ( either (dieT . T.pack . show) pure
            . ResourceWire.decodeScope
        )
        (Map.elems (InventoryPlan.reviewBundleScopes published))
    failedOwner <-
      either
        dieT
        pure
        (Resource.mkScopeId Resource.Standalone (pruneSourceOwner "prune" namespaceName runSource backupId))
    backupOwner <-
      either
        dieT
        pure
        (Resource.mkScopeId Resource.Standalone (pruneSourceOwner "receipt" namespaceName runSource backupId))
    failedScope <- case [ scope
                        | scope <- reviewedScopes
                        , ResourceInventory.scopeId scope == failedOwner
                        ] of
      [single] -> pure single
      _ -> dieT "published failed review lacks the exact scheduled prune scope"
    unless
      ( Map.lookup
          "scheduled.prune.backup.scope"
          (ResourceInventory.scopeOverrides failedScope)
          == Just (Resource.scopeIdText backupOwner)
      )
      (dieT "failed prune review names another accepted backup")
    backupScope <- case Map.lookup
      backupOwner
      (InventoryPlan.historyAccepted history) of
      Just (_, accepted) -> pure accepted
      _ -> dieT "partial prune backup is no longer accepted"
    backupRevision <- case Map.lookup
      backupOwner
      (InventoryPlan.historyAccepted history) of
      Just (revision, _) -> pure revision
      _ -> dieT "partial prune backup revision is unavailable"
    let failedFields = ResourceInventory.scopeOverrides failedScope
        required key =
          maybe
            (dieT ("failed prune lacks " <> key))
            pure
            (Map.lookup key failedFields)
    policyName <- required "scheduled.prune.policy.scope"
    policy <- case [ (owner, revision, scope)
                   | (owner, (revision, scope)) <-
                       Map.toAscList
                         (InventoryPlan.historyAccepted history)
                   , Resource.scopeIdText owner == policyName
                   ] of
      [single] -> pure single
      _ -> dieT "failed prune policy source is no longer uniquely accepted"
    let (policyOwner, policyRevision, policyScope) = policy
    -- ADR 26: the failed prune stays recoverable after unrelated changes
    -- (an application deploy); only its own scope and its run's receipt
    -- scope must be as its review left them.
    either
      dieT
      pure
      ( scheduledPruneRecoveryBasis
          (InventoryPlan.reviewBaseRevisions document)
          (InventoryPlan.reviewDesiredRevisions document)
          failedScope
          (InventoryStore.headAccepted (InventoryPlan.historyHead history))
      )
    -- The pin the recovery must match: a database's or an app database's
    -- scope revision, or a volume's claim incarnation and schedule spec as
    -- accepted now.
    policyPin <- case runSource of
      VolumePruneSource _ _ -> do
        claim <- required "scheduled.prune.policy.claim" >>= either dieT pure . Resource.mkResourceId
        schedule <- required "scheduled.prune.policy.schedule" >>= either dieT pure . Resource.mkResourceId
        incarnation <-
          maybe
            (dieT "the volume claim has no recorded incarnation")
            pure
            (Map.lookup claim (InventoryStore.headIncarnations (InventoryPlan.historyHead history)))
        spec <- case [ member ^. #spec
                     | bundle <- ResourceInventory.scopeBundles policyScope
                     , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                     , member ^. #identity == schedule
                     ] of
          [ResourceInventory.NativeObject digest] -> pure digest
          _ -> dieT "failed prune's volume schedule is no longer accepted"
        pure (ClaimSchedulePin claim incarnation schedule spec)
      _ -> do
        pinned <- required "scheduled.prune.policy.revision"
        unless
          (pinned == Resource.digestText (InventoryStore.revisionDigest policyRevision))
          (dieT "failed prune retention policy revision changed")
        pure (PolicyRevisionPin policyRevision)
    retentionText <- required "scheduled.prune.policy.retention"
    unless
      (retentionText == retentionPolicyText standardRetention)
      (dieT "failed prune was reviewed under another retention policy")
    failedJob <- case [ member
                      | bundle <- ResourceInventory.scopeBundles failedScope
                      , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                      , case member ^. #address of
                          Resource.Kubernetes _ "batch" kind (Just ns) _ ->
                            Resource.nameText kind == "job"
                              && Resource.nameText ns == namespaceName
                          _ -> False
                      ] of
      [single] -> pure single
      _ -> dieT "failed prune review lacks one exact Job"
    failedNative <- either dieT pure (kubernetesSpecsFromReview published)
    (failedBound, failedBytes) <- case Map.lookup
      (failedJob ^. #identity)
      failedNative of
      Just pair | fst pair == failedJob -> pure pair
      _ -> dieT "failed prune Job lacks exact published native evidence"
    context <-
      either
        dieT
        pure
        ( Resource.mkContextId
            (contextNameText (active ^. #contextName))
        )
    let config =
          KubernetesRuntimeConfig
            context
            (contextNameText (active ^. #contextName))
            (fmap (fmap (const ())) (guardKubernetesContext active))
        failedOps =
          mkKubernetesRuntimeOpsWithCacheKey
            config
            (\_ -> pure (Left "failed prune observation does not use a cache key"))
            (Map.singleton (failedJob ^. #identity) (failedBound, failedBytes))
    failedState <- kubernetesObserve failedOps (failedJob ^. #identity)
    failedUid <- case failedState of
      KubernetesFailed uid _ (Just owner) digest
        | owner == failedJob ^. #identity
            && digest == InventoryDigest.contentDigest failedBytes ->
            pure uid
      _ -> dieT "original scheduled prune Job is not the exact owned terminal failure"
    acceptedInventory <-
      either
        (dieT . T.pack . show)
        pure
        (ResourceInventory.composeSnapshot snapshot)
    (acceptedNative, _) <-
      InventoryStatus.loadAcceptedNative store history acceptedInventory
        >>= either dieT pure
    ingestionJob <- case [ member
                         | bundle <- ResourceInventory.scopeBundles backupScope
                         , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                         , case member ^. #address of
                             Resource.Kubernetes _ "batch" kind (Just ns) _ ->
                               Resource.nameText kind == "job"
                                 && Resource.nameText ns == namespaceName
                             _ -> False
                         ] of
      [single] -> pure single
      _ -> dieT "accepted scheduled receipt lacks one ingestion Job"
    backupNative <- case Map.lookup (ingestionJob ^. #identity) acceptedNative of
      Just pair
        | fst pair == ingestionJob ->
            pure
              (Map.singleton (ingestionJob ^. #identity) pair)
      _ -> dieT "accepted scheduled ingestion Job lacks private native evidence"
    let backupOps =
          mkKubernetesRuntimeOpsWithCacheKey
            config
            (\_ -> pure (Left "scheduled ingestion observation does not use a cache key"))
            backupNative
    backupState <- kubernetesObserve backupOps (ingestionJob ^. #identity)
    backupUid <- case ( backupState
                      , Map.lookup
                          (ingestionJob ^. #identity)
                          backupNative
                      ) of
      (KubernetesPresent uid _ (Just owner) digest, Just (_, bytes))
        | owner == ingestionJob ^. #identity
            && digest == InventoryDigest.contentDigest bytes ->
            pure uid
      _ -> dieT "accepted scheduled ingestion Job is absent or drifted"
    backend <- resolveStoreBackend mctx bucketArg
    let bucketAddress = storeObjectUrl backend ""
    objectAddress <- required "scheduled.prune.object"
    receiptAddress <- required "scheduled.prune.receipt"
    objectVersion <- required "scheduled.prune.object.version"
    receiptVersion <- required "scheduled.prune.receipt.version"
    objectKey <-
      maybe
        (dieT "failed object is outside the selected bucket")
        pure
        (T.stripPrefix bucketAddress objectAddress)
    receiptKey <-
      maybe
        (dieT "failed receipt is outside the selected bucket")
        pure
        (T.stripPrefix bucketAddress receiptAddress)
    let (keyPrefix, _) = T.breakOnEnd "/" objectKey
    provider <- withSystemTempDirectory "nagare-partial-prune-review" $ \scratch ->
      withScheduledObjectStore (contextNameText (active ^. #contextName)) backend $ \reader -> do
        versions <- listObjectVersions reader objectKey
        current <- listObjectEntries reader keyPrefix
        receiptStored <-
          readObjectToFile
            reader
            receiptAddress
            (Just receiptVersion)
            (scratch <> "/receipt.json")
        bytes <- case receiptStored of
          Left reason -> pure (Left reason)
          Right stored -> do
            content <- BS.readFile (scratch <> "/receipt.json")
            pure (Right (stored, content))
        pure $ do
          exactVersions <- versions
          listed <- current
          (stored, content) <- bytes
          -- EP-183 M2: a Job that failed before deleting anything, or after
          -- deleting only the archive, is finished by the same recovery Job.
          _ <- classifyStoppedPrune (objectKey, objectVersion) (receiptKey, receiptVersion) exactVersions
          let expectedLength =
                Map.lookup
                  "scheduled.backup.receipt.length"
                  (ResourceInventory.scopeOverrides backupScope)
              expectedDigest =
                Map.lookup
                  "scheduled.backup.receipt.digest"
                  (ResourceInventory.scopeOverrides backupScope)
          unless
            ( storedVersion stored == receiptVersion
                && expectedLength == Just (T.pack (show (storedLength stored)))
                && expectedDigest
                  == Just
                    ( Resource.digestText
                        (InventoryDigest.contentDigest content)
                    )
            )
            (Left "remaining receipt bytes changed")
          case [entry | entry <- listed, listedKey entry == receiptKey] of
            [entry] -> Right (listedModified entry)
            _ -> Left "partial prune receipt has no unique current listing"
    receiptTime <- either dieT pure provider >>= either dieT pure
    selected <-
      either
        dieT
        pure
        (recoverScheduledPruneCandidate backupScope failedScope receiptTime)
    unless
      ( scheduledPruneId selected == backupId
          && scheduledPruneObject selected == objectAddress
          && scheduledPruneReceipt selected == receiptAddress
      )
      (dieT "failed prune recovery changes the selected backup")
    let request =
          ScheduledPruneRequest
            { scheduledPruneFrom = runSource
            , scheduledPruneNamespace = namespaceName
            , scheduledPruneCandidate = selected
            , scheduledPruneBackupRevision = backupRevision
            , scheduledPruneBackupJobUid = backupUid
            , scheduledPrunePolicyScope = policyOwner
            , scheduledPrunePolicyPin = policyPin
            , scheduledPruneRetention = standardRetention
            , scheduledPruneBackend = backend
            , scheduledPruneSource =
                Resource.SourceLocation
                  (recoverCommand runSource)
                  backupId
            }
    (recoveryScope, recoveryNative) <-
      either
        (dieT . T.pack . show)
        pure
        ( compileScheduledPruneRecoveryScope
            request
            backupScope
            backupNative
            failedScope
            failedUid
            reviewDigest
        )
    case Map.lookup
      (ResourceInventory.scopeId recoveryScope)
      (ResourceInventory.snapshotScopes snapshot) of
      Just (_, prior)
        | prior /= recoveryScope ->
            dieT "remaining-receipt recovery ID already has another accepted intent"
      _ -> pure ()
    candidate <-
      either
        (dieT . T.pack . show)
        pure
        ( ResourceInventory.composeInventory
            snapshot
            (ResourceInventory.ReplaceScope recoveryScope NE.:| [])
        )
    Inventory.planInventoryCandidateWith
      ( inventoryPlanRegistryWithNative
          active
          workspace
          (Map.union recoveryNative backupNative)
      )
      active
      candidate
      output
    TIO.putStrLn "Saved exact remaining-receipt recovery review from the abandoned prune."
