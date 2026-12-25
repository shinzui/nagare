-- | Inventory / Execution. Executable-private CLI boundary.
module Nagare.Cli.Inventory.Execution
  ( inventoryCloseRegistry
  , inventoryExecutionRegistry
  , inventoryExecutionRegistryIn
  )
where

import Control.Exception (try)
import Control.Monad (forM, forM_)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map qualified as Map
import Data.Maybe (catMaybes, maybeToList)
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Cli.Inventory.Adapters
  ( acceptedAppDatabaseResources
  , acceptedTopicResources
  , inventoryAppDatabaseAdapter
  , inventoryArtifactAdapter
  , inventoryBrokerAdapter
  , inventoryCacheAdapter
  , inventoryCdnAdapter
  , inventoryControllerCollectionAdapter
  , inventoryHelmAdapter
  , inventoryHostAdapter
  , inventoryKubernetesExecutionAdapter
  , inventoryPulumiAdapterWithCollections
  , reviewBaseDnsResources
  )
import Nagare.Cli.Inventory.CdnHistory
import Nagare.Cli.Inventory.CdnPurge (cdnPurgeRuntime)
import Nagare.Cli.Inventory.CloudHistory
import Nagare.Cli.Inventory.Foundation
  ( inventoryFoundationAdapter
  )
import Nagare.Cli.Inventory.ImagePrune (imagePruneRuntime)
import Nagare.Cli.Inventory.PruneEvidence
  ( loadReviewedPruneSourceNative
  , verifyReviewedScheduledPruneProvider
  , verifyReviewedScheduledPruneRecovery
  )
import Nagare.Cli.Inventory.SourceEvidence
  ( loadReviewedBackupSourceNative
  , loadReviewedLiveRestoreSourceNative
  , loadReviewedMaintenanceSourceNative
  , loadReviewedScheduledIngestSourceNative
  , loadReviewedVolumeSourceNative
  )
import Nagare.Cli.Inventory.VmPower (vmPowerRuntime)
import Nagare.Cli.Platform.InfrastructureReview
  ( prepareDeployerArtifactMutation
  , prepareInfraMutationWithPulumi
  , prepareVmPowerMutation
  )
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.CsiReads (withDiskProofs)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.PlatformStatus (gatherPlatformStatus)
import Nagare.Cli.Runtime.Target
  ( activeTarget
  , resolvePlatformWorkspace
  )
import Nagare.Cluster.Kubeconfig (kubeconfigPath)
import Nagare.Dsl.Prelude
import Nagare.Inventory.AccessRuntime (EnTransport, accessReviewAdapter, kubectlTransport)
import Nagare.Inventory.Adapter qualified as InventoryAdapter
import Nagare.Inventory.Adapters.AppDatabase (appDatabaseMembersFromDeclarations)
import Nagare.Inventory.Adapters.Broker
  ( topicSpecsFromDeclarations
  )
import Nagare.Inventory.Adapters.Cache
  ( cacheSpecsFromDeclarations
  )
import Nagare.Inventory.Adapters.Cdn (dnsSpecsFromDeclarations)
import Nagare.Inventory.Adapters.Cloudflare
  ( cloudflareBindingsFromDeclarations
  )
import Nagare.Inventory.Adapters.Host
  ( HostActivationPlan
      ( hostPlanAgeKeyDigest
      , hostPlanAttribute
      , hostPlanConfigurationDigest
      , hostPlanContext
      , hostPlanDestination
      , hostPlanLockDigest
      )
  , HostAdapterOps (hostInspectActivation)
  )
import Nagare.Inventory.Adapters.HostRuntime
  ( HostRuntimeConfig
      ( HostRuntimeConfig
      , runtimeHostAccepted
      , runtimeHostAgeKeyDigest
      , runtimeHostAttribute
      , runtimeHostConfigurationDigest
      , runtimeHostContext
      , runtimeHostDestination
      , runtimeHostEnvironment
      , runtimeHostExecutable
      , runtimeHostInstanceName
      , runtimeHostLockDigest
      , runtimeHostProject
      , runtimeHostZone
      )
  , mkHostRuntimeOps
  )
import Nagare.Inventory.Adapters.KubernetesApplication (kubernetesOverlapAddress, kubernetesReadinessAwait)
import Nagare.Inventory.Adapters.KubernetesMigration (kubernetesMigrationAdapter)
import Nagare.Inventory.Adapters.KubernetesRuntime
  ( KubernetesRuntimeConfig (KubernetesRuntimeConfig)
  )
import Nagare.Inventory.Artifact qualified as InventoryArtifact
import Nagare.Inventory.Backup (manualBackupSourceProof)
import Nagare.Inventory.Bootstrap
  ( bootstrapScopeVectorDigest
  , verifyBootstrapStampPayload
  )
import Nagare.Inventory.BootstrapRegistryRecovery
  ( mkBootstrapRegistryRecovery
  )
import Nagare.Inventory.BootstrapRegistryTransport
  ( runRegistryUnitTransport
  )
import Nagare.Inventory.Cloud qualified as InventoryCloud
import Nagare.Inventory.Collection.Adapter (controllerCollectionIdentity)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.Execute qualified as InventoryExecute
import Nagare.Inventory.Foundation (FoundationTargetUse (..))
import Nagare.Inventory.HelmReview (helmSpecsFromReview)
import Nagare.Inventory.Host qualified as InventoryHost
import Nagare.Inventory.KubernetesReview
  ( kubernetesSpecsFromReview
  )
