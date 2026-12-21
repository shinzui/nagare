-- | Tasks responsibilities; internal implementation behind Nagare.Inventory.Application.
module Nagare.Inventory.Application.Tasks
  ( compileApplicationHooks
  , ownStoppedDeploy
  , failedHookScopes
  , isHookScope
  , spentHookScope
  , hookScopeMembers
  , compileApplicationTasks
  , compileTaskMembers
  )
where

import Data.Aeson (Value)
import Data.ByteString (ByteString)
import Data.Containers.ListUtils (nubOrd)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Yaml qualified as Yaml
import Nagare.App.Deploy (RolloutEnv, renderTaskObjects)
import Nagare.Dsl.Application (Application (..), mkApplication)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Task (Task (..), mkTask, requireScheduled, taskResourceName)
import Nagare.Dsl.Types
  ( DatabaseName
  , SecretName
  , ServiceName
  , namespaceText
  , serviceNameText
  )
import Nagare.Inventory.Application.Environment
  ( reviewedTaskImages
  , runtimeSecretNames
  , secretDependency
  , taskDatabaseEnvironment
  )
import Nagare.Inventory.Application.Types (DatabaseBinding)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.TaskRun (jobFromCronJob)
import Nagare.Resource.Application
  ( applicationScopeId
  , taskResourceId
  )
import Nagare.Resource.Inventory
  ( Declaration (Managed)
  , DeclaredOperation (DeclaredOperation)
  , ManagedResource (dependencies)
  , OperationInput (ContentInput)
  , OperationKind (PreDeployHook)
  , ResourceBundle (ResourceBundle)
  , ScopeDeclaration
  , declarationId
  , declarations
  , mkScopeDeclaration
  , scopeBundles
  , withScopeConfigDigest
  , withScopeOverrides
  )
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
  ( DataPolicy (..)
  , LifecyclePolicy (..)
  , RecoveryClass (VerifyBeforeRetry)
  , Sensitivity (Private)
  )
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
  ( InventoryError
  , ResourceId
  , ScopeId
  , ScopeKind (Standalone)
  , SourceLocation (path)
  , digestText
  , inventoryError
  , kubernetesAddress
  , mintResourceId
  , mkLogicalKey
  , mkName
  , mkScopeId
  , nameText
  , resourceIdText
  , scopeIdText
  , scopeKind
  , scopeName
  )
import Nagare.Resource.Wire (canonicalValue)

