-- | Commands / Application. Executable-private CLI boundary.
module Nagare.Cli.Commands.Application
  ( runAppCheck
  , runAppDelete
  , runAppDeploy
  , runAppGet
  , runAppList
  , runAppLogs
  , runAppRestart
  , runAppStop
  , runDeploymentsList
  , runDeploymentsLogs
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM_)
import Data.Aeson qualified as Aeson
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Nagare.App
  ( AppSummary (..)
  , LogTarget (..)
  , formatAppList
  , getAppSummary
  , listAppSummaries
  , streamServiceLogs
  )
import Nagare.App.Deploy
  ( AppDeployParams (..)
  , resolveAppRolloutWithBrokerEnv
  , rolloutDigestReference
  , rolloutReleaseImage
  )
import Nagare.App.Deployments
  ( appConfigMapName
  , formatDeploymentsTable
  , readDeployments
  , resolveRevisionForTag
  )
import Nagare.Cdn.Provision (GcpStackRefs (globalIp))
import Nagare.Cli.Application.Cdn (reviewedCdnBinding)
import Nagare.Cli.Application.Config (appNamespace)
import Nagare.Cli.Application.Inputs
  ( acceptedTaskAppDatabaseBindings
  , boundAppDatabases
  , carryServiceIdentity
  , parseHookEffects
  , standaloneServiceTransfer
  , stoppedOwnDeploy
  , validateInlineReleaseAdoption
  , verifyServiceTransfer
  )
import Nagare.Cli.Inventory.Execution
  ( inventoryExecutionRegistry
  )
import Nagare.Cli.Inventory.HookPods (retireHookPods)
import Nagare.Cli.Inventory.Planning
  ( inventoryPlanRegistry
  , inventoryPlanRegistryWithNative
  , inventoryPlanRegistryWithTakeover
  )
import Nagare.Cli.Inventory.Workflow (runInventoryClose)
import Nagare.Cli.Options
  ( AppCheckOpts
  , AppDeleteOpts
  , AppDeployOpts
  , AppGetOpts
  , AppListOpts
  , AppLogsOpts
  , AppNameOpts
  , DepListOpts
  , DepLogsOpts
  )
import Nagare.Cli.Runtime.Config (provisionGhcEnv)
import Nagare.Cli.Runtime.CsiSnapshots (requireGcePdVolumes)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.Posture (activeHostShape)
import Nagare.Cli.Runtime.Rendered (loadApplicationInput)
import Nagare.Cli.Runtime.Target
  ( activeProfile
  , activeTarget
  , resolvePlatformWorkspace
  )
import Nagare.Contract.Project (deployPreview)
import Nagare.Contract.Sink (emitDocument)
import Nagare.Deploy (serviceUrlFor)
import Nagare.Dsl.Build (resolveImageTag)
import Nagare.Dsl.Load qualified as Load
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types
  ( domainText
  , imageRefText
  , namespaceText
  , quantityText
  , serviceNameText
  )
import Nagare.Image (computeTag)
import Nagare.Inventory.Application
  ( ApplicationScopeInput
      ( ApplicationScopeInput
      , scopeAccessBinding
      , scopeApplication
      , scopeBrokerServices
      , scopeBrokerTopics
      , scopeBucketBindings
      , scopeBuildSecrets
      , scopeCdnBinding
      , scopeCluster
      , scopeDatabaseBackup
      , scopeDatabaseRecovery
      , scopeEnvSecrets
      , scopeHookEffects
      , scopeImage
      , scopeInputOverrides
      , scopeNamespace
      , scopeNamespaceContributionOwner
      , scopeRelease
      , scopeRollout
      , scopeServiceVolumeRecovery
      , scopeSource
      , scopeTaskDatabaseBindings
      , scopeTlsSecrets
      , scopeWorkerVolumeRecovery
      )
  , CloudflareCdnBinding (cloudflareCdnOriginIp, cloudflareCdnZone)
  , GoogleCdnBinding (googleCdnBackend, googleCdnRefs)
  , ReviewedCdnBinding (CloudflareCdnBindingFor, GoogleCdnBindingFor)
  , ServiceAction (..)
  , acceptedAccessBinding
  , acceptedAppDatabaseBindings
  , acceptedApplicationImageReference
  , acceptedApplicationReleaseLogWithIdentity
  , acceptedBrokerBindings
  , acceptedBucketBindings
  , acceptedImageBuildSecrets
  , acceptedKeySetBindings
  , acceptedSecretBindings
  , acceptedStandaloneReleaseLog
  , applicationDatabaseRetirements
  , applicationRetirementScope
  , applicationVolumeRecoveryBindings
  , compileApplicationRetryWithServiceIdentity
  , compileServiceActionScope
  , contentRouteRetirements
  , databaseRecoveryBindings
  , failedHookScopes
  , hookTriggerOverrides
  , legacyApplicationReleaseImport
  , reviewedTaskImages
  , spentHookScope
  )