import Nagare.Inventory.LiveRestoreAdapter (liveRestoreRuntime)
import Nagare.Inventory.LiveRestoreFence
  ( registerLiveRestoreFence
  , selectedLiveRestoreProofs
  )
import Nagare.Inventory.MaintenanceAdapter (maintenanceAdapter)
import Nagare.Inventory.MaintenanceFence
  ( registerMaintenanceFence
  , selectedMaintenanceProofs
  )
import Nagare.Inventory.Plan qualified as InventoryPlan
import Nagare.Inventory.Prune (manualPruneSourceProof)
import Nagare.Inventory.Restore (manualRestoreTargetProof)
import Nagare.Inventory.ScheduledIngest
  ( scheduledIngestSourceProof
  )
import Nagare.Inventory.Status qualified as InventoryStatus
import Nagare.Inventory.Store qualified as InventoryStore
import Nagare.Inventory.VmPower (vmPowerOnly)
import Nagare.Platform.Status (guardPlatformMutation, guardTransitionMutation, identityFromPayload)
import Nagare.Platform.Transition (platformReviewExpectation)
import Nagare.Platform.Workspace
  ( PlatformWorkspace
  , readPayloadManifest
  , renderWorkspaceError
  )
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Types qualified as Resource
import Nagare.Resource.Wire qualified as ResourceWire
import Nagare.Target
  ( ActiveTarget
  , Mode (Cloud, Local)
  , contextNameText
  )
import System.Directory (doesFileExist)
import System.Environment (setEnv)
import System.Exit (ExitCode)
import System.FilePath ((</>))

