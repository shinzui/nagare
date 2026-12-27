-- | Inventory / Adapters. Executable-private CLI boundary.
module Nagare.Cli.Inventory.Adapters
  ( acceptedAppDatabaseResources
  , acceptedDnsResources
  , acceptedTopicResources
  , hostScopeAccepted
  , inventoryAppDatabaseAdapter
  , inventoryArtifactAdapter
  , inventoryBrokerAdapter
  , inventoryCacheAdapter
  , inventoryCdnAdapter
  , inventoryHelmAdapter
  , inventoryHostAdapter
  , inventoryPlanningHostAdapter
  , inventoryKubernetesAdapter
  , inventoryKubernetesPlanningAdapter
  , inventoryKubernetesExecutionAdapter
  , inventoryControllerCollectionAdapter
  , inventoryPulumiAdapter
  , inventoryPulumiAdapterWithCollections
  , reviewBaseDnsResources
  )
where

import Control.Monad (forM)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Generics.Labels ()
import Data.List (delete)
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Cdn.Cloudflare (cfRequestWithStatus)
import Nagare.Cdn.Provision (verifyGcpDnsReference)
import Nagare.Cli.Application.Cdn (gatherGcpStackRefs)
import Nagare.Cli.Inventory.CloudCatalog (loadCloudCatalog)
import Nagare.Cli.Inventory.CloudHistory (requireCloudCollectionProtocol)
import Nagare.Cli.Inventory.Foundation (foundationCsiPhase, foundationForgeDeclared, foundationImageLink)
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.Posture (ActivePosture (..), activePosture)
import Nagare.Cli.Runtime.ProjectGuard (projectGuardInputsFor)
import Nagare.Cli.Runtime.Pulumi (ensurePulumiInWorkspaceWithDependencies)
import Nagare.Context.Posture (WebRules (WebRulesAbsent))
import Nagare.Dsl.ContentDomain (contentDomainSlug)
import Nagare.Dsl.Prelude
import Nagare.Host.Config (hostConfigDir, readContextHostName)
import Nagare.Init (servedContentDomains)
import Nagare.Inventory.Adapter qualified as InventoryAdapter
import Nagare.Inventory.Adapters.AppDatabase (AppDatabaseMember, mkAppDatabaseAdapter)
import Nagare.Inventory.Adapters.AppDatabaseRuntime qualified as AppDatabaseRuntime
import Nagare.Inventory.Adapters.AppDatabaseSessions (sessionBindings, withAppDatabaseSessions)
import Nagare.Inventory.Adapters.Artifact (mkArtifactAdapter)
import Nagare.Inventory.Adapters.ArtifactRuntime
  ( ArtifactRuntimeConfig
      ( ArtifactRuntimeConfig
      , runtimeArtifactEnvironment
      , runtimeArtifactExecutable
      , runtimeArtifactSpecs
      )
  , mkArtifactRuntimeOps
  )
import Nagare.Inventory.Adapters.AttachedDisks (DiskAttachmentGuard (..), attachmentRegistrations, guardAttachedDisks)
import Nagare.Inventory.Adapters.Broker
  ( TopicBinding
  , mkTopicAdapter
  )
import Nagare.Inventory.Adapters.BrokerRuntime qualified as BrokerRuntime
import Nagare.Inventory.Adapters.Cache (mkCacheAdapter)
import Nagare.Inventory.Adapters.CacheRuntime qualified as CacheRuntime
import Nagare.Inventory.Adapters.Cdn
  ( DnsBinding (dnsDeclaration)
  , mkDnsAdapter
  )
import Nagare.Inventory.Adapters.CdnCombined (combineCdnAdapters)
import Nagare.Inventory.Adapters.CdnRuntime qualified as CdnRuntime
import Nagare.Inventory.Adapters.Cloudflare
  ( CloudflareBinding (CloudflareBinding)
  , mkCloudflareAdapter
  )
import Nagare.Inventory.Adapters.CloudflareRuntime qualified as CloudflareRuntime
import Nagare.Inventory.Adapters.FoundationRuntime (GcloudRunner (gcloudCapture), realGcloudRunner)
import Nagare.Inventory.Adapters.Helm (mkHelmAdapter)
import Nagare.Inventory.Adapters.HelmRuntime
  ( HelmRuntimeConfig (..)
  , helmRuntimeOps
  )