import Nagare.Inventory.CollectionPolicy (collectionWaves)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.DataService (acceptedAppNamespace, acceptedFoundationNamespace)
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget))
import Nagare.Inventory.Lifecycle qualified as InventoryLifecycle
import Nagare.Inventory.Plan qualified as InventoryPlan
import Nagare.Inventory.Status qualified as InventoryStatus
import Nagare.Resource.Application (applicationScopeId)
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Policy (RetirementIntent (RetainResources))
import Nagare.Resource.Types qualified as Resource
import Nagare.Resource.Wire qualified as ResourceWire
import Nagare.Static.Release
  ( StaticRelease
      ( StaticRelease
      , createdAt
      , image
      , imageTag
      , namespace
      , releaseId
      , siteName
      , source
      , url
      )
  , StaticReleaseLog (current)
  , findRelease
  )
import Nagare.Target (TargetProfile, storeBackendFor)
import Nagare.Target.Kinds (hostShapeFor)
import System.Directory (doesFileExist)
import System.IO (stderr)

-- | @app list@: print a table of apps in a namespace (Nagare-managed unless
-- @--all@). An empty managed list prints a hint to try @--all@.
-- | Convert the executable's option record into the library deploy params
-- (MasterPlan 14, EP-2), so the library never depends on the option type.
runAppDeployPlan :: Maybe String -> AppDeployParams -> AppDeployOpts -> FilePath -> IO ()
runAppDeployPlan mctx params appOptions output = do
  case (appOptions ^. #legacyReleaseImport, appOptions ^. #releaseAdoptionInput) of
    (Nothing, Nothing) -> pure ()
    (Just _, Just _) -> pure ()
    _ -> dieT "legacy release import requires both --legacy-release-import and --release-adoption-input"
  let transfer = appOptions ^. #transferStandaloneService
  when
    ( transfer
        && ( (not (appOptions ^. #dryRun) && isNothing (appOptions ^. #savePlan))
               || appOptions ^. #takeOverFields
               || isJust (appOptions ^. #legacyReleaseImport)
               || not (null (appOptions ^. #retireDatabases) && null (appOptions ^. #retireContentRoutes))
           )
    )
    (dieT "standalone Service transfer requires a preview or a saved review without other lifecycle changes")
  when
    (appOptions ^. #dryRun && isJust (appOptions ^. #savePlan))
    (dieT "--save-plan cannot be combined with --dry-run")
  when
    (appOptions ^. #takeOverFields && (isNothing (appOptions ^. #savePlan) || isJust (appOptions ^. #legacyReleaseImport)))
    (dieT "--take-over-fields requires --save-plan for an ordinary reviewed deploy")
  when
    (not (null (appOptions ^. #retireDatabases)) && (isNothing (appOptions ^. #savePlan) || isJust (appOptions ^. #legacyReleaseImport)))
    (dieT "--retire-database requires --save-plan for an ordinary reviewed deploy")
  when
    (not (null (appOptions ^. #retireContentRoutes)) && (isNothing (appOptions ^. #savePlan) || isJust (appOptions ^. #legacyReleaseImport)))
    (dieT "--retire-content-route requires --save-plan for an ordinary reviewed deploy")
  when
    ( isNothing (appOptions ^. #savePlan)
        && ( isJust (appOptions ^. #legacyReleaseImport)
               || isJust (appOptions ^. #releaseAdoptionInput)
           )
    )
    (dieT "legacy release adoption requires --save-plan and a separate reviewed apply")
  when
    (appOptions ^. #json && not (appOptions ^. #dryRun))
    (dieT "--json requires --dry-run for reviewed application output")
  when
    (isJust (appOptions ^. #contract) && not (appOptions ^. #dryRun) && isNothing (appOptions ^. #savePlan))
    (dieT "--contract requires --dry-run or --save-plan; a live deploy has no contract document")
  when
    (isJust (appOptions ^. #contextOverride) || isJust (appOptions ^. #dockerfileOverride))
    (dieT "reviewed app deploy requires a prepublished image; build overrides are unsupported")
  when
    (isNothing (appOptions ^. #tag))
    (dieT "reviewed app deploy requires an explicit --tag")
  imageText <-
    maybe
      (dieT "reviewed app deploy requires --image-resource")
      (pure . T.pack)
      (appOptions ^. #imageResource)
  imageId <- either dieT pure (Resource.mkResourceId imageText)
  app <-
    loadApplicationInput (appOptions ^. #rendered) (appOptions ^. #ghcEnv) (params ^. #configPath)
      >>= either (dieT . Load.renderLoadError) pure
  hookEffects <-
    either
      dieT
      pure
      ( parseHookEffects
          app
          (appOptions ^. #hookAffects)
          (appOptions ^. #hookNoDataEffects)
      )
  let builds =
        maybe [] (pure . (^. #build)) (app ^. #service)
          <> map (^. #build) (app ^. #workers)
  databaseRecovery <-
    either
      dieT
      pure
      (databaseRecoveryBindings app (map T.pack (appOptions ^. #databaseRecovery)))
  (serviceVolumeRecovery, workerVolumeRecovery) <-
    either
      dieT
      pure
      ( applicationVolumeRecoveryBindings
          app
          (map T.pack (appOptions ^. #serviceVolumeRecovery))
          (map T.pack (appOptions ^. #workerVolumeRecovery))
      )
  active <- activeTarget mctx
  (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
  -- EP-287: a stopped transaction that is this application's own deploy (a failed pre-deploy
  -- hook) is closed here, by the ordinary close, so the recovery is deploying again.
  appScope <- either dieT pure (applicationScopeId app)
  unless (appOptions ^. #dryRun || transfer) $ do
    stoppedOwnDeploy active appScope >>= mapM_ (\(transaction, review) -> runInventoryClose mctx transaction review Nothing False)
  snapshot <- Inventory.loadTargetSnapshot active
  requireGcePdVolumes active snapshot (maybe [] (^. #volumes) (app ^. #service) <> concatMap (^. #volumes) (app ^. #workers))
  (transferFrom, identityScope) <- either dieT pure (standaloneServiceTransfer transfer snapshot appScope app)
  cdnBinding <-
    reviewedCdnBinding
      active
      workspace
      snapshot
      (app ^. #service >>= (^. #cdn))
      (appOptions ^. #cdnBackendResource)
  let appNamespaceName = namespaceText (app ^. #namespace)
  (cluster, namespaceId, namespaceOwner) <-
    if appOptions ^. #requestNamespace
      then do
        (foundationCluster, _) <-
          either
            dieT
            pure
            (acceptedFoundationNamespace snapshot "personal")
        foundation <- either dieT pure (Resource.mkScopeId Resource.Platform "foundation")
        namespaceName <- either dieT pure (Resource.mkName appNamespaceName)
        namespaceKey <- either dieT pure (Resource.mkLogicalKey appNamespaceName)
        case acceptedAppNamespace snapshot appNamespaceName of
          Right _ -> dieT "requested namespace is already accepted by the platform foundation or a delegation"
          Left _ -> pure ()
        let request =
              ResourceInventory.RegisterNamespace
                foundation
                foundationCluster
                namespaceName
                namespaceKey
        pure (foundationCluster, ResourceInventory.contributionResourceId request, Just foundation)
      else do
        (foundationCluster, acceptedNamespace) <-
          either
            dieT
            pure
            (acceptedAppNamespace snapshot appNamespaceName)
        pure (foundationCluster, acceptedNamespace, Nothing)
  let accessPolicy = (app ^. #access) <|> (app ^. #service >>= (^. #access))
  accessBinding <-
    traverse
      ( \_ -> do
          shape <- activeHostShape active
          either
            dieT
            pure
            (acceptedAccessBinding shape snapshot cluster)
      )
      accessPolicy
  (appBrokerServices, appBrokerTopics, brokerEnv) <-
    either
      dieT
      pure
      (acceptedBrokerBindings snapshot cluster appNamespaceName (app ^. #brokers))
  workloadBrokers <-
    either
      dieT
      pure
      ( traverse
          (acceptedBrokerBindings snapshot cluster appNamespaceName)
          ( maybe [] (pure . (^. #brokers)) (app ^. #service)
              <> map (^. #brokers) (app ^. #workers)
          )
      )
  let brokerServices = Map.unions (appBrokerServices : [services | (services, _, _) <- workloadBrokers])
      brokerTopics =
        Map.unionsWith
          Map.union
          (appBrokerTopics : [topics | (_, topics, _) <- workloadBrokers])
  configured <- resolveAppRolloutWithBrokerEnv params app brokerEnv
  unless
    ( all
        ( \build ->
            resolveImageTag build (configured ^. #imageTag)
              == configured ^. #effectiveTag
        )
        builds
    )
    (dieT "application workloads resolve to different prepublished image tags")
  let renderedRepository =
        imageRefText (configured ^. #qualifiedImage) <$ appOptions ^. #rendered
  imageReference <-
    either dieT pure (acceptedApplicationImageReference renderedRepository snapshot imageId (configured ^. #taggedAppImage))
  let rollout = configured & #taggedAppImage .~ imageReference
  either
    dieT
    pure
    ( reviewedTaskImages
        (app ^. #tasks)
        (rollout ^. #taggedAppImage)
        (rollout ^. #effectiveTag)
    )
  buildSecrets <-
    either
      dieT
      pure
      ( acceptedImageBuildSecrets
          snapshot
          imageId
          cluster
          (serviceNameText (app ^. #name))
          appNamespaceName
      )
  tlsIds <-
    traverse
      (either dieT pure . Resource.mkResourceId . T.pack)
      (appOptions ^. #tlsSecretResources)
  envIds <-
    traverse
      (either dieT pure . Resource.mkResourceId . T.pack)
      (appOptions ^. #envSecretResources)
  tlsSecrets <- either dieT pure (acceptedSecretBindings snapshot tlsIds)
  envSecrets <- either dieT pure (acceptedSecretBindings snapshot envIds)
  backend <-
    either
      dieT
      pure
      ( storeBackendFor
          (active ^. #profile)
          (active ^. #profile . #backupBucket)
      )
  store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
  history <- InventoryPlan.loadInventoryHistory store >>= either (dieT . T.pack . show) pure
  acceptedInventory <-
    either
      (dieT . T.pack . show)
      pure
      (ResourceInventory.composeSnapshot snapshot)
  (acceptedNative, _) <-
    InventoryStatus.loadAcceptedNative store history acceptedInventory
      >>= either dieT pure
  -- EP-259: each pre-deploy hook binds its app databases for its own name.
  taskDatabaseBindings <- either dieT pure (acceptedTaskAppDatabaseBindings snapshot acceptedNative cluster appNamespaceName (app ^. #tasks))
  -- EP-283: the service and each worker bind a bucket only through its accepted grant, and an
  -- app database through its accepted scope, as a standalone workload does.
  bucketBindings <-
    either dieT pure . fmap Map.fromList . sequence $
      [ (workloadName,)
          <$> ( (\a b c -> Map.unions [a, b, c])
                  <$> acceptedAppDatabaseBindings snapshot acceptedNative cluster appNamespaceName workloadName (boundAppDatabases appDatabases)
                  <*> acceptedBucketBindings snapshot acceptedNative cluster appNamespaceName workloadName buckets
                  <*> acceptedKeySetBindings snapshot acceptedNative appNamespaceName workloadName keySets
              )
      | (workloadName, appDatabases, buckets, keySets) <- maybe [] (\service -> [(service ^. #name, service ^. #appDatabases, service ^. #buckets, service ^. #keySets)]) (app ^. #service) <> [(worker ^. #name, worker ^. #appDatabases, worker ^. #buckets, worker ^. #keySets) | worker <- app ^. #workers]
      , not (null appDatabases && null buckets && null keySets)
      ]
  let source =
        Resource.SourceLocation
          (maybe (T.pack (params ^. #configPath)) T.pack (appOptions ^. #source))
          (serviceNameText (app ^. #name))
      releaseTag = rollout ^. #effectiveTag
      releaseSubject =
        maybe
          (serviceNameText (app ^. #name))
          (serviceNameText . (^. #name))
          (app ^. #service)
  (priorReleases, release, adoption) <- case (transferFrom, appOptions ^. #legacyReleaseImport, appOptions ^. #releaseAdoptionInput) of
    (Just previous, Nothing, Nothing) -> do
      service <- maybe (dieT "transfer requires a Service") pure (app ^. #service)
      prior <- either dieT pure (acceptedStandaloneReleaseLog snapshot acceptedNative (ResourceInventory.scopeId previous) service cluster)
      unless (prior ^. #current == Just releaseTag) (dieT "transfer requires the current standalone release tag")
      currentRelease <- maybe (dieT "transfer requires the accepted release record") pure (findRelease releaseTag prior)
      pure (prior, currentRelease, Nothing)
    (Nothing, Nothing, Nothing) -> do
      prior <-
        either
          dieT
          pure
          (acceptedApplicationReleaseLogWithIdentity identityScope snapshot acceptedNative app cluster)
      releasedAt <- getCurrentTime
      pure
        ( prior
        , StaticRelease
            { releaseId = releaseTag
            , siteName = releaseSubject
            , namespace = appNamespaceName
            , image = rolloutReleaseImage rollout
            , imageTag = releaseTag
            , url =
                maybe
                  ""
                  (\service -> serviceUrlFor (hostShapeFor (rollout ^. #targetProfile . #ingress)) service (rollout ^. #baseDomain))
                  (app ^. #service)
            , source = T.pack <$> appOptions ^. #source
            , createdAt = releasedAt
            }
        , Nothing
        )
    (Nothing, Just legacyFile, Just proposalFile) -> do
      legacyBytes <-
        (try (BS.readFile legacyFile) :: IO (Either IOException ByteString))
          >>= either (dieT . T.pack . show) pure
      (prior, currentRelease) <-
        either
          dieT
          pure
          ( legacyApplicationReleaseImport
              app
              releaseTag
              (imageRefText (rollout ^. #qualifiedImage))
              legacyBytes
          )
      proposalBytes <-
        (try (BS.readFile proposalFile) :: IO (Either IOException ByteString))
          >>= either (dieT . T.pack . show) pure
      proposal <- either dieT pure (InventoryLifecycle.decodeAdoptionInput proposalBytes)
      unless
        (InventoryLifecycle.adoptionCandidateDirectory proposal == ".")
        (dieT "inline application import requires candidate '.' in its adoption proposal")
      pure (prior, currentRelease, Just proposal)
    _ -> dieT "legacy release import options are incomplete"
  let input =
        ApplicationScopeInput
          { scopeApplication = app
          , scopeRollout = rollout
          , scopeCluster = cluster
          , scopeNamespace = namespaceId
          , scopeNamespaceContributionOwner = namespaceOwner
          , scopeImage = imageId
          , scopeBrokerServices = brokerServices
          , scopeBrokerTopics = brokerTopics
          , scopeAccessBinding = accessBinding
          , scopeCdnBinding = cdnBinding
          , scopeDatabaseRecovery = databaseRecovery
          , scopeServiceVolumeRecovery = serviceVolumeRecovery
          , scopeTlsSecrets = tlsSecrets
          , scopeEnvSecrets = envSecrets
          , scopeBuildSecrets = buildSecrets
          , scopeWorkerVolumeRecovery = workerVolumeRecovery
          , scopeDatabaseBackup = DatabaseBackupTarget backend (active ^. #profile . #backupRecoveryPoint)
          , scopeRelease = (priorReleases, release)
          , scopeHookEffects = hookEffects
          , scopeTaskDatabaseBindings = taskDatabaseBindings
          , scopeBucketBindings = bucketBindings
          , scopeInputOverrides =
              Map.fromList
                ( [("tag", T.pack selected) | selected <- maybe [] pure (appOptions ^. #tag)]
                    <> [("baseDomain", T.pack selected) | selected <- maybe [] pure (appOptions ^. #baseDomain)]
                    <> [("imageResource", T.pack selected) | selected <- maybe [] pure (appOptions ^. #imageResource)]
                    <> [("imageReference", reference) | reference <- maybe [] pure (rolloutDigestReference rollout)]
                    <> [ ("cdnBackendResource", Resource.resourceIdText (ResourceInventory.declarationId (googleCdnBackend selected)))
                       | GoogleCdnBindingFor selected <- maybe [] pure cdnBinding
                       ]
                    <> [ ("cdnTarget", globalIp (googleCdnRefs selected))
                       | GoogleCdnBindingFor selected <- maybe [] pure cdnBinding
                       ]
                    <> [ ("cdnZone", Resource.nameText (cloudflareCdnZone selected))
                       | CloudflareCdnBindingFor selected <- maybe [] pure cdnBinding
                       ]
                    <> [ ("cdnOriginIp", cloudflareCdnOriginIp selected)
                       | CloudflareCdnBindingFor selected <- maybe [] pure cdnBinding
                       ]
                    <> [("requestNamespace", "true") | appOptions ^. #requestNamespace]
                    <> [ ("hook/" <> name, T.intercalate "," (map Resource.resourceIdText affected))
                       | (name, affected) <- Map.toList hookEffects
                       ]
                    <> Map.toList (hookTriggerOverrides app)
                )
          , scopeSource = source
          }
  (scopes, native) <-
    either
      (dieT . T.pack . show)
      pure
      -- A hook scope a closed failed run left accepted and unconverged, or whose retained Job an
      -- earlier recovery left behind, is retried under a new attempt.
      ( compileApplicationRetryWithServiceIdentity
          identityScope
          (spentHookScope (InventoryPlan.historyAccepted history) (InventoryPlan.historyConverged history) (map ((^. #owner) . snd) (Map.elems (InventoryPlan.historyRetained history))))
          input
      )
  (scope, hookScopes) <- case scopes of
    compiled : hooks -> pure (carryServiceIdentity identityScope compiled, hooks)
    [] -> dieT "reviewed application compiler produced no scope"
  transferAdoption <- traverse (either dieT pure . verifyServiceTransfer snapshot history scope) transferFrom
  candidate <-
    either
      (dieT . T.pack . show)
      pure
      ( ResourceInventory.composeInventory
          snapshot
          ( ResourceInventory.ReplaceScope scope
              NE.:| map ResourceInventory.ReplaceScope hookScopes
                <> [ResourceInventory.RetireScope (ResourceInventory.scopeId previous) RetainResources | previous <- maybe [] pure transferFrom]
                -- EP-287: this deploy supersedes the application's earlier failed hook scopes; their Jobs stay.
                <> [ ResourceInventory.RetireScope failed RetainResources
                   | isNothing (adoption <|> transferAdoption) && null (appOptions ^. #retireDatabases) && null (appOptions ^. #retireContentRoutes)
                   , failed <-
                       failedHookScopes
                         (ResourceInventory.scopeId scope)
                         (InventoryPlan.historyAccepted history)
                         (InventoryPlan.historyConverged history)
                         (map ResourceInventory.scopeId hookScopes)
                   ]
          )
      )
  forM_ adoption (validateInlineReleaseAdoption scope (appConfigMapName releaseSubject))
  if appOptions ^. #dryRun
    then
      if isJust (appOptions ^. #contract)
        then emitDocument (deployPreview scope hookScopes)
        else
          if appOptions ^. #json
            then
              if null hookScopes
                then BC.putStrLn (ResourceWire.encodeCanonicalScope scope)
                else
                  either
                    dieT
                    BC.putStrLn
                    ( ResourceWire.canonicalValue
                        ( Aeson.object
                            [ "application" Aeson..= ResourceWire.scopeValue scope
                            , "hooks" Aeson..= map ResourceWire.scopeValue hookScopes
                            ]
                        )
                    )
            else do
              forM_ scopes $ \compiled -> do
                TIO.putStrLn
                  ( "Application review scope "
                      <> T.pack (show (ResourceInventory.scopeId compiled))
                  )
                forM_ (ResourceInventory.scopeBundles compiled) $ \bundle -> do
                  forM_ (ResourceInventory.declarations bundle) $ \declaration ->
                    let address = case declaration of
                          ResourceInventory.Managed member -> member ^. #address
                          ResourceInventory.External _ location _ _ -> location
                          ResourceInventory.ObservedChild _ _ location _ _ -> location
                     in TIO.putStrLn
                          ( "  "
                              <> Resource.resourceIdText
                                (ResourceInventory.declarationId declaration)
                              <> "  "
                              <> T.pack (show address)
                          )
                  forM_ (ResourceInventory.operations bundle) $ \operation ->
                    TIO.putStrLn
                      ( "  operation "
                          <> Resource.resourceIdText (operation ^. #identity)
                      )
    else case (adoption <|> transferAdoption, appOptions ^. #savePlan) of
      (Nothing, Nothing) -> do
        Inventory.convergeInventoryCandidateWith
          (inventoryPlanRegistryWithNative active workspace native)
          (inventoryExecutionRegistry mctx)
          active
          candidate
        -- Reached only when the deploy converged.
        retireHookPods active (Set.fromList (map ResourceInventory.scopeId hookScopes))
      (Nothing, Just _)
        | null (appOptions ^. #retireDatabases) && null (appOptions ^. #retireContentRoutes) ->
            Inventory.planInventoryCandidateWith
              (inventoryPlanRegistryWithTakeover (appOptions ^. #takeOverFields) active workspace native)
              active
              candidate
              output
        | otherwise -> do
            -- F87: retain each named database's accepted members.
            let members owned = [ResourceInventory.declarationId declaration | bundle <- ResourceInventory.scopeBundles owned, declaration@(ResourceInventory.Managed _) <- ResourceInventory.declarations bundle]
                accepted = maybe [] (members . snd) (Map.lookup (ResourceInventory.scopeId scope) (ResourceInventory.snapshotScopes snapshot))
            databases <- either dieT pure (applicationDatabaseRetirements accepted (members scope) (appOptions ^. #retireDatabases))
            -- EP-285: a content route is retired here and deleted by the collect review it prints.
            routes <- either dieT pure (contentRouteRetirements accepted (members scope) (appOptions ^. #retireContentRoutes))
            Inventory.planInventoryCandidateWithRetirements
              (inventoryPlanRegistryWithTakeover (appOptions ^. #takeOverFields) active workspace native)
              active
              candidate
              (databases <> routes)
              output
            -- A member is refused while a retained member depends on it, so the route is
            -- collected leaves first, one review per wave (the Ingress before its Certificate).
            let retiredRoute =
                  [ member
                  | Just (_, owned) <- [Map.lookup (ResourceInventory.scopeId scope) (ResourceInventory.snapshotScopes snapshot)]
                  , bundle <- ResourceInventory.scopeBundles owned
                  , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
                  , member ^. #identity `elem` routes
                  ]
            unless (null routes) $
              TIO.hPutStrLn
                stderr
                ( "After this review is applied, delete the retired content route with one collect review per step, each applied before the next:"
                    <> T.concat
                      [ "\n  nagarectl inventory collect " <> T.unwords ["--resource " <> Resource.resourceIdText resource | resource <- wave] <> " --out DIR-" <> T.show step
                      | (step, wave) <- zip [1 :: Int ..] (collectionWaves retiredRoute)
                      ]
                )
      (Just proposal, Just _) ->
        Inventory.planInventoryCandidateAdoptionWith
          (inventoryPlanRegistryWithNative active workspace native)
          active
          candidate
          proposal
          output
      (Just _, Nothing) -> dieT "adoption requires --save-plan"

toAppDeployParams :: TargetProfile -> AppDeployOpts -> AppDeployParams
toAppDeployParams tp o =
  AppDeployParams
    { configPath = o ^. #file
    , tag = T.pack <$> o ^. #tag
    , baseDomain = T.pack <$> o ^. #baseDomain
    , contextOverride = o ^. #contextOverride
    , dockerfileOverride = o ^. #dockerfileOverride
    , dryRun = o ^. #dryRun
    , json = o ^. #json
    , source = T.pack <$> o ^. #source
    , targetProfile = tp
    }

-- | Load a typed Application through the configured GHC runtime and print a
-- public summary. It reads no context, inventory or provider state.
runAppCheck :: AppCheckOpts -> IO ()
runAppCheck o = do
  app <- loadApplicationInput (o ^. #rendered) (o ^. #ghcEnv) (o ^. #file) >>= either (dieT . Load.renderLoadError) pure
  BC.putStrLn . BS.toStrict . Aeson.encode $
    Aeson.object
      [ "kind" Aeson..= ("application" :: Text)
      , "name" Aeson..= serviceNameText (app ^. #name)
      , "namespace" Aeson..= namespaceText (app ^. #namespace)
      , "service" Aeson..= isJust (app ^. #service)
      , "workers" Aeson..= length (app ^. #workers)
      , "tasks" Aeson..= length (app ^. #tasks)
      , "databases" Aeson..= length (app ^. #databases)
      , "brokers" Aeson..= length (app ^. #brokers)
      ]

runAppList :: AppListOpts -> IO ()
runAppList o = do
  let ns = appNamespace (o ^. #namespace)
  esummaries <- listAppSummaries ns (o ^. #allApps)
  case esummaries of
    Left err -> dieT err
    Right [] ->
      if o ^. #allApps
        then TIO.putStrLn "(no Knative Services in this namespace)"
        else TIO.putStrLn "(no Nagare-managed apps; pass --all to list every Knative Service)"
    Right summaries -> TIO.putStr (formatAppList summaries)

-- | @app get NAME@: print one app's live state, enriched with the config's
-- declared domains/health check/limits when a readable config is present.
runAppGet :: AppGetOpts -> IO ()
runAppGet o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
  esummary <- getAppSummary ns name
  case esummary of
    Left err -> dieT err
    Right s -> do
      printAppSummary s
      enrichFromConfig (o ^. #file) (o ^. #ghcEnv)

-- | Print the aligned @app get@ field block.
printAppSummary :: AppSummary -> IO ()
printAppSummary s = do
  TIO.putStrLn ("Name:     " <> s ^. #name)
  TIO.putStrLn ("Ready:    " <> maybe "?" boolText (s ^. #ready))
  TIO.putStrLn ("URL:      " <> fromMaybe "-" (s ^. #url))
  TIO.putStrLn ("Revision: " <> fromMaybe "-" (s ^. #latestRevision))
  TIO.putStrLn ("Image:    " <> fromMaybe "-" (s ^. #image))
  where
    boolText True = "True"
    boolText False = "False"

-- | When @file@ exists and loads as a 'Deployment', print its configured
-- domains, health check, and resource limits (EP-29's richer model). Any
-- absence or load failure is silently skipped — @app get@ works without a config.
enrichFromConfig :: FilePath -> Maybe FilePath -> IO ()
enrichFromConfig file ghc = do
  exists <- doesFileExist file
  when exists $ do
    provisionGhcEnv ghc
    edep <- Load.loadDeployment file
    case edep of
      Left _ -> pure ()
      Right dep -> do
        let doms = dep ^. #domains
        unless (null doms) $
          TIO.putStrLn ("Domains:  " <> T.intercalate ", " (map domainLabel doms))
        forM_ (dep ^. #probes) $ \probes ->
          TIO.putStrLn ("Health:   " <> (probes ^. #readiness . #path) <> " (" <> T.pack (show (probes ^. #readiness . #scheme)) <> ")")
        forM_ (dep ^. #resources) $ \res ->
          let lims =
                catMaybes
                  [ ("cpu " <>) . quantityText <$> (res ^. #cpuLimit)
                  , ("memory " <>) . quantityText <$> (res ^. #memoryLimit)
                  ]
           in unless (null lims) $ TIO.putStrLn ("Limits:   " <> T.intercalate ", " lims)
  where
    domainLabel d =
      domainText (d ^. #domain) <> if d ^. #canonical then " (canonical)" else ""

-- | @app logs NAME [--follow] [--tail N]@: stream the app's user-container logs.
runAppLogs :: AppLogsOpts -> IO ()
runAppLogs o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
      following = o ^. #follow
      target =
        LogTarget
          { namespace = ns
          , service = name
          , revision = Nothing
          , follow = following
          , tail = if following then Nothing else Just (fromMaybe 200 (o ^. #tailN))
          }
  streamServiceLogs target

-- | @app restart NAME@: review a fresh revision, clearing a stopped override.
runAppRestart :: Maybe String -> AppNameOpts -> IO ()
runAppRestart mctx o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
  stamp <- computeTag
  runReviewedServiceAction mctx name ns (RestartService stamp)
  TIO.putStrLn ("Restarted: " <> name)

-- | @app stop NAME@: take the app offline recoverably.
runAppStop :: Maybe String -> AppNameOpts -> IO ()
runAppStop mctx o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
  runReviewedServiceAction mctx name ns StopService
  TIO.putStrLn
    ( "Stopped "
        <> name
        <> " (run an explicit reviewed deploy or 'nagarectl app restart "
        <> name
        <> "' to restore public serving)"
    )

runReviewedServiceAction :: Maybe String -> Text -> Text -> ServiceAction -> IO ()
runReviewedServiceAction mctx name namespaceName serviceAction = do
  active <- activeTarget mctx
  (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
  snapshot <- Inventory.loadTargetSnapshot active
  let selected =
        [ scope
        | (_, scope) <- Map.elems (ResourceInventory.snapshotScopes snapshot)
        , bundle <- ResourceInventory.scopeBundles scope
        , ResourceInventory.Managed resource <- ResourceInventory.declarations bundle
        , case resource ^. #address of
            Resource.Kubernetes _ "serving.knative.dev" kind (Just ns) nativeName ->
              Resource.nameText kind == "service"
                && Resource.nameText ns == namespaceName
                && Resource.nameText nativeName == name
            _ -> False
        ]
  scope <- case selected of
    [single] -> pure single
    _ -> dieT "reviewed service action requires one accepted Service scope"
  store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
  history <- InventoryPlan.loadInventoryHistory store >>= either (dieT . T.pack . show) pure
  acceptedInventory <-
    either
      (dieT . T.pack . show)
      pure
      (ResourceInventory.composeSnapshot snapshot)
  (acceptedNative, _) <-
    InventoryStatus.loadAcceptedNative store history acceptedInventory
      >>= either dieT pure
  (revised, native) <-
    either
      (dieT . T.pack . show)
      pure
      (compileServiceActionScope name namespaceName serviceAction scope acceptedNative)
  candidate <-
    either
      (dieT . T.pack . show)
      pure
      ( ResourceInventory.composeInventory
          snapshot
          (ResourceInventory.ReplaceScope revised NE.:| [])
      )
  Inventory.convergeInventoryCandidateWith
    (inventoryPlanRegistryWithNative active workspace native)
    (inventoryExecutionRegistry mctx)
    active
    candidate

-- | @app delete NAME@: save retirement of the accepted application scope.
runAppDelete :: Maybe String -> AppDeleteOpts -> IO ()
runAppDelete mctx o = do
  output <-
    maybe
      (dieT "app delete requires --save-plan for reviewed retirement")
      pure
      (o ^. #savePlan)
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
  active <- activeTarget mctx
  snapshot <- Inventory.loadTargetSnapshot active
  owner <-
    either
      dieT
      pure
      ( applicationRetirementScope
          name
          ns
          (T.pack <$> o ^. #scopeKey)
          snapshot
      )
  (_, workspace) <- resolvePlatformWorkspace (active ^. #contextName)
  Inventory.planInventoryRetirementWith
    (inventoryPlanRegistry active workspace)
    active
    owner
    output

-- ---------------------------------------------------------------------------
-- deployments handlers (EP-31)

-- | @deployments list NAME@: print the app's deployment history newest-first,
-- the live deployment starred.
runDeploymentsList :: DepListOpts -> IO ()
runDeploymentsList o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
  elog <- readDeployments name ns
  case elog of
    Left err -> dieT err
    Right logv -> TIO.putStr (formatDeploymentsTable logv)

-- | @deployments logs NAME [DEPLOYMENT_ID]@: stream the live revision's logs, or
-- (with an id) the revision that deployment produced — mapped via its image tag.
-- A non-existent revision for an old id is a clear error.
runDeploymentsLogs :: DepLogsOpts -> IO ()
runDeploymentsLogs o = do
  let ns = appNamespace (o ^. #namespace)
      name = T.pack (o ^. #nameArg)
      following = o ^. #follow
      tailLines = if following then Nothing else Just (fromMaybe 200 (o ^. #tailN))
      mkTarget rev =
        LogTarget
          { namespace = ns
          , service = name
          , revision = rev
          , follow = following
          , tail = tailLines
          }
  case o ^. #depId of
    Nothing -> streamServiceLogs (mkTarget Nothing)
    Just idStr -> do
      let did = T.pack idStr
      mrev <- resolveRevisionForTag ns name did
      case mrev of
        Just rev -> streamServiceLogs (mkTarget (Just rev))
        Nothing ->
          dieT
            ( "no live revision for deployment "
                <> did
                <> " (its pods may have been garbage-collected; try 'nagarectl deployments logs "
                <> name
                <> "' for the live deployment)"
            )

runAppDeploy :: Maybe String -> AppDeployOpts -> IO ()
runAppDeploy mctx options = do
  when (isNothing (options ^. #rendered)) (provisionGhcEnv (options ^. #ghcEnv))
  profile <- activeProfile mctx
  runAppDeployPlan
    mctx
    (toAppDeployParams profile options)
    options
    (fromMaybe "" (options ^. #savePlan))