-- | The registry that settles a stopped transaction. A stage planned by another payload can only be
-- settled by this one: resume stays refused, and close writes to no provider (F139).
inventoryCloseRegistry :: Maybe String -> InventoryPlan.ReviewInventory -> InventoryPlan.ReviewBundle -> IO (InventoryExecute.CloseScope, InventoryAdapter.AdapterRegistry)
inventoryCloseRegistry mctx inventory bundle = do
  let identity = InventoryPlan.reviewPayloadIdentity (InventoryPlan.reviewBundleDocument bundle)
  across <-
    if payloadBound identity
      then do
        active <- activeTarget mctx
        (paths, _) <- resolvePlatformWorkspace (active ^. #contextName)
        manifest <- readPayloadManifest paths >>= either (dieT . renderWorkspaceError) pure
        pure (maybe False ((/= manifest ^. #payloadId) . fst) (platformReviewExpectation manifest identity))
      else pure False
  if across
    then (InventoryExecute.ClosesAcrossPayloads,) <$> inventoryExecutionRegistryWith SettlesOnly Nothing mctx inventory bundle
    else (InventoryExecute.ClosesOwnPayload,) <$> inventoryExecutionRegistry mctx inventory bundle

inventoryExecutionRegistry :: Maybe String -> InventoryPlan.ReviewInventory -> InventoryPlan.ReviewBundle -> IO InventoryAdapter.AdapterRegistry
inventoryExecutionRegistry = inventoryExecutionRegistryIn Nothing

-- | The registry inside a command's en session (EP-214): @inventory apply@ and
-- @inventory resume@ pass theirs, so every access phase shares one forward and
-- one guard. Without one, each access call opens its own forward.
inventoryExecutionRegistryIn :: Maybe EnTransport -> Maybe String -> InventoryPlan.ReviewInventory -> InventoryPlan.ReviewBundle -> IO InventoryAdapter.AdapterRegistry
inventoryExecutionRegistryIn = inventoryExecutionRegistryWith RunsReviewedPayload

data PayloadBinding = RunsReviewedPayload | SettlesOnly
  deriving stock (Eq)

-- | Reviews whose payload identity names the platform payload that planned them: bootstrap stages,
-- release transitions and context move steps (EP-243).
payloadBound :: Text -> Bool
payloadBound identity = any (`T.isPrefixOf` identity) ["nagare-bootstrap:", "nagare-transition:", "nagare-move:"]

inventoryExecutionRegistryWith :: PayloadBinding -> Maybe EnTransport -> Maybe String -> InventoryPlan.ReviewInventory -> InventoryPlan.ReviewBundle -> IO InventoryAdapter.AdapterRegistry
inventoryExecutionRegistryWith _ session mctx inventory bundle
  | not (null operations)
  , all ((== ResourceInventory.AccessExecutor) . InventoryAdapter.plannedExecutor) operations = do
      active <- activeTarget mctx
      selected <- kubeconfigPath (active ^. #contextName)
      exists <- doesFileExist selected
      unless exists (dieT "reviewed access requires the selected context kubeconfig")
      setEnv "KUBECONFIG" selected
      adapter <-
        accessReviewAdapter
          inventory
          (InventoryPlan.reviewContextBinding (InventoryPlan.reviewBundleDocument bundle))
          (contextEn session active)
          bundle
          >>= either dieT pure
      either dieT pure (InventoryAdapter.mkAdapterRegistry [adapter])
  where
    operations =
      map
        InventoryPlan.reviewPlannedOperation
        (InventoryPlan.reviewAdapterOperations (InventoryPlan.reviewBundleDocument bundle))
inventoryExecutionRegistryWith binding session mctx inventory bundle = do
  let store = inventory ^. #executionStore
  scopes <- traverse (either (dieT . T.pack . show) pure . ResourceWire.decodeScope) (Map.elems (InventoryPlan.reviewBundleScopes bundle))
  let document = InventoryPlan.reviewBundleDocument bundle
      operations =
        map
          InventoryPlan.reviewPlannedOperation
          (InventoryPlan.reviewAdapterOperations document)
      selected executor =
        Set.fromList
          [ resource
          | operation <- operations
          , InventoryAdapter.plannedExecutor operation == executor
          , resource <- NE.toList (InventoryAdapter.plannedResources operation)
          ]
      declarations = [declaration | scopeDeclaration <- scopes, resourceBundle <- ResourceInventory.scopeBundles scopeDeclaration, declaration <- ResourceInventory.declarations resourceBundle]
  let reviewIdentity = InventoryPlan.reviewPayloadIdentity document
      transitionReview = "nagare-transition:" `T.isPrefixOf` reviewIdentity
      releaseGuard
        | binding == SettlesOnly = const (Right ())
        | transitionReview = guardTransitionMutation
        | otherwise = guardPlatformMutation
  when (binding == RunsReviewedPayload && payloadBound reviewIdentity) $ do
    active <- activeTarget mctx
    (paths, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
    manifest <- readPayloadManifest paths >>= either (dieT . renderWorkspaceError) pure
    (reviewedPayloadId, expectedPin) <- maybe (dieT "reviewed platform stage has an invalid payload identity") pure (platformReviewExpectation manifest reviewIdentity)
    unless
      ( not (T.null reviewedPayloadId)
          && reviewedPayloadId == manifest ^. #payloadId
          && manifest ^. #payloadId == workspace ^. #payloadId
          && manifest ^. #platformVersion == workspace ^. #platformVersion
          && active ^. #profile . #platformVersion == Just expectedPin
      )
      (dieT "reviewed platform stage requires the payload that planned it and the context pin it expects")
    -- The release guard holds for every stage, local or cloud, whatever executors it selects.
    (_, status) <- gatherPlatformStatus mctx
    either dieT pure (releaseGuard status)
  cloudHistory <-
    if Set.null (selected ResourceInventory.PulumiExecutor)
      && not (any ((\owner -> Resource.scopeKind owner == Resource.Platform && Resource.nameText (Resource.scopeName owner) == "cloud") . InventoryPlan.retentionOwner) (Map.elems (InventoryPlan.reviewRetentions document)))
      then pure (CloudHistory [] Map.empty [] Map.empty)
      else do
        currentHead <- InventoryStore.readHead store >>= either (dieT . T.pack . show) pure >>= maybe (dieT "inventory head missing") pure
        let requested =
              Map.map
                (\proof -> (InventoryPlan.retentionOwner proof, InventoryPlan.retentionRevision proof))
                (Map.union (InventoryPlan.reviewRetentions document) (InventoryPlan.reviewCollections document))
            collecting = Set.intersection (Map.keysSet (InventoryPlan.reviewCollections document)) (selected ResourceInventory.PulumiExecutor)
        loadCloudHistory store currentHead scopes requested collecting
  let cloudDeclarations =
        Map.elems
          ( Map.union
              (Map.fromList [(ResourceInventory.declarationId member, member) | member <- declarations])
              (Map.map ResourceInventory.Managed (cloudHistoricalMembers cloudHistory))
          )
      pulumiScopes = scopes <> cloudHistoricalScopes cloudHistory
  allRegistrations <- either dieT pure (InventoryCloud.registrationsFromDeclarations cloudDeclarations)
  -- A cloud scope retirement has no operations, yet admission must reverify
  -- every retained cloud member through the Pulumi observer (F40).
  let cloudRetained =
        Map.keysSet
          ( Map.filter
              ((\owner -> Resource.scopeKind owner == Resource.Platform && Resource.nameText (Resource.scopeName owner) == "cloud") . InventoryPlan.retentionOwner)
              (InventoryPlan.reviewRetentions document)
          )
      registrations =
        filter
          ( \registration ->
              Set.member
                (InventoryCloud.registrationResource registration)
                (selected ResourceInventory.PulumiExecutor `Set.union` cloudRetained)
          )
          allRegistrations
  allArtifactSpecs <- either dieT pure (InventoryArtifact.artifactExecutionSpecsFromDeclarations declarations)
  let artifactSpecs = Map.restrictKeys allArtifactSpecs (selected ResourceInventory.ArtifactExecutor)
  cacheSpecs <- either dieT pure (cacheSpecsFromDeclarations declarations)
  allTopicSpecs <- either dieT pure (topicSpecsFromDeclarations declarations)
  let topicSpecs = Map.restrictKeys allTopicSpecs (selected ResourceInventory.BrokerExecutor)
  -- EP-202: an app database's server lives in another, accepted scope.
  -- Resolve its members against accepted history, preferring the review's own.
  appDatabaseHistory <-
    if Set.null (selected ResourceInventory.AppDatabaseExecutor)
      then pure Nothing
      else Just <$> (InventoryPlan.reviewInventoryHistory inventory >>= either (dieT . T.pack . show) pure)
  appDatabaseMembers <- case appDatabaseHistory of
    Nothing -> pure Map.empty
    Just accepted -> do
      let byId = Map.fromList . map (\declaration -> (ResourceInventory.declarationId declaration, declaration))
          universe = Map.elems (Map.union (byId declarations) (byId (InventoryPlan.historyDeclarations accepted)))
      members <- either dieT pure (appDatabaseMembersFromDeclarations universe)
      pure (Map.restrictKeys members (selected ResourceInventory.AppDatabaseExecutor))
  historicalCdn <- reviewedHistoricalCdn store bundle
  -- A Google CDN host record depends on the platform BackendService, which lives
  -- in the accepted cloud scope rather than the reviewed workload scope. Resolve
  -- dependencies against accepted history, preferring the review's own members (F45).
  dnsUniverse <-
    if any isDnsRecord declarations
      then do
        accepted <- InventoryPlan.reviewInventoryHistory inventory >>= either (dieT . T.pack . show) pure
        let byId = Map.fromList . map (\declaration -> (ResourceInventory.declarationId declaration, declaration))
        pure (Map.elems (Map.union (byId declarations) (byId (InventoryPlan.historyDeclarations accepted))))
      else pure declarations
  allDnsSpecs <- either dieT pure (dnsSpecsFromDeclarations dnsUniverse)
  let dnsSpecs = Map.restrictKeys (Map.union allDnsSpecs (historicalDnsBindings historicalCdn)) (Set.union (selected ResourceInventory.CdnExecutor) (Map.keysSet historicalCdn))
  cdnDeclarations <-
    either
      (dieT . T.pack . show)
      pure
      ( ResourceInventory.composedDeclarations
          (Map.fromList [(ResourceInventory.scopeId scope, scope) | scope <- scopes])
      )
  allCloudflareSpecs <- either dieT pure (cloudflareBindingsFromDeclarations cdnDeclarations)
  let cloudflareSpecs = Map.restrictKeys (Map.union allCloudflareSpecs (historicalCloudflareBindings historicalCdn)) (Set.union (selected ResourceInventory.CdnExecutor) (Map.keysSet historicalCdn))
  hostInputs <-
    if Set.null (selected ResourceInventory.HostExecutor)
      then pure Nothing
      else either dieT pure (InventoryHost.hostExecutionInputsFromScopes scopes)
  reviewedKubernetesSpecs <- either dieT pure (kubernetesSpecsFromReview bundle)
  let stampOwner = either (error . T.unpack) (\scope -> scope) (Resource.mkScopeId Resource.Platform "bootstrap-stamp")
      stampId =
        Resource.mintResourceId
          stampOwner
          (either (error . T.unpack) (\key -> key) (Resource.mkLogicalKey "bootstrap"))
          (either (error . T.unpack) (\name -> name) (Resource.mkName "version"))
  -- A review that writes the marker must carry the selected payload and scope vector; one that only
  -- verifies the unchanged marker (a context move's commit dropping its edges to retired cloud
  -- members) writes no claim, and the verify still requires its accepted bytes (EP-246).
  let stampWritten =
        or
          [ InventoryAdapter.plannedAction planned `elem` [InventoryAdapter.CreateResource, InventoryAdapter.UpdateResource]
          | entry <- InventoryPlan.reviewOperations document
          , let planned = InventoryPlan.reviewPlannedOperation entry
          , stampId `elem` NE.toList (InventoryAdapter.plannedResources planned)
          ]
  forM_ (if binding == RunsReviewedPayload && stampWritten then Map.lookup stampId reviewedKubernetesSpecs else Nothing) $ \(_, markerBytes) -> do
    active <- activeTarget mctx
    (paths, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
    manifest <- readPayloadManifest paths >>= either (dieT . renderWorkspaceError) pure
    unless
      ( manifest ^. #payloadId == workspace ^. #payloadId
          && manifest ^. #platformVersion == workspace ^. #platformVersion
          && active ^. #profile . #platformVersion == Just (maybe (manifest ^. #platformVersion) snd (platformReviewExpectation manifest (InventoryPlan.reviewPayloadIdentity document)))
      )
      (dieT "reviewed bootstrap marker requires the selected payload and the context pin its review expects")
    let vectorDigest = bootstrapScopeVectorDigest (InventoryPlan.reviewDesiredRevisions document)
    either
      dieT
      pure
      ( verifyBootstrapStampPayload
          (manifest ^. #payloadId)
          vectorDigest
          (identityFromPayload manifest)
          markerBytes
      )
  helmSpecs <- either dieT pure (helmSpecsFromReview bundle)
  sourceProofs <- forM scopes $ \scopeDeclaration -> do
    backupProof <- either dieT pure (manualBackupSourceProof scopeDeclaration)
    restoreProof <- either dieT pure (manualRestoreTargetProof scopeDeclaration)
    pruneProof <- either dieT pure (manualPruneSourceProof scopeDeclaration)
    scheduledProof <- either dieT pure (scheduledIngestSourceProof scopeDeclaration)
    let jobIds =
          [ member ^. #identity
          | resourceBundle <- ResourceInventory.scopeBundles scopeDeclaration
          , ResourceInventory.Managed member <- ResourceInventory.declarations resourceBundle
          , case member ^. #address of
              Resource.Kubernetes _ "batch" kind _ _ -> Resource.nameText kind == "job"
              _ -> False
          ]
        selectedJob =
          any
            ( \operation ->
                InventoryAdapter.plannedAction operation
                  `elem` [InventoryAdapter.CreateResource, InventoryAdapter.RunDeclaredOperation]
                  && any (`elem` jobIds) (NE.toList (InventoryAdapter.plannedResources operation))
            )
            operations
    pure
      ( if selectedJob
          then
            ( catMaybes [backupProof, restoreProof]
            , maybe [] (: []) pruneProof
            , maybe [] (: []) scheduledProof
            )
          else ([], [], [])
      )
  let backupProofs = concatMap (\(selected, _, _) -> selected) sourceProofs
      pruneProofs = concatMap (\(_, selected, _) -> selected) sourceProofs
      scheduledProofs = concatMap (\(_, _, selected) -> selected) sourceProofs
  maintenanceProofs <- either dieT pure (selectedMaintenanceProofs scopes operations)
  liveRestoreProofs <- either dieT pure (selectedLiveRestoreProofs scopes operations)
  backupSourceNative <-
    loadReviewedBackupSourceNative
      store
      document
      backupProofs
  volumeSourceNative <-
    loadReviewedVolumeSourceNative
      store
      document
      reviewedKubernetesSpecs
  pruneSourceNative <- loadReviewedPruneSourceNative store document pruneProofs
  scheduledSourceNative <- loadReviewedScheduledIngestSourceNative store document scheduledProofs
  (maintenanceSourceNative, maintenanceAcceptedNative) <-
    loadReviewedMaintenanceSourceNative store document maintenanceProofs
  (liveRestoreSourceNative, liveRestoreAcceptedNative) <-
    loadReviewedLiveRestoreSourceNative store document liveRestoreProofs
  let sourceNative =
        Map.unions
          [ backupSourceNative
          , volumeSourceNative
          , pruneSourceNative
          , scheduledSourceNative
          , maintenanceSourceNative
          , liveRestoreSourceNative
          ]
  unless
    ( Map.size sourceNative
        == Map.size backupSourceNative
          + Map.size volumeSourceNative
          + Map.size pruneSourceNative
          + Map.size scheduledSourceNative
          + Map.size maintenanceSourceNative
          + Map.size liveRestoreSourceNative
    )
    (dieT "manual data source native evidence overlaps")
  unless
    ( all
        ( \(resource, member) ->
            maybe True (== member) (Map.lookup resource sourceNative)
        )
        (Map.toAscList reviewedKubernetesSpecs)
    )
    (dieT "manual data source native evidence differs from the saved review")
  -- Host and artifact members are retained as history only. They have no
  -- stored native bytes; the accepted-manifest observer reverifies them (F40).
  retainedHistory <-
    if Map.null (InventoryPlan.reviewRetentions document)
      then pure Nothing
      else Just <$> (InventoryPlan.reviewInventoryHistory inventory >>= either (dieT . T.pack . show) pure)
  let historicalExecutors =
        Map.fromList
          [ (resource ^. #identity, resource ^. #executor)
          | history <- maybeToList retainedHistory
          , ResourceInventory.Managed resource <- InventoryPlan.historyDeclarations history
          ]
      retainedOnlyOf executor =
        Set.filter
          ((== Just executor) . (`Map.lookup` historicalExecutors))
          (Map.keysSet (InventoryPlan.reviewRetentions document))
      retainedHosts = retainedOnlyOf ResourceInventory.HostExecutor
      retainedArtifacts = retainedOnlyOf ResourceInventory.ArtifactExecutor
      -- A revoked grant is a tuple in En, reread at admission through its accepted binding.
      retainedAccess = retainedOnlyOf ResourceInventory.AccessExecutor
      manifestObserver executor retained = case retainedHistory of
        Just history | not (Set.null retained) -> Inventory.manifestAdapterFor history executor
        _ -> Inventory.executionBlockedAdapterFor executor
  let retiredIds =
        ( Map.keysSet (InventoryPlan.reviewRetentions document)
            `Set.union` Map.keysSet (InventoryPlan.reviewCollections document)
        )
          `Set.difference` Map.keysSet historicalCdn
          `Set.difference` Map.keysSet (cloudHistoricalMembers cloudHistory)
          `Set.difference` Set.unions [retainedHosts, retainedArtifacts, retainedAccess]
      binding = InventoryPlan.reviewContextBinding document
      activeExecutors =
        Set.fromList
          [InventoryAdapter.plannedExecutor operation | operation <- operations]
      selectedInfra =
        not (Set.null cloudRetained)
          || any
            (`Set.member` activeExecutors)
            [ ResourceInventory.PulumiExecutor
            , ResourceInventory.ArtifactExecutor
            , ResourceInventory.HostExecutor
            ]
  (retiringKubernetesSpecs, retiringHelmSpecs) <-
    if Set.null retiredIds
      then pure (Map.empty, Map.empty)
      else do
        history <- InventoryPlan.reviewInventoryHistory inventory >>= either (dieT . T.pack . show) pure
        acceptedSnapshot <-
          either
            (dieT . T.pack . show)
            pure
            ( ResourceInventory.mkScopeSnapshot
                binding
                ( Map.map
                    (\(revision, scope) -> (InventoryStore.revisionGeneration revision, scope))
                    (InventoryPlan.historyAccepted history)
                )
                (InventoryPlan.historyReservations history)
            )
        acceptedInventory <-
          either
            (dieT . T.pack . show)
            pure
            (ResourceInventory.composeSnapshot acceptedSnapshot)
        (native, helmNative) <-
          InventoryStatus.loadAcceptedNativeSelected retiredIds store history acceptedInventory
            >>= either dieT pure
        let selectedKubernetes = Map.filterWithKey (\resource _ -> Set.member resource retiredIds) native
            selectedHelm = Map.filterWithKey (\resource _ -> Set.member resource retiredIds) helmNative
        unless
          (Set.union (Map.keysSet selectedKubernetes) (Map.keysSet selectedHelm) == retiredIds)
          (dieT "retirement review lacks accepted immutable native evidence")
        pure (selectedKubernetes, selectedHelm)
  kubernetesSpecs <-
    InventoryStatus.kubernetesMembersForReview store bundle (Map.union retiringKubernetesSpecs sourceNative)
      >>= either dieT pure
  let allHelmSpecs =
        Map.restrictKeys
          (Map.union helmSpecs retiringHelmSpecs)
          (selected ResourceInventory.HelmExecutor `Set.union` Map.keysSet retiringHelmSpecs)
  if null registrations && Set.null retainedHosts && Set.null retainedArtifacts && Set.null retainedAccess && Set.null (selected ResourceInventory.CloudFoundationExecutor) && Set.null (selected ResourceInventory.AccessExecutor) && Map.null artifactSpecs && isNothing hostInputs && Map.null kubernetesSpecs && Map.null cacheSpecs && Map.null topicSpecs && Map.null appDatabaseMembers && Map.null dnsSpecs && Map.null cloudflareSpecs && Map.null allHelmSpecs
    then either dieT pure (InventoryAdapter.mkAdapterRegistry (map Inventory.executionBlockedAdapterFor [ResourceInventory.KubernetesExecutor, ResourceInventory.PulumiExecutor, ResourceInventory.CloudFoundationExecutor, ResourceInventory.HostExecutor, ResourceInventory.ArtifactExecutor, ResourceInventory.CacheExecutor, ResourceInventory.BrokerExecutor, ResourceInventory.HelmExecutor, ResourceInventory.CdnExecutor, ResourceInventory.AccessExecutor, ResourceInventory.AppDatabaseExecutor]))
    else do
      let needsWorkspace =
            selectedInfra
              || not (Set.null (selected ResourceInventory.CloudFoundationExecutor))
              || not (Map.null cacheSpecs && Map.null dnsSpecs && Map.null cloudflareSpecs && Map.null allHelmSpecs)
      (active, workspace) <-
        if not selectedInfra
          then do
            active <- activeTarget mctx
            workspace <-
              if not needsWorkspace
                then pure Nothing
                else
                  Just . snd <$> resolvePlatformWorkspace (active ^. #contextName)
            pure (active, workspace)
          else do
            active <- activeTarget mctx
            if null registrations && active ^. #profile . #mode == Local
              then do
                (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
                pure (active, Just workspace)
              else do
                (prepared, workspace) <-
                  if vmPowerOnly scopes operations
                    && Map.null (InventoryPlan.reviewRetentions document)
                    && Map.null (InventoryPlan.reviewCollections document)
                    && Map.null (InventoryPlan.reviewMigrations document)
                    then prepareVmPowerMutation mctx
                    else
                      if isJust (active ^. #profile . #deployer)
                        && null registrations
                        && Set.null cloudRetained
                        && not (Set.member ResourceInventory.HostExecutor activeExecutors)
                        then prepareDeployerArtifactMutation releaseGuard mctx
                        else
                          prepareInfraMutationWithPulumi
                            releaseGuard
                            (not (null registrations))
                            mctx
                pure (prepared, Just workspace)
      let withWorkspace :: (PlatformWorkspace -> IO a) -> IO a
          withWorkspace action = maybe (dieT "selected executor requires a platform workspace") action workspace
      when
        ( not (Set.null (selected ResourceInventory.AccessExecutor))
            || not (Set.null retainedAccess)
            || ( active ^. #profile . #mode == Local
                   && (not (Map.null kubernetesSpecs) || not (Map.null allHelmSpecs))
               )
        )
        $ do
          selectedKubeconfig <- kubeconfigPath (active ^. #contextName)
          exists <- doesFileExist selectedKubeconfig
          unless exists (dieT "reviewed local context kubeconfig is missing")
          setEnv "KUBECONFIG" selectedKubeconfig
      pulumiBase <-
        if null registrations
          then pure (Inventory.executionBlockedAdapterFor ResourceInventory.PulumiExecutor)
          else withWorkspace (\root -> inventoryPulumiAdapterWithCollections (cloudOmittedUrns cloudHistory) (cloudCollectingPhysical cloudHistory) active root binding pulumiScopes allRegistrations)
      pulumiPower <- vmPowerRuntime (pure store) active scopes pulumiBase
      pulumi <- maybe (pure pulumiPower) (\root -> imagePruneRuntime (pure store) active root scopes pulumiPower) workspace
      foundation <-
        if Set.null (selected ResourceInventory.CloudFoundationExecutor)
          then pure (Inventory.executionBlockedAdapterFor ResourceInventory.CloudFoundationExecutor)
          else
            withWorkspace
              ( \root ->
                  inventoryFoundationAdapter
                    ExecuteReviewed
                    active
                    root
                    binding
                    declarations
                    scopes
                    (selected ResourceInventory.CloudFoundationExecutor)
              )
      artifact <-
        if Map.null artifactSpecs
          then pure (manifestObserver ResourceInventory.ArtifactExecutor retainedArtifacts)
          else withWorkspace (\root -> inventoryArtifactAdapter active root artifactSpecs)
      host <-
        maybe
          (pure (manifestObserver ResourceInventory.HostExecutor retainedHosts))
          (\inputs -> withWorkspace (\root -> inventoryHostAdapter active root False scopes inputs))
          hostInputs
      (cache, cacheKey) <-
        if Map.null cacheSpecs
          then
            pure
              ( Inventory.executionBlockedAdapterFor ResourceInventory.CacheExecutor
              , \_ -> pure (Left "cache output resolver is not installed")
              )
          else withWorkspace (\root -> inventoryCacheAdapter active root binding cacheSpecs)
      acceptedTopics <-
        if Map.null topicSpecs
          then pure Map.empty
          else do
            history <- InventoryPlan.reviewInventoryHistory inventory >>= either (dieT . T.pack . show) pure
            pure (acceptedTopicResources history)
      broker <- inventoryBrokerAdapter active binding topicSpecs acceptedTopics
      appDatabase <-
        inventoryAppDatabaseAdapter
          active
          binding
          scopes
          appDatabaseMembers
          (maybe Map.empty acceptedAppDatabaseResources appDatabaseHistory)
          (maybe Map.empty (InventoryStore.headIncarnations . InventoryPlan.historyHead) appDatabaseHistory)
      acceptedDns <-
        if Map.null dnsSpecs && Map.null cloudflareSpecs
          then pure Map.empty
          else do
            Map.union historicalCdn <$> reviewBaseDnsResources store bundle
      dnsBase <-
        if Map.null dnsSpecs && Map.null cloudflareSpecs
          then pure (Inventory.executionBlockedAdapterFor ResourceInventory.CdnExecutor)
          else withWorkspace (\root -> inventoryCdnAdapter active root binding dnsSpecs cloudflareSpecs acceptedDns)
      dns <-
        if Map.null dnsSpecs && Map.null cloudflareSpecs
          then pure dnsBase
          else cdnPurgeRuntime store scopes acceptedDns dnsBase
      let kubernetesOperations =
            [ op
            | op <- InventoryPlan.reviewAdapterOperations (InventoryPlan.reviewBundleDocument bundle)
            , InventoryAdapter.plannedExecutor (InventoryPlan.reviewPlannedOperation op) == ResourceInventory.KubernetesExecutor
            ]
          controllerCollection = any ((== controllerCollectionIdentity) . InventoryPlan.reviewAdapterIdentity) kubernetesOperations
      when
        (controllerCollection && any ((/= controllerCollectionIdentity) . InventoryPlan.reviewAdapterIdentity) kubernetesOperations)
        (dieT "controller collection cannot mix ordinary Kubernetes effects")
      kubernetesNative <-
        if controllerCollection
          then inventoryControllerCollectionAdapter active binding kubernetesSpecs
          else
            inventoryKubernetesExecutionAdapter
              active
              binding
              cacheKey
              kubernetesSpecs
              [InventoryPlan.reviewPlannedOperation validation | validation <- InventoryPlan.reviewValidations (InventoryPlan.reviewBundleDocument bundle), InventoryAdapter.plannedExecutor (InventoryPlan.reviewPlannedOperation validation) == ResourceInventory.KubernetesExecutor]
              >>= withDiskProofs active (pure store) kubernetesSpecs
      let kubernetesBase =
            kubernetesNative
              { InventoryAdapter.adapterPreflight = \operation prepared -> do
                  native <- InventoryAdapter.adapterPreflight kubernetesNative operation prepared
                  case native of
                    Left reason -> pure (Left reason)
                    Right () ->
                      if InventoryAdapter.plannedAction operation /= InventoryAdapter.CreateResource
                        then pure (Right ())
                        else do
                          -- Eligibility belongs to a new effect, including an
                          -- adapter-proved retry. Recovering a historical effect
                          -- must not require its original provider listing.
                          checked <- try $ do
                            let jobs = Set.fromList (NE.toList (InventoryAdapter.plannedResources operation))
                            verifyReviewedScheduledPruneRecovery mctx scopes jobs
                            verifyReviewedScheduledPruneProvider mctx scopes jobs
                          pure $ case (checked :: Either ExitCode ()) of
                            Left _ -> Left "reviewed prune eligibility changed; no new Job was submitted"
                            Right () -> Right ()
              }
      helm <-
        if Map.null allHelmSpecs
          then pure (Inventory.executionBlockedAdapterFor ResourceInventory.HelmExecutor)
          else withWorkspace (\root -> inventoryHelmAdapter active root binding allHelmSpecs)
      context <-
        either
          dieT
          pure
          ( Resource.mkContextId
              (contextNameText (active ^. #contextName))
          )
      access <-
        accessReviewAdapter
          inventory
          binding
          (contextEn session active)
          bundle
          >>= either dieT pure
      let runtime =
            KubernetesRuntimeConfig
              context
              (contextNameText (active ^. #contextName))
              (fmap (fmap (const ())) (guardKubernetesContext active))
          (kubernetesRestore, restoreRecovery, verifyRecovery) =
            liveRestoreRuntime
              runtime
              scopes
              (Map.union liveRestoreAcceptedNative kubernetesSpecs)
              ( maintenanceAdapter
                  runtime
                  scopes
                  (Map.union maintenanceAcceptedNative kubernetesSpecs)
                  kubernetesBase
              )
          -- Reviewed migration stages execute only from their saved bundle.
          kubernetes = kubernetesMigrationAdapter runtime Nothing kubernetesRestore
          adapters = [pulumi, foundation, artifact, host, kubernetes, cache, broker, helm, dns, access, appDatabase]
      -- EP-228 M2: independent stateless Kubernetes updates await readiness
      -- together; a controller collection runs alone.
      registry <-
        either
          dieT
          pure
          ( InventoryAdapter.mkAdapterRegistry adapters
              >>= (if controllerCollection then Right else InventoryAdapter.withOverlapCapability ResourceInventory.KubernetesExecutor (kubernetesOverlapAddress kubernetesSpecs))
              >>= InventoryAdapter.withReadinessAwait ResourceInventory.KubernetesExecutor (kubernetesReadinessAwait runtime kubernetesSpecs)
          )
      withMaintenance <-
        either
          dieT
          pure
          ( registerMaintenanceFence
              runtime
              binding
              (InventoryPlan.reviewDesiredRevisions document)
              scopes
              declarations
              maintenanceAcceptedNative
              registry
          )
      withLiveRestore <-
        either
          dieT
          pure
          ( registerLiveRestoreFence
              runtime
              binding
              (InventoryPlan.reviewDesiredRevisions document)
              scopes
              declarations
              liveRestoreAcceptedNative
              restoreRecovery
              verifyRecovery
              withMaintenance
          )
      if active ^. #profile . #mode == Cloud
        && "nagare-bootstrap:" `T.isPrefixOf` InventoryPlan.reviewPayloadIdentity document
        then
          either
            dieT
            pure
            ( InventoryAdapter.withAdapterRecovery
                withLiveRestore
                (bootstrapRegistryRecovery active store bundle kubernetes)
            )
        else pure withLiveRestore

-- Registry construction installs callbacks without native discovery. Only an
-- explicit bounded recovery may load the completed historical host plan.
isDnsRecord :: ResourceInventory.Declaration -> Bool
isDnsRecord declaration = case declaration of
  ResourceInventory.Managed resource | Resource.DnsRecord {} <- resource ^. #address -> True
  _ -> False

bootstrapRegistryRecovery ::
  ActiveTarget ->
  InventoryStore.InventoryStore ->
  InventoryPlan.ReviewBundle ->
  InventoryAdapter.Adapter ->
  InventoryAdapter.AdapterRecovery
bootstrapRegistryRecovery active store bundle kubernetes =
  mkBootstrapRegistryRecovery
    store
    bundle
    (profile ^. #registryHost)
    inspect
    units
    (InventoryAdapter.adapterRecover kubernetes)
  where
    profile = active ^. #profile
    additions = [("NAGARE_CONTEXT", T.unpack (contextNameText (active ^. #contextName)))]
    selectedWorkspace = snd <$> resolvePlatformWorkspace (active ^. #contextName)
    inspect plan = do
      root <- selectedWorkspace
      let config =
            HostRuntimeConfig
              { runtimeHostExecutable = root ^. #scriptsDir </> "inventory-host-transport.sh"
              , runtimeHostEnvironment = additions
              , runtimeHostContext = hostPlanContext plan
              , runtimeHostAttribute = hostPlanAttribute plan
              , runtimeHostProject = profile ^. #project
              , runtimeHostZone = profile ^. #zone
              , runtimeHostInstanceName = profile ^. #instanceName
              , runtimeHostDestination = hostPlanDestination plan
              , runtimeHostConfigurationDigest = hostPlanConfigurationDigest plan
              , runtimeHostLockDigest = hostPlanLockDigest plan
              , runtimeHostAgeKeyDigest = hostPlanAgeKeyDigest plan
              , runtimeHostAccepted = True
              }
      hostInspectActivation (mkHostRuntimeOps config) plan
    units plan deployment saved = do
      root <- selectedWorkspace
      runRegistryUnitTransport
        (root ^. #scriptsDir </> "iap-ssh.sh")
        additions
        (profile ^. #instanceName)
        (profile ^. #registryHost)
        plan
        deployment
        saved

-- The command's session, or a forward per call for a caller without one.
contextEn :: Maybe EnTransport -> ActiveTarget -> EnTransport
contextEn session active =
  fromMaybe
    (kubectlTransport (contextNameText (active ^. #contextName)) (fmap (fmap (const ())) (guardKubernetesContext active)))
    session
