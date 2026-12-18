-- | Application / Inputs. Executable-private CLI boundary.
module Nagare.Cli.Application.Inputs
  ( acceptedTaskAppDatabaseBindings
  , boundAppDatabases
  , carryServiceIdentity
  , parseHookEffects
  , reviewedStandaloneDatabases
  , standaloneServiceTransfer
  , stoppedOwnDeploy
  , validateInlinePreviewAdoption
  , validateInlineReleaseAdoption
  , verifyServiceTransfer
  )
where

import Data.ByteString (ByteString)
import Data.Containers.ListUtils (nubOrd)
import Data.Generics.Labels ()
import Data.List (find, sort)
import Data.Map (Map)
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Dsl.Application (Application (..))
import Nagare.Dsl.KeySet.Binding (KeySetBinding)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Task (Task)
import Nagare.Dsl.Types
  ( AppDatabaseBinding
  , AppDatabaseName
  , AppDatabaseReaderRef
  , BucketBinding
  , DatabaseName
  , ServiceName
  , databaseNameText
  , mkServiceName
  , serviceNameText
  )
import Nagare.Inventory.Application
  ( DatabaseBinding
  , acceptedAppDatabaseBindings
  , acceptedAppDatabaseReaderBindings
  , acceptedAppDatabaseTaskBindings
  , acceptedBucketBindings
  , acceptedDatabaseBindings
  , acceptedKeySetBindings
  , hookScopeMembers
  , ownStoppedDeploy
  )
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.Lifecycle qualified as InventoryLifecycle
import Nagare.Inventory.Plan qualified as InventoryPlan
import Nagare.Inventory.Status qualified as InventoryStatus
import Nagare.Inventory.Store qualified as InventoryStore
import Nagare.Resource.Application qualified as ResourceApplication
import Nagare.Resource.Database qualified as ResourceDatabase
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Types qualified as Resource
import Nagare.Target (ActiveTarget)