import Nagare.Inventory.Adapters.Host (HostAdapterOps, mkHostAdapter)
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
  , mkPlanningHostRuntimeOps
  )
import Nagare.Inventory.Adapters.Kubernetes (ForeignFieldPlanning (ForeignFieldsUnread))
import Nagare.Inventory.Adapters.KubernetesApplication (kubernetesApplicationAdapter, kubernetesExecutionAdapter, kubernetesPlanningAdapter)
import Nagare.Inventory.Adapters.KubernetesRuntime (KubernetesRuntimeConfig (KubernetesRuntimeConfig))
import Nagare.Inventory.Adapters.Pulumi (mkPulumiAdapter)
import Nagare.Inventory.Adapters.PulumiRuntime
  ( PulumiRuntimeConfig
      ( PulumiRuntimeConfig
      , runtimeBackend
      , runtimeCollectionPhysical
      , runtimeContext
      , runtimeDeclarationBundle
      , runtimePayloadDigest
      , runtimePayloadId
      , runtimeProject
      , runtimePulumiDirectory
      , runtimePulumiExecutable
      , runtimeRegistrations
      , runtimeStack
      , runtimeStackConfig
      )
  , mkPulumiRuntimeOps
  )
import Nagare.Inventory.Artifact qualified as InventoryArtifact
import Nagare.Inventory.BucketCloudAccess (catalogAppBucketGrants, cloudAppBuckets)
import Nagare.Inventory.Cloud qualified as InventoryCloud
import Nagare.Inventory.CloudCollection (encodeCloudCollectionBundle)
import Nagare.Inventory.Collection.Adapter (controllerCollectionAdapter)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.CsiCloudAccess (csiCloudDeclared)
import Nagare.Inventory.DeployerCloudAccess (cloudDelegatedDeployers)
import Nagare.Inventory.Digest qualified as InventoryDigest
import Nagare.Inventory.HostLock qualified as HostLock
import Nagare.Inventory.Plan qualified as InventoryPlan
import Nagare.Inventory.Store qualified as InventoryStore
import Nagare.Ops.ContextGuard (projectGuardVerdict)
import Nagare.Ops.Pulumi (stackOutput)
import Nagare.Platform.StackConfig (contextStackConfigPath)
import Nagare.Platform.Workspace (PlatformWorkspace)
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Types qualified as Resource
import Nagare.Resource.Wire qualified as ResourceWire
import Nagare.Target
  ( ActiveTarget
  , IngressMode (IngressCloudflareTunnel)
  , Mode (Cloud)
  , contextNameText
  , nagareStateDir
  , pulumiEnvFor
  )
import System.Environment (lookupEnv)
import System.FilePath ((</>))

