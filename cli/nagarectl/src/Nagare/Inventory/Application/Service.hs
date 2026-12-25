-- | Service responsibilities; internal implementation behind Nagare.Inventory.Application.
module Nagare.Inventory.Application.Service
  ( compileApplicationService
  , compileApplicationServiceWithAccess
  , compileStandaloneService
  , compileStandaloneServiceWithBrokers
  , compileStandaloneServiceWithDependencies
  , compileStandaloneServiceWithRelease
  , compileStandaloneServiceWithReleaseAndBuild
  )
where

import Data.Aeson (Value)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Yaml qualified as Yaml
import Nagare.Access.Resolve
  ( backendConfigMapNamespace
  , isUnderBaseDomain
  , mkBaseDomain
  , mkPublicHost
  )
import Nagare.App.Deploy (RolloutEnv, renderServiceObjects)
import Nagare.Deploy.Host (HostShape (NestedHosts))
import Nagare.Dsl.Access (AccessRole (..))
import Nagare.Dsl.Application (Application (..), mkApplication)
import Nagare.Dsl.Broker (BrokerName, TopicName)
import Nagare.Dsl.Config (encodeDeployment)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (pvcName)
import Nagare.Dsl.Task (requireScheduled)
import Nagare.Dsl.Types
  ( DatabaseName
  , Deployment
  , DomainTls (AutomaticTls, SuppliedTlsSecret)
  , SecretName
  , VolumeName
  , domainText
  , namespaceText
  , serviceNameText
  , volumeNameText
  )
import Nagare.Dsl.Types qualified as Dsl
import Nagare.Env.Generated (mergeGenerated)
import Nagare.Inventory.Application.Environment
  ( cloudBucketIdentity
  , databaseDependencies
  , runtimeSecretNames
  , runtimeSecretNamesWithBuild
  , secretDependency
  , standaloneBrokerEnvironment
  , standaloneDatabaseEnvironment
  , stripBuildSecretEnv
  , workloadDatabaseNames
  )
import Nagare.Inventory.Application.Policy (configDigestOf)
import Nagare.Inventory.Application.Release
  ( compileApplicationRelease
  , standaloneReleaseApplication
  )
import Nagare.Inventory.Application.Tasks (compileTaskMembers)
import Nagare.Inventory.Application.Types
  ( AccessBinding (..)
  , DatabaseBinding (..)
  )
import Nagare.Inventory.CsiVolume (volumeStorageDependencies)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.ProtectedRoute (ProtectedRoute (..), ProtectedRoutes (..), composeProtectedRoutes, protectedHosts)
import Nagare.Inventory.TunnelRoute (checkTunnelRoutes, defaultHostClaims)
import Nagare.Resource.Application
  ( applicationScopeId
  , deploymentResourceId
  , domainMappingResourceId
  , volumeResourceId
  )
import Nagare.Resource.Inventory
  ( Declaration (Managed)
  , ManagedResource (aliases, dependencies)
  , ResourceBundle (ResourceBundle, declarations)
  , ScopeDeclaration
  , claimsOf
  , mkScopeDeclaration
  , scopeBundles
  , withScopeConfigDigest
  )
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
  ( DataPolicy (Durable, Stateless)
  , LifecyclePolicy (DeleteWhenUnreferenced, Retain)
  , RecoveryIntent
  , Sensitivity (Private)
  )
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
  ( InventoryError
  , ProviderAddress (Hostname, Kubernetes)
  , ResourceId
  , ScopeId
  , ScopeKind (Standalone)
  , SourceLocation (path)
  , inventoryError
  , kubernetesAddress
  , mkName
  , nameText
  , scopeKind
  )
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Static.Release (StaticRelease, StaticReleaseLog)
import Nagare.Target.Kinds (hostShapeFor)