-- | Bind scheduled CronJobs from the same resolved image/env render shown by
-- preview. Executing a hook remains a separate operation with effect proof.
compileApplicationTasks ::
  Application ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map SecretName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileApplicationTasks app rollout cluster namespaceId imageId envSecrets source = do
  _ <- first invalid (mkApplication app)
  -- EP-269: a release-only task compiles only as a pre-deploy hook.
  mapM_ (first invalid . requireScheduled) (app ^. #tasks)
  owner <- first invalid (applicationScopeId app)
  compileTaskMembers
    owner
    ( app ^. #tasks
        <> maybe [] (^. #tasks) (app ^. #service)
    )
    Map.empty
    rollout
    cluster
    namespaceId
    imageId
    envSecrets
    source
  where
    invalid message =
      inventoryError "invalid-application-task" message
        & #sources
        .~ [source]
        & (:| [])

-- | Bind each pre-deploy hook to a stable, independent per-tag scope. A new
-- tag leaves prior Jobs and completion proofs in accepted history. A hook's
-- Job is ordered after the app databases it binds (EP-259).
compileApplicationHooks ::
  Application ->
  ScopeId ->
  RolloutEnv ->
  Int ->
  Map ServiceName (Map DatabaseName DatabaseBinding) ->
  ResourceId ->
  Map ResourceId (ManagedResource, ByteString) ->
  Map T.Text [ResourceId] ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    ([ScopeDeclaration], Map ResourceId (ManagedResource, ByteString), [ResourceId])
compileApplicationHooks app appOwner rollout attempt taskBindings cluster taskNative effects source =
  go Nothing (app ^. #tasks)
  where
    invalid message =
      inventoryError "invalid-application-hook" message
        & #scopes
        .~ [appOwner]
        & #sources
        .~ [source]
        & (:| [])
    -- A first run keeps the tag's own names; a retry after a failed hook gets
    -- its own Job and scope, so the failed Job stays where it is.
    run
      | attempt > 1 = rollout ^. #effectiveTag <> "#attempt-" <> T.pack (show attempt)
      | otherwise = rollout ^. #effectiveTag
    tagSuffix = T.take 12 (digestText (contentDigest (TE.encodeUtf8 run)))
    go _ [] = Right ([], Map.empty, [])
    go previous (task : rest) = do
      cronRole <- first invalid (mkName "cronjob")
      cronId <- first invalid (taskResourceId appOwner cronRole task)
      (_, cronBytes) <-
        maybe
          (Left (invalid "pre-deploy hook has no reviewed CronJob"))
          Right
          (Map.lookup cronId taskNative)
      cronValue <-
        first
          (invalid . T.pack . show)
          (Yaml.decodeEither' cronBytes :: Either Yaml.ParseException Value)
      let taskName = serviceNameText (task ^. #name)
          cronName = taskResourceName taskName
          jobName =
            T.dropWhileEnd (== '-') (T.take 45 cronName)
              <> "-hook-"
              <> tagSuffix
          scopeSuffix =
            T.take
              40
              ( digestText
                  ( contentDigest
                      (TE.encodeUtf8 (resourceIdText cronId <> ":" <> run))
                  )
              )
      owner <- first invalid (mkScopeId Standalone ("app-hook-" <> scopeSuffix))
      key <- first invalid (mkLogicalKey "run")
      jobValue <-
        first
          invalid
          ( jobFromCronJob
              (Just (rollout ^. #appName))
              cronName
              (rollout ^. #namespace)
              jobName
              cronValue
          )
      canonical <- first invalid (canonicalValue jobValue)
      jobRole <- first invalid (mkName "job")
      proofRole <- first invalid (mkName "completion")
      let jobId = mintResourceId owner key jobRole
          proofId = mintResourceId owner key proofRole
      let hookSource = source {path = path source <> "/hook/" <> taskName}
      (bound, native) <-
        first
          (:| [])
          ( bindKubernetesObject
              KubernetesInput
                { resourceId = jobId
                , ownerScope = owner
                , clusterId = cluster
                , inputObject = jobValue
                , objectDigest = contentDigest canonical
                , lifecyclePolicy = DeleteWhenUnreferenced
                , inputDataPolicy = Stateless
                , inputSensitivity = Private
                , sourceLocation = hookSource
                }
          )
      expected <-
        first
          invalid
          ( kubernetesAddress
              cluster
              "batch/v1"
              "Job"
              (Just (rollout ^. #namespace))
              jobName
          )
      unless
        (bound ^. #address == expected)
        (Left (invalid "pre-deploy Job has an unexpected native address"))
      affected <-
        maybe
          (Left (invalid "pre-deploy hook lacks effect declaration"))
          Right
          (Map.lookup taskName effects)
      unless
        ( length affected == Set.size (Set.fromList affected)
            && jobId `notElem` affected
        )
        (Left (invalid "pre-deploy hook repeats an affected resource"))
      (_, databaseIds, databaseSecrets) <- taskDatabaseEnvironment cluster (rollout ^. #appEnv) (Map.findWithDefault Map.empty (task ^. #name) taskBindings) task invalid
      let member =
            bound
              { dependencies =
                  map
                    OrderedAfter
                    (nubOrd (cronId : map declarationId (Map.elems databaseSecrets) <> databaseIds <> affected <> maybe [] pure previous))
              }
          proof =
            DeclaredOperation
              proofId
              (jobId :| affected)
              [ContentInput (contentDigest native)]
              VerifyBeforeRetry
              PreDeployHook
          bundle = ResourceBundle [Managed member] [] [] [] [proof] []
      scope <-
        withScopeOverrides
          ( Map.fromList
              ( [ ("tag", rollout ^. #effectiveTag)
                , ("task", taskName)
                , ("affects", T.intercalate "," (map resourceIdText affected))
                ]
                  <> [("attempt", T.pack (show attempt)) | attempt > 1]
              )
          )
          . withScopeConfigDigest (contentDigest canonical)
          <$> mkScopeDeclaration owner [bundle]
      (laterScopes, laterNative, laterProofs) <- go (Just proofId) rest
      unless
        (Map.notMember jobId laterNative)
        (Left (invalid "pre-deploy hooks share a Job identity"))
      pure
        ( scope : laterScopes
        , Map.insert jobId (member, native) laterNative
        , proofId : laterProofs
        )

-- | Whether a review is a deploy of this application and nothing else: every
-- scope it changes is the application's own, or a pre-deploy hook scope whose
-- Job is ordered after a member of the application. Only then may a new
-- deploy of the application end the review's stopped transaction itself.
ownStoppedDeploy :: (Eq revision) => ScopeId -> (ScopeId -> [ManagedResource]) -> Map ScopeId revision -> Map ScopeId revision -> Bool
ownStoppedDeploy app members base desired = not (null changed) && all own changed
  where
    changed = Map.keys (Map.filterWithKey (\scope revision -> Map.lookup scope base /= Just revision) desired) <> Map.keys (Map.difference base desired)
    own scope = scope == app || hookScopeOf app scope (members scope)

-- | Whether a scope is a pre-deploy hook scope of this application: its Job is
-- ordered after a member of the application.
hookScopeOf :: ScopeId -> ScopeId -> [ManagedResource] -> Bool
hookScopeOf app scope members =
  isHookScope scope
    && or [(scopeIdText app <> "/") `T.isPrefixOf` resourceIdText after | member <- members, OrderedAfter after <- member ^. #dependencies]

-- | Whether a scope is a pre-deploy hook scope, of any application.
isHookScope :: ScopeId -> Bool
isHookScope scope = scopeKind scope == Standalone && "app-hook-" `T.isPrefixOf` nameText (scopeName scope)

-- | A scope's managed members as the store holds them: accepted, or retained
-- once a later deploy retired the scope.
hookScopeMembers :: Map ScopeId (revision, ScopeDeclaration) -> [ManagedResource] -> ScopeId -> [ManagedResource]
hookScopeMembers accepted retained scope =
  [member | Just (_, declaration) <- [Map.lookup scope accepted], bundle <- scopeBundles declaration, Managed member <- declarations bundle]
    <> filter ((== scope) . (^. #owner)) retained

-- | Whether an earlier deploy spent this hook scope without completing it: a
-- closed failed run left it accepted and unconverged, or a later deploy retired
-- it and its failed Job is retained under the scope's Job name. A deploy of the
-- same tag then runs its hooks under the next attempt.
spentHookScope :: (Eq revision) => Map ScopeId (revision, declaration) -> Map ScopeId revision -> [ScopeId] -> ScopeId -> Bool
spentHookScope accepted converged retainedOwners hook =
  maybe False (\(revision, _) -> Map.lookup hook converged /= Just revision) (Map.lookup hook accepted)
    || hook `elem` retainedOwners

-- | The application's hook scopes that a closed failed deploy left accepted and
-- unconverged, other than the ones this deploy declares. A deploy retires them,
-- retaining their Jobs, so a recovered application leaves no unconverged scope.
failedHookScopes :: (Eq revision) => ScopeId -> Map ScopeId (revision, ScopeDeclaration) -> Map ScopeId revision -> [ScopeId] -> [ScopeId]
failedHookScopes app accepted converged declared =
  [ scope
  | (scope, (revision, _)) <- Map.toList accepted
  , scope `notElem` declared
  , hookScopeOf app scope (hookScopeMembers accepted [] scope)
  , Map.lookup scope converged /= Just revision
  ]

compileTaskMembers ::
  ScopeId ->
  [Task] ->
  Map ServiceName (Map DatabaseName DatabaseBinding) ->
  RolloutEnv ->
  ResourceId ->
  ResourceId ->
  ResourceId ->
  Map SecretName Declaration ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileTaskMembers owner tasks taskBindings rollout cluster namespaceId imageId envSecrets source = do
  unless
    (all ((== rollout ^. #namespace) . namespaceText . (^. #namespace)) tasks)
    (Left (invalid "scheduled task namespace differs from rollout"))
  unless
    (all (maybe True ((== rollout ^. #appName) . serviceNameText) . (^. #app)) tasks)
    (Left (invalid "scheduled task references a different application"))
  unless
    (Map.keysSet taskBindings `Set.isSubsetOf` Set.fromList (map (^. #name) tasks))
    (Left (invalid "app database bindings name an undeclared task"))
  first
    invalid
    ( reviewedTaskImages
        tasks
        (rollout ^. #taggedAppImage)
        (rollout ^. #effectiveTag)
    )
  members <- traverse compileTask tasks
  let bundle = ResourceBundle (map (Managed . fst) members) [] [] [] [] []
      native = Map.fromList [(member ^. #identity, pair) | pair@(member, _) <- members]
  _ <- mkScopeDeclaration owner [bundle]
  unless
    (Map.size native == length members)
    (Left (invalid "scheduled tasks share an identity"))
  pure (bundle, native)
  where
    invalid message =
      inventoryError "invalid-scheduled-task" message
        & #sources
        .~ [source]
        & (:| [])
    compileTask declared = do
      _ <- first invalid (mkTask declared)
      -- EP-259: the bound app databases' variables join the task's env; the
      -- CronJob waits for their Secrets and members.
      (task, databaseIds, databaseSecrets) <-
        taskDatabaseEnvironment cluster (rollout ^. #appEnv) (Map.findWithDefault Map.empty (declared ^. #name) taskBindings) declared invalid
      secretNames <-
        first
          invalid
          ( runtimeSecretNames
              (Map.elems (rollout ^. #appEnv) <> Map.elems (task ^. #env))
          )
      secretIds <-
        traverse
          ( first invalid
              . secretDependency
                cluster
                (rollout ^. #namespace)
                (Map.union databaseSecrets envSecrets)
          )
          secretNames
      role <- first invalid (mkName "cronjob")
      resource <- first invalid (taskResourceId owner role task)
      rendered <- first invalid (renderTaskObjects rollout task)
      bytes <- case rendered of
        [("hook", manifest)] -> Right manifest
        _ -> Left (invalid "task renderer produced unexpected members")
      value <- first (invalid . T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
      canonical <- first invalid (canonicalValue value)
      let taskSource = source {path = path source <> "/task/" <> serviceNameText (task ^. #name)}
      (declaration, native) <-
        first
          (:| [])
          ( bindKubernetesObject
              KubernetesInput
                { resourceId = resource
                , ownerScope = owner
                , clusterId = cluster
                , inputObject = value
                , objectDigest = contentDigest canonical
                , lifecyclePolicy = DeleteWhenUnreferenced
                , inputDataPolicy = Stateless
                , inputSensitivity = Private
                , sourceLocation = taskSource
                }
          )
      expected <-
        first
          invalid
          ( kubernetesAddress
              cluster
              "batch/v1"
              "CronJob"
              (Just (rollout ^. #namespace))
              (taskResourceName (serviceNameText (task ^. #name)))
          )
      unless
        (declaration ^. #address == expected)
        (Left (invalid "task render has an unexpected CronJob address"))
      pure (declaration {dependencies = map OrderedAfter ([namespaceId, imageId] <> secretIds <> databaseIds)}, native)