-- Resolve hook effects against the loaded application before composing the
-- review. Application-owned databases can be named without guessing their IDs.
parseHookEffects :: Application -> [String] -> [String] -> Either Text (Map Text [Resource.ResourceId])
parseHookEffects app affected stateless = do
  rows <- traverse parseAffected affected
  bare <- traverse (mkServiceName . T.pack) stateless
  let bareNames = map serviceNameText bare
      affectedNames = map fst rows
  unless
    ( length bareNames == Set.size (Set.fromList bareNames)
        && Set.null
          ( Set.intersection
              (Set.fromList bareNames)
              (Set.fromList affectedNames)
          )
    )
    (Left "hook effect declarations repeat a task or conflict with --hook-no-data-effects")
  pure
    ( Map.union
        (Map.fromList [(name, []) | name <- bareNames])
        ( Map.map
            sort
            ( Map.fromListWith
                (<>)
                [(name, [resource]) | (name, resource) <- rows]
            )
        )
    )
  where
    parseAffected value = case T.breakOn "=" (T.pack value) of
      (task, rest) | not (T.null task) && not (T.null rest) -> do
        name <- mkServiceName task
        resource <- case T.stripPrefix "database:" (T.drop 1 rest) of
          Nothing -> Resource.mkResourceId (T.drop 1 rest)
          Just databaseName -> do
            database <-
              maybe
                (Left "--hook-affects names an undeclared application database")
                Right
                (find ((== databaseName) . databaseNameText . (^. #name)) (app ^. #databases))
            owner <- ResourceApplication.applicationScopeId app
            role <- Resource.mkName "statefulset"
            ResourceDatabase.databaseResourceId owner role database
        pure (serviceNameText name, resource)
      _ -> Left "--hook-affects needs TASK=database:NAME or TASK=RESOURCE-ID"

-- | Database engine and credential authority come from the accepted private
-- review, never from a live name lookup or an independently supplied config.
-- The workload's bindings are keyed by its name and each task's by the task's
-- (EP-259), each resolved against @owners@ for its own name.
reviewedStandaloneDatabases ::
  ActiveTarget ->
  ResourceInventory.ScopeSnapshot ->
  Resource.ResourceId ->
  Text ->
  [DatabaseName] ->
  [AppDatabaseBinding] ->
  ServiceName ->
  [AppDatabaseReaderRef] ->
  [BucketBinding] ->
  [KeySetBinding] ->
  [Task] ->
  IO (Map ServiceName (Map DatabaseName DatabaseBinding))
reviewedStandaloneDatabases active snapshot cluster namespaceName names appBindings consumer readerRefs buckets keySets tasks
  | null names && null appBindings && null readerRefs && null buckets && null keySets && all (\task -> null (task ^. #appDatabases) && null (task ^. #buckets) && null (task ^. #keySets)) tasks = pure Map.empty
  | otherwise = do
      store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
      history <- InventoryPlan.loadInventoryHistory store >>= either (dieT . T.pack . show) pure
      inventory <-
        either
          (dieT . T.pack . show)
          pure
          (ResourceInventory.composeSnapshot snapshot)
      (native, _) <-
        InventoryStatus.loadAcceptedNative store history inventory
          >>= either dieT pure
      direct <- either dieT pure (acceptedDatabaseBindings snapshot native cluster namespaceName names)
      -- EP-202: app databases bind their runtime credential, or their migration
      -- credential for a workload the declaration names as an owner (EP-208).
      apps <- either dieT pure (acceptedAppDatabaseBindings snapshot native cluster namespaceName consumer (boundAppDatabases appBindings))
      -- EP-206: a reader binds its own credential, for a declared consumer only.
      readers <- either dieT pure (acceptedAppDatabaseReaderBindings snapshot native cluster namespaceName consumer readerRefs)
      unless (Map.disjoint direct apps && Map.disjoint (Map.union direct apps) readers) (dieT "a workload names one database twice across databases, appDatabases and appDatabaseReaders")
      -- EP-283: a bucket binds only for a workload its accepted declaration grants.
      bound <- either dieT pure (acceptedBucketBindings snapshot native cluster namespaceName consumer buckets)
      -- EP-286: a key set binds only when one of that name is accepted in the namespace.
      signing <- either dieT pure (acceptedKeySetBindings snapshot native namespaceName consumer keySets)
      taskBindings <- either dieT pure (acceptedTaskAppDatabaseBindings snapshot native cluster namespaceName tasks)
      pure (Map.insert consumer (Map.unions [direct, apps, readers, bound, signing]) taskBindings)

-- | Each task's app database bindings (EP-259), resolved against @owners@ for
-- the task's own name, and its bucket bindings (EP-283), resolved against the
-- bucket's grants for the task's own name; a task without bindings has no entry.
acceptedTaskAppDatabaseBindings ::
  ResourceInventory.ScopeSnapshot ->
  Map Resource.ResourceId (ResourceInventory.ManagedResource, ByteString) ->
  Resource.ResourceId ->
  Text ->
  [Task] ->
  Either Text (Map ServiceName (Map DatabaseName DatabaseBinding))
acceptedTaskAppDatabaseBindings snapshot native cluster namespaceName tasks =
  Map.fromList
    <$> sequence
      [ (task ^. #name,)
          <$> ( (\a b c -> Map.unions [a, b, c])
                  <$> acceptedAppDatabaseTaskBindings snapshot native cluster namespaceName (task ^. #name) (boundAppDatabases (task ^. #appDatabases))
                  <*> acceptedBucketBindings snapshot native cluster namespaceName (task ^. #name) (task ^. #buckets)
                  <*> acceptedKeySetBindings snapshot native namespaceName (task ^. #name) (task ^. #keySets)
              )
      | task <- tasks
      , not (null (task ^. #appDatabases) && null (task ^. #buckets) && null (task ^. #keySets))
      ]

-- | The distinct app databases a list of bindings names.
boundAppDatabases :: [AppDatabaseBinding] -> [AppDatabaseName]
boundAppDatabases = nubOrd . map (^. #name)

validateInlineReleaseAdoption ::
  ResourceInventory.ScopeDeclaration -> Text -> InventoryLifecycle.AdoptionInput -> IO ()
validateInlineReleaseAdoption scope releaseName proposal = do
  let releaseMembers =
        [ member
        | bundle <- ResourceInventory.scopeBundles scope
        , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
        , case member ^. #address of
            Resource.Kubernetes _ "" kind _ name ->
              Resource.nameText kind == "configmap"
                && Resource.nameText name == releaseName
            _ -> False
        ]
      managedIds =
        Set.fromList
          [ member ^. #identity
          | bundle <- ResourceInventory.scopeBundles scope
          , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
          ]
      proposed = InventoryLifecycle.adoptionTargets proposal
  releaseMember <- case releaseMembers of
    [member] -> pure member
    _ -> dieT "legacy import has no unique release-history declaration"
  unless
    ( all
        ( \target ->
            InventoryLifecycle.adoptionResource target `Set.member` managedIds
              && isNothing (InventoryLifecycle.adoptionPreviousOwner target)
        )
        proposed
    )
    (dieT "legacy release import can adopt only unowned resources in the selected deploy scope")
  unless
    (any ((== releaseMember ^. #identity) . InventoryLifecycle.adoptionResource) proposed)
    ( dieT
        ( "legacy import proposal must adopt the unowned release resource "
            <> Resource.resourceIdText (releaseMember ^. #identity)
        )
    )

validateInlinePreviewAdoption ::
  ResourceInventory.ScopeDeclaration -> InventoryLifecycle.AdoptionInput -> IO ()
validateInlinePreviewAdoption scope proposal = do
  let managedIds =
        Set.fromList
          [ member ^. #identity
          | bundle <- ResourceInventory.scopeBundles scope
          , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
          ]
      proposed = InventoryLifecycle.adoptionTargets proposal
      targetIds = map InventoryLifecycle.adoptionResource proposed
  unless
    ( not (null proposed)
        && Set.size (Set.fromList targetIds) == length proposed
        && all
          ( \target ->
              InventoryLifecycle.adoptionResource target `Set.member` managedIds
                && isNothing (InventoryLifecycle.adoptionPreviousOwner target)
          )
          proposed
    )
    (dieT "preview adoption can target only distinct unowned resources in its selected scope")

-- | The store's stopped transaction and its review, when that review is a
-- deploy of this application alone ('ownStoppedDeploy'). A new deploy of the
-- application ends it through the ordinary close, so recovering from a failed
-- pre-deploy hook is deploying again.
stoppedOwnDeploy :: ActiveTarget -> Resource.ScopeId -> IO (Maybe (Text, Text))
stoppedOwnDeploy active app = do
  store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
  current <- InventoryStore.readHead store >>= either (dieT . T.pack . show) pure
  case current >>= InventoryStore.headActiveTransaction of
    Nothing -> pure Nothing
    Just transaction -> case T.stripPrefix "tx-" transaction >>= either (const Nothing) Just . Resource.mkContentDigest of
      Nothing -> pure Nothing
      Just review -> do
        loaded <- InventoryPlan.loadPublishedReview store review
        history <- InventoryPlan.loadInventoryHistory store
        pure $ case (loaded, history) of
          (Right bundle, Right accepted)
            | let document = InventoryPlan.reviewBundleDocument bundle
            , ownStoppedDeploy app (hookScopeMembers (InventoryPlan.historyAccepted accepted) (map snd (Map.elems (InventoryPlan.historyRetained accepted)))) (InventoryPlan.reviewBaseRevisions document) (InventoryPlan.reviewDesiredRevisions document) ->
                Just (transaction, Resource.digestText review)
          _ -> Nothing

-- Select either the existing standalone owner for the one-time review or
-- the identity origin persisted in an already transferred Application scope.
standaloneServiceTransfer ::
  Bool ->
  ResourceInventory.ScopeSnapshot ->
  Resource.ScopeId ->
  Application ->
  Either Text (Maybe ResourceInventory.ScopeDeclaration, Maybe Resource.ScopeId)
standaloneServiceTransfer transferring snapshot owner app
  | transferring = do
      when (Map.member owner accepted) (Left "transfer requires an unused Application scope")
      service <- maybe (Left "transfer requires a standalone Service declaration") Right (app ^. #service)
      unless
        ( app ^. #name == service ^. #name
            && isNothing (app ^. #logicalKey)
            && isNothing (service ^. #logicalKey)
            && null (app ^. #workers)
            && null (app ^. #tasks)
            && null (app ^. #databases)
            && null (service ^. #volumes)
            && isNothing (service ^. #cdn)
        )
        (Left "transfer supports one same-named Service and its routes, without attached data, workers or hooks")
      standalone <- Resource.mkScopeId Resource.Standalone ("service-" <> serviceNameText (service ^. #name))
      previous <- maybe (Left "transfer source is not an accepted standalone Service scope") (Right . snd) (Map.lookup standalone accepted)
      pure (Just previous, Just standalone)
  | otherwise = do
      let previousIdentity = do
            (_, currentScope) <- Map.lookup owner accepted
            Map.lookup standaloneIdentityKey (ResourceInventory.scopeOverrides currentScope)
      identityScope <- traverse (Resource.mkScopeId Resource.Standalone) previousIdentity
      pure (Nothing, identityScope)
  where
    accepted = ResourceInventory.snapshotScopes snapshot

carryServiceIdentity :: Maybe Resource.ScopeId -> ResourceInventory.ScopeDeclaration -> ResourceInventory.ScopeDeclaration
carryServiceIdentity Nothing scope = scope
carryServiceIdentity (Just origin) scope =
  ResourceInventory.withScopeOverrides
    (Map.insert standaloneIdentityKey (Resource.nameText (Resource.scopeName origin)) (ResourceInventory.scopeOverrides scope))
    scope

standaloneIdentityKey :: Text
standaloneIdentityKey = "standaloneServiceIdentity"

verifyServiceTransfer ::
  ResourceInventory.ScopeSnapshot ->
  InventoryPlan.InventoryHistory ->
  ResourceInventory.ScopeDeclaration ->
  ResourceInventory.ScopeDeclaration ->
  Either Text InventoryLifecycle.AdoptionInput
verifyServiceTransfer snapshot history desired previous = do
  let bundles = ResourceInventory.scopeBundles
      owned scope =
        Map.fromList
          [ (member ^. #identity, member)
          | bundle <- bundles scope
          , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
          ]
      old = owned previous
      new = owned desired
      routes = concatMap ResourceInventory.contributions . bundles
      shape member =
        member
          & #owner
          .~ ResourceInventory.scopeId previous
          & #source
          .~ Resource.SourceLocation "" ""
          & #dependencies
          %~ (Set.toAscList . Set.fromList)
      incarnation resource =
        maybe
          (Left ("transfer has no recorded incarnation for " <> Resource.resourceIdText resource))
          Right
          (Map.lookup resource (InventoryStore.headIncarnations (InventoryPlan.historyHead history)))
      allowed member = case member ^. #address of
        Resource.Kubernetes _ "serving.knative.dev" kind (Just _) _ ->
          Resource.nameText kind `elem` ["service", "domainmapping"]
        Resource.Kubernetes _ "" kind (Just _) name ->
          Resource.nameText kind == "configmap" && "nagare-app-deployments-" `T.isPrefixOf` Resource.nameText name
        _ -> False
  unless
    ( Map.map shape old == Map.map shape new
        && not (Map.null old)
        && all allowed (Map.elems old)
        && routes previous == routes desired
    )
    (Left "transfer must keep the existing Service, DomainMappings, release history and protected routes")
  targets <-
    traverse
      ( \member -> do
          uid <- incarnation (member ^. #identity)
          pure
            ( InventoryLifecycle.AdoptionTarget
                (member ^. #identity)
                (member ^. #address)
                uid
                (Just (ResourceInventory.scopeId previous))
                False
            )
      )
      (Map.elems old)
  pure (InventoryLifecycle.AdoptionInput "." (ResourceInventory.snapshotBinding snapshot) targets)