-- | The service, its volume claims, and automatic-TLS domain mappings, all
-- bound to the same render used by preview. Supplied TLS needs an explicit
-- capability dependency and refuses until that witness is available.
compileApplicationService ::
  Application ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileApplicationService app rollout cluster namespaceId imageId recoveryByVolume tlsSecrets envSecrets source = do
  compileApplicationServiceWithAccess
    Nothing
    Nothing
    app
    rollout
    cluster
    namespaceId
    imageId
    recoveryByVolume
    tlsSecrets
    envSecrets
    source

compileApplicationServiceWithAccess ::
  Maybe AccessBinding ->
  Maybe ScopeId ->
  Application ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileApplicationServiceWithAccess accessBinding identityScope app rollout cluster namespaceId imageId recoveryByVolume tlsSecrets envSecrets source = do
  _ <- first invalid (mkApplication app)
  owner <- first invalid (applicationScopeId app)
  original <- maybe (Left (invalid "application has no web service")) Right (app ^. #service)
  case (app ^. #access, original ^. #access) of
    (Just appPolicy, Just servicePolicy)
      | appPolicy /= servicePolicy ->
          Left (invalid "application and Service access policies disagree")
    _ -> pure ()
  let effectiveAccess = (app ^. #access) <|> (original ^. #access)
      service = original & #access .~ effectiveAccess
  unless
    (isJust effectiveAccess == isJust accessBinding)
    (Left (invalid "application access requires exactly its accepted auth binding"))
  databasePrerequisites <- databaseDependencies app owner (service ^. #databases) invalid
  compileServiceMembers
    owner
    (fromMaybe owner identityScope)
    service
    rollout
    cluster
    namespaceId
    imageId
    databasePrerequisites
    recoveryByVolume
    tlsSecrets
    envSecrets
    accessBinding
    source
  where
    invalid message =
      inventoryError "invalid-application-service" message
        & #sources
        .~ [source]
        & (:| [])

-- | A separately owned web Service uses the same exact native binding as an
-- application service. It carries no application database or shared policy
-- authority; callers must supply the accepted namespace and image identities.
compileStandaloneService ::
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneService owner service rollout cluster namespaceId imageId recovery tlsSecrets envSecrets source =
  compileStandaloneServiceWithBrokers
    owner
    service
    rollout
    cluster
    namespaceId
    imageId
    recovery
    tlsSecrets
    envSecrets
    Map.empty
    source

compileStandaloneServiceWithBrokers ::
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  Map BrokerName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneServiceWithBrokers owner service rollout cluster namespaceId imageId recovery tlsSecrets envSecrets brokerServices =
  compileStandaloneServiceWithDependencies
    owner
    service
    rollout
    cluster
    namespaceId
    imageId
    recovery
    tlsSecrets
    envSecrets
    brokerServices
    Map.empty
    Map.empty
    Nothing

compileStandaloneServiceWithDependencies ::
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  Map BrokerName Declaration ->
  Map BrokerName (Map TopicName Declaration) ->
  Map Dsl.ServiceName (Map DatabaseName DatabaseBinding) ->
  Maybe AccessBinding ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneServiceWithDependencies owner service rollout cluster namespaceId imageId recovery tlsSecrets envSecrets brokerServices brokerTopics consumerBindings accessBinding source = do
  unless
    (scopeKind owner == Standalone)
    (Left (invalid "standalone service requires a standalone scope"))
  unless
    ( rollout ^. #appName == serviceNameText (service ^. #name)
        && rollout ^. #namespace == namespaceText (service ^. #namespace)
        && Map.null (rollout ^. #appEnv)
    )
    (Left (invalid "standalone rollout identity, namespace, or environment differs from its service"))
  -- EP-259: the Deployment's bindings are resolved for its name, each task's for the task's.
  unless
    (all (\task -> task ^. #name /= service ^. #name || null (task ^. #appDatabases)) (service ^. #tasks))
    (Left (invalid "a task that binds an app database needs a name other than its Deployment's"))
  -- EP-269: a Service's task never runs as a pre-deploy hook.
  mapM_ (first invalid . requireScheduled) (service ^. #tasks)
  let databaseBindings = Map.findWithDefault Map.empty (service ^. #name) consumerBindings
  databaseNames <- first invalid (workloadDatabaseNames (service ^. #env) (service ^. #databases) (service ^. #appDatabases) (service ^. #appDatabaseReaders) (service ^. #buckets) (service ^. #keySets))
  (databaseEnv, databaseIds, databaseSecrets) <-
    standaloneDatabaseEnvironment
      cluster
      (service ^. #namespace)
      databaseNames
      (service ^. #appDatabases)
      databaseBindings
      invalid
  (brokerEnv, brokerIds) <-
    standaloneBrokerEnvironment
      cluster
      (namespaceText (service ^. #namespace))
      (service ^. #brokers)
      brokerServices
      brokerTopics
      invalid
  -- EP-284: a cloud bucket binding runs the service as its grant's account with the identity mount.
  identity <- first invalid (cloudBucketIdentity (service ^. #serviceAccount) databaseBindings)
  let service' =
        service
          & #serviceAccount
          %~ maybe id (const . Just . fst) identity
          & #env
          %~ mergeGenerated (mergeGenerated brokerEnv databaseEnv)
          & #brokers
          .~ []
          & #databases
          .~ []
          & #appDatabases
          .~ []
  requiredEnvSecrets <-
    first
      invalid
      ( runtimeSecretNames
          ( Map.elems (service' ^. #env)
              <> concatMap (Map.elems . (^. #env)) (service ^. #tasks)
          )
      )
  unless
    ( Map.keysSet envSecrets
        == Set.fromList requiredEnvSecrets
          `Set.difference` Map.keysSet databaseSecrets
    )
    (Left (invalid "standalone runtime Secret environment requires exactly its typed dependencies"))
  let allSecrets = Map.union databaseSecrets envSecrets
  (bundle, native) <-
    compileServiceMembers
      owner
      owner
      service'
      (maybe rollout (\(_, mount) -> rollout & #platformMounts %~ Map.insertWith (<>) (serviceNameText (service ^. #name)) [mount]) identity)
      cluster
      namespaceId
      imageId
      databaseIds
      recovery
      tlsSecrets
      allSecrets
      accessBinding
      source
  (taskBundle, taskNative) <-
    compileTaskMembers
      owner
      (service ^. #tasks)
      (Map.delete (service ^. #name) consumerBindings)
      rollout
      cluster
      namespaceId
      imageId
      allSecrets
      source
  let addBrokerEdges resource = case resource ^. #address of
        Kubernetes _ "serving.knative.dev" kind _ _
          | nameText kind == "service" ->
              resource & #dependencies %~ (<> map OrderedAfter brokerIds)
        _ -> resource
      updatedBundle =
        bundle
          & #declarations
          %~ map
            ( \case
                Managed resource -> Managed (addBrokerEdges resource)
                declaration -> declaration
            )
      updatedNative = Map.map (\(resource, bytes) -> (addBrokerEdges resource, bytes)) native
      allNative = Map.union updatedNative taskNative
  unless
    (Map.size allNative == Map.size native + Map.size taskNative)
    (Left (invalid "standalone Service and tasks share a resource identity"))
  configDigest <- first invalid (configDigestOf (encodeDeployment service))
  scope <- withScopeConfigDigest configDigest <$> mkScopeDeclaration owner [updatedBundle, taskBundle]
  pure (scope, allNative)
  where
    invalid message =
      inventoryError "invalid-standalone-service" message
        & #scopes
        .~ [owner]
        & #sources
        .~ [source]
        & (:| [])

-- | The public reviewed Service route also owns the legacy per-Service
-- release-history object. The lower-level member compiler remains available
-- for component tests and callers that compose a larger scope themselves.
compileStandaloneServiceWithRelease ::
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  Map BrokerName Declaration ->
  Map BrokerName (Map TopicName Declaration) ->
  Map Dsl.ServiceName (Map DatabaseName DatabaseBinding) ->
  Maybe AccessBinding ->
  StaticReleaseLog ->
  StaticRelease ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneServiceWithRelease owner service rollout cluster namespaceId imageId recovery tlsSecrets envSecrets brokerServices brokerTopics databaseBindings accessBinding prior release source = do
  (workloads, workloadNative) <-
    compileStandaloneServiceWithDependencies
      owner
      service
      rollout
      cluster
      namespaceId
      imageId
      recovery
      tlsSecrets
      envSecrets
      brokerServices
      brokerTopics
      databaseBindings
      accessBinding
      source
  (releaseBundle, releaseNative) <-
    compileApplicationRelease
      (standaloneReleaseApplication service)
      rollout
      owner
      owner
      cluster
      namespaceId
      imageId
      (scopeBundles workloads)
      prior
      release
      source
  let bundles = scopeBundles workloads <> [releaseBundle]
      claims =
        [ claim
        | bundle <- bundles
        , declaration <- declarations bundle
        , (_, claim) <- NE.toList (claimsOf declaration)
        ]
      native = Map.union workloadNative releaseNative
  unless
    (Map.size native == Map.size workloadNative + Map.size releaseNative)
    (Left (invalid "standalone Service release shares a resource identity"))
  unless
    (length claims == Set.size (Set.fromList claims))
    (Left (invalid "standalone Service release claims another native address"))
  configDigest <- first invalid (configDigestOf (encodeDeployment service))
  scope <- withScopeConfigDigest configDigest <$> mkScopeDeclaration owner bundles
  pure (scope, native)
  where
    invalid message =
      inventoryError "invalid-standalone-service-release" message
        & #scopes
        .~ [owner]
        & #sources
        .~ [source]
        & (:| [])

compileStandaloneServiceWithReleaseAndBuild ::
  Set.Set SecretName ->
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  Map BrokerName Declaration ->
  Map BrokerName (Map TopicName Declaration) ->
  Map Dsl.ServiceName (Map DatabaseName DatabaseBinding) ->
  Maybe AccessBinding ->
  StaticReleaseLog ->
  StaticRelease ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneServiceWithReleaseAndBuild buildSecrets owner service rollout cluster namespaceId imageId recovery tlsSecrets envSecrets brokerServices brokerTopics databaseBindings accessBinding prior release source = do
  _ <-
    first
      invalid
      ( runtimeSecretNamesWithBuild
          buildSecrets
          ( Map.elems (service ^. #env)
              <> concatMap (Map.elems . (^. #env)) (service ^. #tasks)
          )
      )
  let runtimeService =
        service
          & #env
          %~ stripBuildSecretEnv
          & #tasks
          %~ map (\task -> task & #env %~ stripBuildSecretEnv)
  (scope, native) <-
    compileStandaloneServiceWithRelease
      owner
      runtimeService
      rollout
      cluster
      namespaceId
      imageId
      recovery
      tlsSecrets
      envSecrets
      brokerServices
      brokerTopics
      databaseBindings
      accessBinding
      prior
      release
      source
  digest <- first invalid (configDigestOf (encodeDeployment service))
  pure (withScopeConfigDigest digest scope, native)
  where
    invalid message =
      inventoryError "invalid-standalone-service-release" message
        & #scopes
        .~ [owner]
        & #sources
        .~ [source]
        & (:| [])

compileServiceMembers ::
  ScopeId ->
  ScopeId ->
  Deployment ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  [ResourceId] ->
  Map VolumeName RecoveryIntent ->
  Map SecretName Declaration ->
  Map SecretName Declaration ->
  Maybe AccessBinding ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileServiceMembers owner identityScope service rollout cluster namespaceId imageId databasePrerequisites recoveryByVolume tlsSecrets envSecrets accessBinding source = do
  unless
    (null (service ^. #brokers))
    (Left (invalid "service broker bindings require typed broker dependencies"))
  unless
    (service ^. #cdn == Nothing)
    (Left (invalid "service CDN requires a typed owner"))
  access <- case (service ^. #access, accessBinding) of
    (Nothing, Nothing) -> Right Nothing
    (Just policy, Just binding) -> Right (Just (policy, binding))
    _ -> Left (invalid "access intent requires exactly its accepted auth binding")
  domains <- case access of
    Nothing -> Right (service ^. #domains)
    Just _ ->
      first
        invalid
        ( protectedHosts
            (maybe NestedHosts (accessHostShape . snd) access)
            (serviceNameText (service ^. #name))
            (namespaceText (service ^. #namespace))
            (rollout ^. #baseDomain)
            (service ^. #domains)
        )
  first invalid (checkTunnelRoutes hostShape (rollout ^. #baseDomain) False (service ^. #domains))
  defaultClaims <-
    first
      invalid
      ( defaultHostClaims
          hostShape
          (serviceNameText (service ^. #name))
          (namespaceText (service ^. #namespace))
          (rollout ^. #baseDomain)
          domains
      )
  let renderedService = service & #domains .~ domains
  case service ^. #access of
    Just policy | policy ^. #role == AuthPortal -> do
      unless
        (length domains == 1)
        (Left (invalid "auth portal requires exactly one public hostname"))
      base <- first invalid (mkBaseDomain (rollout ^. #baseDomain))
      host <- case domains of
        [domain] -> first invalid (mkPublicHost (domainText (domain ^. #domain)))
        _ -> Left (invalid "auth portal requires exactly one public hostname")
      unless
        (isUnderBaseDomain base host)
        (Left (invalid "auth portal host must be under the rollout base domain"))
    _ -> pure ()
  let requiredTls =
        Set.fromList
          [ secret
          | domain <- service ^. #domains
          , SuppliedTlsSecret secret <- [domain ^. #tls]
          ]
  unless
    (Map.keysSet tlsSecrets == requiredTls)
    (Left (invalid "supplied TLS domains require exactly their typed Secret dependencies"))
  secretNames <-
    first
      invalid
      ( runtimeSecretNames
          (Map.elems (rollout ^. #appEnv) <> Map.elems (service ^. #env))
      )
  secretIds <-
    traverse
      ( first invalid
          . secretDependency
            cluster
            (rollout ^. #namespace)
            envSecrets
      )
      secretNames
  resource <- first invalid (deploymentResourceId identityScope (known "service") service)
  rendered <- first invalid (renderServiceObjects rollout renderedService)
  let volumes = service ^. #volumes
      (volumeRendered, serviceRendered) = splitAt (length volumes) rendered
  renderedServiceBytes <- case serviceRendered of
    ("service", manifest) : _ -> Right manifest
    _ -> Left (invalid "service renderer produced unexpected members")
  protected <-
    traverse
      ( \(policy, binding) ->
          first
            invalid
            ( composeProtectedRoutes
                binding
                policy
                cluster
                (rollout ^. #baseDomain)
                (service ^. #namespace)
                (service ^. #name)
                domains
                renderedServiceBytes
            )
      )
      access
  let serviceBytes = maybe renderedServiceBytes (^. #origin) protected
      accessIds = maybe [] (^. #prerequisites) protected
      domainRendered = drop 1 serviceRendered
  unless
    (length domainRendered == length domains && all ((== "service") . fst) domainRendered)
    (Left (invalid "service domain renderer produced unexpected members"))
  unless
    (length volumeRendered == length volumes && all ((== "service") . fst) volumeRendered)
    (Left (invalid "service volume renderer produced unexpected members"))
  volumeMembers <- traverse compileVolume (zip volumes (map snd volumeRendered))
  let volumeIds = map ((^. #identity) . fst) volumeMembers
  serviceMember <-
    first (\declaration -> if isJust protected then declaration else declaration {aliases = defaultClaims})
      <$> bindOne
        resource
        DeleteWhenUnreferenced
        Stateless
        (map OrderedAfter (namespaceId : imageId : volumeIds <> databasePrerequisites <> secretIds))
        source
        serviceBytes
  let routeBytes = maybe (map snd domainRendered) (map (^. #mapping) . (^. #routes)) protected
      contributions = maybe [] (map (^. #contribution) . (^. #routes)) protected
  domainMembers <- traverse (compileDomain accessIds resource) (zip domains routeBytes)
  let members = volumeMembers <> [serviceMember] <> domainMembers
      declarations = [Managed declaration | (declaration, _) <- members]
      native = Map.fromList [(declaration ^. #identity, member) | member@(declaration, _) <- members]
      bundle = ResourceBundle declarations [] [] contributions [] []
  _ <- mkScopeDeclaration owner [bundle]
  unless
    (Map.size native == length members)
    (Left (invalid "service members share an identity"))
  pure (bundle, native)
  where
    hostShape = hostShapeFor (rollout ^. #targetProfile . #ingress)
    known = either (error . T.unpack) id . mkName
    invalid message =
      single
        ( inventoryError "invalid-service-declaration" message
            & #sources
            .~ [source]
        )
    single errorValue = errorValue :| []
    compileVolume (volume, bytes) = do
      recovery <- case volume ^. #retention of
        Dsl.Retain ->
          Just
            <$> maybe
              (Left (invalid "retained service volume has no recovery intent"))
              Right
              (Map.lookup (volume ^. #name) recoveryByVolume)
        Dsl.Delete -> Right Nothing
      volumeId <- first invalid (volumeResourceId identityScope (known "service-pvc") volume)
      let volumeSource =
            source
              { path = path source <> "/volume/" <> volumeNameText (volume ^. #name)
              }
          lifecycle = if volume ^. #retention == Dsl.Retain then Retain else DeleteWhenUnreferenced
          dataPolicy = maybe Stateless Durable recovery
      member@(declaration, _) <-
        bindOne
          volumeId
          lifecycle
          dataPolicy
          (OrderedAfter namespaceId : volumeStorageDependencies cluster volume)
          volumeSource
          bytes
      expected <-
        first
          invalid
          ( kubernetesAddress
              cluster
              "v1"
              "PersistentVolumeClaim"
              (Just (rollout ^. #namespace))
              (pvcName (serviceNameText (service ^. #name)) (volumeNameText (volume ^. #name)))
          )
      unless
        (declaration ^. #address == expected)
        (Left (invalid "service volume render has an unexpected PVC address"))
      pure member
    compileDomain accessIds serviceId (domain, bytes) = do
      domainId <- first invalid (domainMappingResourceId identityScope domain)
      host <- first invalid (mkName (domainText (domain ^. #domain)))
      let domainSource =
            source
              { path = path source <> "/domain/" <> domainText (domain ^. #domain)
              }
      tlsPrerequisites <- case domain ^. #tls of
        AutomaticTls -> Right []
        SuppliedTlsSecret secretName -> do
          secretId <-
            first
              invalid
              ( secretDependency
                  cluster
                  (rollout ^. #namespace)
                  tlsSecrets
                  secretName
              )
          pure [secretId]
      let domainNamespace = if null accessIds then rollout ^. #namespace else backendConfigMapNamespace
          prerequisites = namespaceId : serviceId : tlsPrerequisites <> accessIds
      (declaration, native) <-
        bindOne
          domainId
          DeleteWhenUnreferenced
          Stateless
          (map OrderedAfter prerequisites)
          domainSource
          bytes
      expected <-
        first
          invalid
          ( kubernetesAddress
              cluster
              "serving.knative.dev/v1beta1"
              "DomainMapping"
              (Just domainNamespace)
              (domainText (domain ^. #domain))
          )
      unless
        (declaration ^. #address == expected)
        (Left (invalid "service domain render has an unexpected address"))
      pure (declaration {aliases = [Hostname host]}, native)
    bindOne resource lifecycle dataPolicy dependencies location bytes = do
      value <- first (invalid . T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
      canonical <- first invalid (canonicalValue value)
      (declaration, native) <-
        first
          single
          ( bindKubernetesObject
              KubernetesInput
                { resourceId = resource
                , ownerScope = owner
                , clusterId = cluster
                , inputObject = value
                , objectDigest = contentDigest canonical
                , lifecyclePolicy = lifecycle
                , inputDataPolicy = dataPolicy
                , inputSensitivity = Private
                , sourceLocation = location
                }
          )
      pure (declaration {dependencies = dependencies}, native)