inventoryKubernetesAdapter :: ActiveTarget -> Resource.ContextBinding -> (Resource.ResourceId -> IO (Either Text Text)) -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> IO InventoryAdapter.Adapter
inventoryKubernetesAdapter active binding cacheKey specs
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.KubernetesExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless (context == binding ^. #identity) (dieT "Kubernetes inventory review belongs to a different context")
      let config = KubernetesRuntimeConfig context (contextNameText (active ^. #contextName)) (fmap (fmap (const ())) (guardKubernetesContext active))
      pure (kubernetesApplicationAdapter ForeignFieldsUnread config cacheKey specs)

-- | The Kubernetes adapter of one admitted review: admission proves its
-- validations from one grouped epoch (EP-227 M2).
inventoryKubernetesExecutionAdapter :: ActiveTarget -> Resource.ContextBinding -> (Resource.ResourceId -> IO (Either Text Text)) -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> [InventoryAdapter.PlannedOperation] -> IO InventoryAdapter.Adapter
inventoryKubernetesExecutionAdapter active binding cacheKey specs validations
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.KubernetesExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless (context == binding ^. #identity) (dieT "Kubernetes inventory review belongs to a different context")
      kubernetesExecutionAdapter (KubernetesRuntimeConfig context (contextNameText (active ^. #contextName)) (fmap (fmap (const ())) (guardKubernetesContext active))) cacheKey specs validations

-- | The Kubernetes adapter of one plan: its observations and preparations
-- read one observation epoch (EP-226 M2). The flag is the takeover opt-in
-- (F37); without it a foreign field owner refuses the plan (EP-280).
inventoryKubernetesPlanningAdapter :: Bool -> ActiveTarget -> Resource.ContextBinding -> (Resource.ResourceId -> IO (Either Text Text)) -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> IO InventoryAdapter.Adapter
inventoryKubernetesPlanningAdapter takeover active binding cacheKey specs
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.KubernetesExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless (context == binding ^. #identity) (dieT "Kubernetes inventory review belongs to a different context")
      kubernetesPlanningAdapter takeover (KubernetesRuntimeConfig context (contextNameText (active ^. #contextName)) (fmap (fmap (const ())) (guardKubernetesContext active))) cacheKey specs

inventoryControllerCollectionAdapter :: ActiveTarget -> Resource.ContextBinding -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> IO InventoryAdapter.Adapter
inventoryControllerCollectionAdapter active binding specs = do
  context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
  unless (context == binding ^. #identity) (dieT "controller collection review belongs to a different context")
  let config =
        KubernetesRuntimeConfig
          context
          (contextNameText (active ^. #contextName))
          (fmap (fmap (const ())) (guardKubernetesContext active))
  pure (controllerCollectionAdapter config specs)

inventoryHelmAdapter :: ActiveTarget -> PlatformWorkspace -> Resource.ContextBinding -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> IO InventoryAdapter.Adapter
inventoryHelmAdapter active workspace binding specs
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.HelmExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless (context == binding ^. #identity) (dieT "Helm inventory review belongs to a different context")
      pure (mkHelmAdapter specs (helmRuntimeOps (inventoryHelmRuntimeConfig active workspace binding specs)))

inventoryHelmRuntimeConfig :: ActiveTarget -> PlatformWorkspace -> Resource.ContextBinding -> Map.Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) -> HelmRuntimeConfig
inventoryHelmRuntimeConfig active workspace binding specs =
  HelmRuntimeConfig
    { helmKubeContext = contextNameText (active ^. #contextName)
    , helmContextId = binding ^. #identity
    , helmVerifyPlugin = workspace ^. #root </> "cluster/observability/helm-review"
    , helmDeclarations = Map.map fst specs
    , helmRuntimeGuard = fmap (fmap (const ())) (guardKubernetesContext active)
    }

inventoryCacheAdapter :: ActiveTarget -> PlatformWorkspace -> Resource.ContextBinding -> Map.Map Resource.ResourceId ResourceInventory.ManagedResource -> IO (InventoryAdapter.Adapter, Resource.ResourceId -> IO (Either Text Text))
inventoryCacheAdapter active workspace binding specs
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.CacheExecutor, \_ -> pure (Left "cache output resolver is not installed"))
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless (context == binding ^. #identity) (dieT "cache inventory review belongs to a different context")
      let config =
            CacheRuntime.CacheRuntimeConfig
              { CacheRuntime.runtimeCacheExecutable = workspace ^. #scriptsDir </> "inventory-cache-transport.sh"
              , CacheRuntime.runtimeCacheKubectlContext = contextNameText (active ^. #contextName)
              , CacheRuntime.runtimeCacheContextId = context
              , CacheRuntime.runtimeCacheGuard = fmap (fmap (const ())) (guardKubernetesContext active)
              , CacheRuntime.runtimeCacheSpecs = specs
              }
      pure (mkCacheAdapter specs (CacheRuntime.mkCacheRuntimeOps config), CacheRuntime.cachePublicKeyForResource config)

acceptedTopicResources :: InventoryPlan.InventoryHistory -> Map.Map Resource.ResourceId ResourceInventory.ManagedResource
acceptedTopicResources history =
  Map.fromList
    [ (resource ^. #identity, resource)
    | (_, (_, scope)) <- Map.toAscList (InventoryPlan.historyAccepted history)
    , bundle <- ResourceInventory.scopeBundles scope
    , ResourceInventory.Managed resource <- ResourceInventory.declarations bundle
    , resource ^. #executor == ResourceInventory.BrokerExecutor
    ]

acceptedAppDatabaseResources :: InventoryPlan.InventoryHistory -> Map.Map Resource.ResourceId ResourceInventory.ManagedResource
acceptedAppDatabaseResources history =
  Map.fromList
    [ (resource ^. #identity, resource)
    | (_, (_, scope)) <- Map.toAscList (InventoryPlan.historyAccepted history)
    , bundle <- ResourceInventory.scopeBundles scope
    , ResourceInventory.Managed resource <- ResourceInventory.declarations bundle
    , resource ^. #executor == ResourceInventory.AppDatabaseExecutor
    ]

acceptedDnsResources ::
  InventoryPlan.InventoryHistory ->
  Either Text (Map.Map Resource.ResourceId ResourceInventory.ManagedResource)
acceptedDnsResources history = do
  declarations <-
    first
      (T.pack . show)
      ( ResourceInventory.composedDeclarations
          (Map.map snd (InventoryPlan.historyAccepted history))
      )
  pure (cdnResourceMap declarations)

cdnResourceMap ::
  [ResourceInventory.Declaration] ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource
cdnResourceMap declarations =
  Map.fromList
    [ (resource ^. #identity, resource)
    | ResourceInventory.Managed resource <- declarations
    , resource ^. #executor == ResourceInventory.CdnExecutor
    ]

reviewBaseDnsResources ::
  InventoryStore.InventoryStore ->
  InventoryPlan.ReviewBundle ->
  IO (Map.Map Resource.ResourceId ResourceInventory.ManagedResource)
reviewBaseDnsResources store bundle = do
  scopes <- forM (Map.toAscList (InventoryPlan.reviewBaseRevisions document)) $ \(owner, revision) -> do
    loaded <-
      InventoryStore.readObject store (InventoryStore.scopeKey (InventoryStore.revisionDigest revision))
        >>= either (dieT . T.pack . show) pure
    bytes <- maybe (dieT "reviewed DNS base scope is missing from immutable history") pure loaded
    unless
      (InventoryDigest.contentDigest bytes == InventoryStore.revisionDigest revision)
      (dieT "reviewed DNS base scope digest differs from immutable history")
    scope <- either (dieT . T.pack . show) pure (ResourceWire.decodeScope bytes)
    unless
      (ResourceInventory.scopeId scope == owner)
      (dieT "reviewed DNS base scope owner differs from immutable history")
    pure scope
  declarations <-
    either
      (dieT . T.pack . show)
      pure
      ( ResourceInventory.composedDeclarations
          (Map.fromList [(ResourceInventory.scopeId scope, scope) | scope <- scopes])
      )
  pure (cdnResourceMap declarations)
  where
    document = InventoryPlan.reviewBundleDocument bundle

inventoryDnsAdapter ::
  ActiveTarget ->
  PlatformWorkspace ->
  Resource.ContextBinding ->
  Map.Map Resource.ResourceId DnsBinding ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource ->
  IO InventoryAdapter.Adapter
inventoryDnsAdapter active workspace binding specs accepted
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.CdnExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless
        (context == binding ^. #identity)
        (dieT "DNS inventory review belongs to a different context")
      project <- either dieT pure (Resource.mkName (active ^. #profile . #project))
      -- The guard reads platform outputs through pulumi; use the context's backend (F47).
      ensurePulumiInWorkspaceWithDependencies False False False (active ^. #contextName) (active ^. #profile) workspace
      let config =
            CdnRuntime.DnsRuntimeConfig
              { CdnRuntime.dnsRuntimeProject = project
              , CdnRuntime.dnsRuntimeGuard = \resource -> do
                  inputs <- projectGuardInputsFor (active ^. #contextName) (active ^. #profile) workspace
                  case projectGuardVerdict inputs of
                    Left reason -> pure (Left reason)
                    Right () -> case Map.lookup resource specs of
                      Nothing -> pure (Left "DNS resource is absent from the active context binding")
                      Just dnsBinding -> do
                        refs <- gatherGcpStackRefs (workspace ^. #pulumiDir) (active ^. #profile)
                        origin <- stackOutput (workspace ^. #pulumiDir) "publicIp"
                        let expected = case ( dnsDeclaration dnsBinding ^. #address
                                            , dnsDeclaration dnsBinding ^. #spec
                                            ) of
                              (Resource.DnsRecord account zone _, ResourceInventory.DnsARecord target _)
                                | Resource.nameText account == refs ^. #project
                                , Resource.nameText zone == refs ^. #dnsZone
                                , target == refs ^. #globalIp
                                    || (Just target == origin && Map.member resource accepted) ->
                                    Right ()
                              _ -> Left "reviewed DNS account, zone, or target differs from the platform outputs"
                        case expected of
                          Left reason -> pure (Left reason)
                          Right () -> do
                            -- The program owns the apex and publishes its target. An inventory
                            -- context keeps the apex on the VM (nagare:cdnApex false), so check
                            -- the published apexIp; older stacks without it use the CDN IP (F45).
                            apex <- stackOutput (workspace ^. #pulumiDir) "apexIp"
                            verifyGcpDnsReference
                              refs
                              (active ^. #profile . #baseDomain)
                              (fromMaybe (refs ^. #globalIp) apex)
              , CdnRuntime.dnsRuntimeSpecs = specs
              }
      pure (mkDnsAdapter accepted specs (CdnRuntime.dnsRuntimeOps config))

inventoryCdnAdapter ::
  ActiveTarget ->
  PlatformWorkspace ->
  Resource.ContextBinding ->
  Map.Map Resource.ResourceId DnsBinding ->
  Map.Map Resource.ResourceId CloudflareBinding ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource ->
  IO InventoryAdapter.Adapter
inventoryCdnAdapter active workspace binding googleSpecs cloudflareSpecs accepted
  | Map.null googleSpecs && Map.null cloudflareSpecs =
      pure (Inventory.executionBlockedAdapterFor ResourceInventory.CdnExecutor)
  | otherwise = do
      google <- inventoryDnsAdapter active workspace binding googleSpecs accepted
      cloudflare <- inventoryCloudflareAdapter active binding cloudflareSpecs accepted
      pure (combineCdnAdapters googleSpecs google cloudflareSpecs cloudflare)

inventoryCloudflareAdapter ::
  ActiveTarget ->
  Resource.ContextBinding ->
  Map.Map Resource.ResourceId CloudflareBinding ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource ->
  IO InventoryAdapter.Adapter
inventoryCloudflareAdapter active binding specs accepted
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.CdnExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless
        (context == binding ^. #identity)
        (dieT "Cloudflare inventory review belongs to a different context")
      let zones =
            Set.fromList
              [ zone
              | CloudflareBinding declaration <- Map.elems specs
              , zone <- case declaration ^. #address of
                  Resource.CloudflareDnsRecord selected _ -> [selected]
                  Resource.CloudflareRuleset selected -> [selected]
                  Resource.CloudflareTlsSetting selected -> [selected]
                  Resource.CloudflareTunnel selected _ -> [selected]
                  Resource.CloudflareTunnelConfig selected _ -> [selected]
                  Resource.CloudflareTunnelRecord selected _ -> [selected]
                  Resource.CloudflareZoneSetting selected _ -> [selected]
                  _ -> []
              ]
      case Set.toList zones of
        [zone] -> do
          account <- fmap (maybe "" T.pack) (lookupEnv "CF_ACCOUNT_ID")
          let config =
                CloudflareRuntime.CloudflareRuntimeConfig
                  { CloudflareRuntime.cloudflareRuntimeZone = zone
                  , CloudflareRuntime.cloudflareRuntimeAccount = account
                  , CloudflareRuntime.cloudflareRuntimeGuard = \resource -> do
                      currentZone <- lookupEnv "CF_ZONE_ID"
                      currentAccount <- lookupEnv "CF_ACCOUNT_ID"
                      pure $
                        if currentZone == Just (T.unpack (Resource.nameText zone))
                          && currentAccount == Just (T.unpack account)
                          && not (T.null account)
                          && Map.member resource specs
                          then Right ()
                          else Left "Cloudflare zone/account credentials differ from this reviewed context binding"
                  , CloudflareRuntime.cloudflareRuntimeSpecs = specs
                  , CloudflareRuntime.cloudflareRuntimeRequest = \method path body -> do
                      token <- lookupEnv "CF_API_TOKEN"
                      case token of
                        Just apiToken | not (null apiToken) -> cfRequestWithStatus (T.pack apiToken) method path body
                        _ -> pure (Left "CF_API_TOKEN is not set")
                  }
          pure (mkCloudflareAdapter accepted specs (CloudflareRuntime.cloudflareRuntimeOps config))
        _ -> pure (Inventory.executionBlockedAdapterFor ResourceInventory.CdnExecutor)

inventoryBrokerAdapter ::
  ActiveTarget ->
  Resource.ContextBinding ->
  Map.Map Resource.ResourceId TopicBinding ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource ->
  IO InventoryAdapter.Adapter
inventoryBrokerAdapter active binding specs accepted
  | Map.null specs = pure (Inventory.executionBlockedAdapterFor ResourceInventory.BrokerExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless
        (context == binding ^. #identity)
        (dieT "broker topic inventory review belongs to a different context")
      let config =
            BrokerRuntime.TopicRuntimeConfig
              { BrokerRuntime.topicKubectlContext = contextNameText (active ^. #contextName)
              , BrokerRuntime.topicContextGuard = fmap (fmap (const ())) (guardKubernetesContext active)
              , BrokerRuntime.topicRuntimeSpecs = specs
              }
      pure (mkTopicAdapter accepted specs (BrokerRuntime.topicRuntimeOps config))

-- | EP-202: app-database members, through the context-guarded transport
-- that checks the server's recorded incarnations before every call.
inventoryAppDatabaseAdapter ::
  ActiveTarget ->
  Resource.ContextBinding ->
  [ResourceInventory.ScopeDeclaration] ->
  Map.Map Resource.ResourceId AppDatabaseMember ->
  Map.Map Resource.ResourceId ResourceInventory.ManagedResource ->
  Map.Map Resource.ResourceId Resource.PhysicalIdentity ->
  IO InventoryAdapter.Adapter
inventoryAppDatabaseAdapter active binding scopes members accepted incarnations
  | Map.null members = pure (Inventory.executionBlockedAdapterFor ResourceInventory.AppDatabaseExecutor)
  | otherwise = do
      context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
      unless
        (context == binding ^. #identity)
        (dieT "app-database inventory review belongs to a different context")
      let config =
            AppDatabaseRuntime.AppDatabaseRuntimeConfig
              { AppDatabaseRuntime.kubectlContext = contextNameText (active ^. #contextName)
              , AppDatabaseRuntime.contextGuard = fmap (fmap (const ())) (guardKubernetesContext active)
              , AppDatabaseRuntime.recordedIncarnations = incarnations
              }
          ops = AppDatabaseRuntime.appDatabaseRuntimeOps config
      -- EP-205: a scope's drain and resume, selected by their input digest.
      sessions <- either dieT pure (sessionBindings scopes)
      pure (withAppDatabaseSessions sessions members ops (mkAppDatabaseAdapter accepted members ops))

inventoryArtifactAdapter :: ActiveTarget -> PlatformWorkspace -> Map.Map Resource.ResourceId InventoryArtifact.ArtifactExecutionSpec -> IO InventoryAdapter.Adapter
inventoryArtifactAdapter active workspace specs = do
  hostRoot <- hostConfigDir (active ^. #contextName)
  let config =
        ArtifactRuntimeConfig
          { runtimeArtifactExecutable = workspace ^. #scriptsDir </> "inventory-artifact-transport.sh"
          , runtimeArtifactEnvironment =
              [ ("NAGARE_CONTEXT", T.unpack (contextNameText (active ^. #contextName)))
              , ("NAGARE_HOST_FLAKE", hostRoot)
              ]
          , runtimeArtifactSpecs = specs
          }
  pure (mkArtifactAdapter specs (mkArtifactRuntimeOps config))

hostScopeAccepted :: InventoryPlan.InventoryHistory -> Bool
hostScopeAccepted history = Map.member owner (InventoryPlan.historyAccepted history)
  where
    owner =
      either
        (error . T.unpack)
        (\scope -> scope)
        (Resource.mkScopeId Resource.Platform "host")

inventoryHostAdapter :: ActiveTarget -> PlatformWorkspace -> Bool -> [ResourceInventory.ScopeDeclaration] -> [Resource.ContentDigest] -> IO InventoryAdapter.Adapter
inventoryHostAdapter = inventoryHostAdapterWith (pure . mkHostRuntimeOps)

-- | The host adapter of one plan: its host operations share one preparation.
inventoryPlanningHostAdapter :: ActiveTarget -> PlatformWorkspace -> Bool -> [ResourceInventory.ScopeDeclaration] -> [Resource.ContentDigest] -> IO InventoryAdapter.Adapter
inventoryPlanningHostAdapter = inventoryHostAdapterWith mkPlanningHostRuntimeOps

inventoryHostAdapterWith :: (HostRuntimeConfig -> IO HostAdapterOps) -> ActiveTarget -> PlatformWorkspace -> Bool -> [ResourceInventory.ScopeDeclaration] -> [Resource.ContentDigest] -> IO InventoryAdapter.Adapter
inventoryHostAdapterWith runtimeOps active workspace accepted _ reviewedDigests = do
  hostName <- readContextHostName (active ^. #contextName) >>= either dieT pure
  hostRoot <- hostConfigDir (active ^. #contextName)
  flake <- BS.readFile (hostRoot </> "flake.nix")
  hostModule <- BS.readFile (hostRoot </> "host.nix")
  lock <- BS.readFile (hostRoot </> "flake.lock")
  -- MasterPlan 37 D1: the review binds what the host evaluates; the transport
  -- still checks the files it reads are the bytes this adapter saw.
  let configurationDigest = HostLock.hostEvaluatedConfigurationDigest flake hostModule
      lockDigest = HostLock.hostEvaluatedLockDigest lock
      withoutConfiguration = delete configurationDigest reviewedDigests
      remaining = delete lockDigest withoutConfiguration
  unless
    ( length reviewedDigests `elem` [2, 3]
        && length withoutConfiguration == length reviewedDigests - 1
        && length remaining == length reviewedDigests - 2
    )
    (dieT "reviewed host inputs differ from the selected configuration or lock")
  ageKeyDigest <- case remaining of
    [] -> pure Nothing
    [digest] -> pure (Just digest)
    _ -> dieT "reviewed host inputs have more than one credential digest"
  ageKeyPath <- lookupEnv "NAGARE_HOST_AGE_KEY_FILE"
  context <- either dieT pure (Resource.mkContextId (contextNameText (active ^. #contextName)))
  attribute <- either dieT pure (Resource.mkName hostName)
  let profile = active ^. #profile
      config =
        HostRuntimeConfig
          { runtimeHostExecutable = workspace ^. #scriptsDir </> "inventory-host-transport.sh"
          , runtimeHostEnvironment =
              [ ("NAGARE_CONTEXT", T.unpack (contextNameText (active ^. #contextName)))
              , ("NAGARE_HOST_FLAKE", hostRoot)
              ]
                <> maybe [] (\path -> [("NAGARE_HOST_AGE_KEY_FILE", path)]) ageKeyPath
          , runtimeHostContext = context
          , runtimeHostAttribute = attribute
          , runtimeHostProject = profile ^. #project
          , runtimeHostZone = profile ^. #zone
          , runtimeHostInstanceName = profile ^. #instanceName
          , runtimeHostDestination = "deploy@" <> hostName
          , runtimeHostConfigurationDigest = InventoryDigest.contentDigest (flake <> hostModule)
          , runtimeHostLockDigest = InventoryDigest.contentDigest lock
          , runtimeHostAgeKeyDigest = ageKeyDigest
          , runtimeHostAccepted = accepted
          }
  mkHostAdapter <$> runtimeOps config

inventoryPulumiAdapter :: ActiveTarget -> PlatformWorkspace -> Resource.ContextBinding -> [ResourceInventory.ScopeDeclaration] -> [InventoryCloud.NativeRegistration] -> IO InventoryAdapter.Adapter
inventoryPulumiAdapter = inventoryPulumiAdapterWithCollections [] Map.empty

inventoryPulumiAdapterWithCollections :: [Text] -> Map.Map Text Resource.PhysicalIdentity -> ActiveTarget -> PlatformWorkspace -> Resource.ContextBinding -> [ResourceInventory.ScopeDeclaration] -> [InventoryCloud.NativeRegistration] -> IO InventoryAdapter.Adapter
inventoryPulumiAdapterWithCollections collected collectingPhysical active workspace binding scopes registrations = do
  unless (null collected) (requireCloudCollectionProtocol workspace)
  stateRoot <- nagareStateDir
  stackConfig <- contextStackConfigPath (active ^. #contextName)
  stackName <- either dieT pure (Resource.mkName (contextNameText (active ^. #contextName)))
  payloadDigest <- either dieT pure (Resource.mkContentDigest (workspace ^. #digest))
  let profile = active ^. #profile
      context = contextNameText (active ^. #contextName)
      pulumiEnvironment = pulumiEnvFor stateRoot context profile
      cloudOwner =
        either
          (error . T.unpack)
          (\owner -> owner)
          (Resource.mkScopeId Resource.Platform "cloud")
      hasCloudScope = any ((== cloudOwner) . ResourceInventory.scopeId) scopes
  allRegistrations <-
    if profile ^. #mode == Cloud && hasCloudScope
      then do
        (catalogBytes, loadedCatalog) <- loadCloudCatalog workspace
        ActivePosture {posture = ingressPosture, retainedDnsName = retained} <- activePosture active
        let rawCatalog = if ingressPosture ^. #webRules == WebRulesAbsent then InventoryCloud.withTunnelPerimeter retained loadedCatalog else loadedCatalog
        imageLink <-
          foundationImageLink
            active
            (concatMap ResourceInventory.declarations (concatMap ResourceInventory.scopeBundles scopes))
        catalog <-
          either
            dieT
            pure
            ( Right . InventoryCloud.withForgeVerifier (foundationForgeDeclared active scopes) . InventoryCloud.withCsiSnapshots (csiCloudDeclared (foundationCsiPhase active scopes))
                =<< InventoryCloud.withAppBuckets (catalogAppBucketGrants (cloudAppBuckets scopes))
                =<< InventoryCloud.withContentDomains (map contentDomainSlug (servedContentDomains profile ingressPosture))
                =<< InventoryCloud.withDelegatedDeployers
                  (map (^. #name) (cloudDelegatedDeployers profile scopes))
                  ( InventoryCloud.withCloudInstanceName
                      (either (error . T.unpack) (\name -> name) (Resource.mkName (profile ^. #instanceName)))
                      rawCatalog
                  )
            )
        bookkeeping <-
          either
            dieT
            pure
            ( InventoryCloud.cloudBookkeepingRegistrations
                stackName
                (profile ^. #nixCacheEnabled)
                (isJust imageLink)
                (profile ^. #cdnEnabled)
                (profile ^. #adminApiEnabled)
                (profile ^. #lifecycleEventsEnabled)
                catalog
                (InventoryDigest.contentDigest catalogBytes)
                registrations
            )
        pure (registrations <> bookkeeping)
      else pure registrations
  let ordinaryDeclarationBundle =
        InventoryCloud.encodeRegistrationBundle
          (binding ^. #identity)
          (binding ^. #project)
          stackName
          (map ResourceInventory.scopeId scopes)
          allRegistrations
  declarationBundle <-
    if null collected
      then pure ordinaryDeclarationBundle
      else either dieT pure (encodeCloudCollectionBundle ordinaryDeclarationBundle collected)
  let config =
        PulumiRuntimeConfig
          { runtimeContext = context
          , runtimeProject = profile ^. #project
          , runtimeStack = pulumiEnvironment ^. #stack
          , runtimeBackend = pulumiEnvironment ^. #backendUrl
          , runtimePayloadId = workspace ^. #payloadId
          , runtimePayloadDigest = payloadDigest
          , runtimePulumiExecutable = "pulumi"
          , runtimePulumiDirectory = workspace ^. #pulumiDir
          , runtimeStackConfig = stackConfig
          , runtimeDeclarationBundle = declarationBundle
          , runtimeRegistrations = allRegistrations
          , runtimeCollectionPhysical = collectingPhysical
          }
      -- EP-299: with the disk CSI driver declared, no cloud change may detach a disk.
      withDiskGuard = case attachmentRegistrations allRegistrations of
        Just (vm, dataDisk)
          | csiCloudDeclared (foundationCsiPhase active scopes) ->
              guardAttachedDisks
                DiskAttachmentGuard
                  { instanceMember = vm
                  , dataDiskMember = dataDisk
                  , readInstance =
                      gcloudCapture
                        realGcloudRunner
                        ["compute", "instances", "describe", T.unpack (profile ^. #instanceName), "--zone=" <> T.unpack (profile ^. #zone), "--project=" <> T.unpack (profile ^. #project), "--format=json"]
                  }
        _ -> id
  pure (mkPulumiAdapter allRegistrations (withDiskGuard (mkPulumiRuntimeOps config)))
