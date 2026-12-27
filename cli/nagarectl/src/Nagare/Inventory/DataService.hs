-- | A standalone database is an independently replaceable scope. Its native
-- members come from the complete typed database builder, including credentials
-- and the scheduled backup for retained data.
module Nagare.Inventory.DataService
  ( compileStandaloneDatabase
  , compileStandaloneBroker
  , standaloneRetirementScope
  , standaloneStatefulSetOwned
  , NativeDataKind (..)
  , dataCommandNativeOwned
  , databaseNativeOwned
  , brokerNativeOwned
  , brokerStatefulSetId
  , reviewBrokerDurability
  , brokerTopicChangeRequiresReview
  , RestartDecision (..)
  , compileStatefulSetRestart
  , compileStatefulSetRestartScope
  , compileBackupPruneRemovalScope
  , acceptedFoundationNamespace
  , acceptedAppNamespace
  )
where

import Control.Monad (foldM)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend)
import Nagare.Database.Backup (renderDbBackupCronJob, renderInventoryDbBackupCronJob, renderPreviousInventoryDbBackupCronJob, renderPreviousSignedInventoryDbBackupCronJob, renderUnpinnedInventoryDbBackupCronJob, renderUnstaggeredInventoryDbBackupCronJob)
import Nagare.Dsl.Broker (Broker (..), BrokerDurability (..), BrokerProvider (Redpanda), brokerDurability, brokerDurabilityToken, brokerNameText)
import Nagare.Dsl.Broker.Render (brokerPvcName, renderBroker, renderedBrokerDurability)
import Nagare.Dsl.Database (Database (..), dbSecretName, parseEngine)
import Nagare.Dsl.Database.Render (dbConfigMapName, dbPvcName)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (databaseNameText, namespaceText)
import Nagare.Inventory.Adapters.KubernetesStuckPod (PodBlock (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective)
import Nagare.Inventory.CsiCloudAccess (acceptedForgeNamespace)
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget), ScheduledProducer (..), compileDatabaseForBackend, renderScheduledProducer, scheduledProducer)
import Nagare.Inventory.DeployerDelegation (acceptedDelegatedNamespace)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Resource.Broker (brokerResourceId, compileBrokerTopics)
import Nagare.Resource.Database (DatabaseDirectInput (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy (DataPolicy (..), LifecyclePolicy (..), RecoveryIntent, Sensitivity (Private))
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

-- | Change only an accepted legacy backup schedule. Require its private bytes
-- to match the old renderer, so unfamiliar schedules need a full database review.
-- The target is the current signed producer at the context's recovery-point
-- objective; a current schedule at another preset is a known earlier schedule,
-- so changing the context objective is the same bounded CronJob-only update.
compileBackupPruneRemovalScope ::
  T.Text ->
  T.Text ->
  DatabaseBackupTarget ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileBackupPruneRemovalScope name namespaceName (DatabaseBackupTarget backend objective) accepted native = do
  let invalid message =
        inventoryError "invalid-backup-prune-removal" message
          & #scopes
          .~ [scopeId accepted]
          & (:| [])
      members =
        [ member
        | bundle <- scopeBundles accepted
        , Managed member <- declarations bundle
        ]
      atAddress group kind nativeName member = case member ^. #address of
        Kubernetes _ api resourceKind (Just ns) addressName ->
          api == group
            && nameText resourceKind == kind
            && nameText ns == namespaceName
            && nameText addressName == nativeName
        _ -> False
      backups = filter (atAddress "batch" "cronjob" ("nagare-dbbackup-" <> name)) members
      statefuls = filter (atAddress "apps" "statefulset" name) members
  unless
    (scopeKind (scopeId accepted) `elem` [Application, Standalone])
    (Left (invalid "backup schedule requires an accepted database scope"))
  backup <- case backups of
    [single] -> Right single
    _ -> Left (invalid "accepted scope has no unique backup CronJob at the selected address")
  stateful <- case statefuls of
    [single] -> Right single
    _ -> Left (invalid "accepted backup lacks its database StatefulSet")
  backupBytes <- acceptedBytes invalid backup
  statefulBytes <- acceptedBytes invalid stateful
  backupValue <- decode invalid backupBytes
  statefulValue <- decode invalid statefulBytes
  backupCanonical <- first invalid (canonicalValue backupValue)
  statefulCanonical <- first invalid (canonicalValue statefulValue)
  unless
    (backup ^. #spec == NativeObject (contentDigest backupCanonical))
    (Left (invalid "backup CronJob native digest differs from its declaration"))
  case stateful ^. #spec of
    StatefulSet _ _ digest | digest == contentDigest statefulCanonical -> pure ()
    _ -> Left (invalid "database StatefulSet native digest differs from its declaration")
  engineText <- textAt invalid ["metadata", "labels", "nagare.dev/engine"] statefulValue
  engine <- maybe (Left (invalid "database engine label is unknown")) Right (parseEngine engineText)
  version <- textAt invalid ["metadata", "annotations", "nagare.dev/version"] statefulValue
  let legacy = renderDbBackupCronJob namespaceName name engine version backend 7
      previousSafe = renderPreviousInventoryDbBackupCronJob namespaceName name engine version backend 7
      previousSigned = renderPreviousSignedInventoryDbBackupCronJob namespaceName name engine version backend 7
      safe = renderScheduledProducer objective namespaceName name engine version backend 7
      otherPresets =
        [ renderScheduledProducer other namespaceName name engine version backend 7
        | other <- [minBound .. maxBound :: RecoveryPointObjective]
        , other /= objective
        ]
          -- EP-289, EP-291: a chained server's logical schedule is an earlier one.
          <> [ renderInventoryDbBackupCronJob preset namespaceName name engine version backend 7
             | scheduledProducer engine version /= LogicalProducer
             , preset <- [minBound .. maxBound :: RecoveryPointObjective]
             ]
  legacyCanonical <- decode invalid legacy >>= first invalid . canonicalValue
  previousSafeCanonical <- decode invalid previousSafe >>= first invalid . canonicalValue
  previousSignedCanonical <- decode invalid previousSigned >>= first invalid . canonicalValue
  otherPresetCanonicals <- traverse (\bytes -> decode invalid bytes >>= first invalid . canonicalValue) otherPresets
  unpinnedCanonicals <-
    traverse
      (\preset -> decode invalid (renderUnpinnedInventoryDbBackupCronJob preset namespaceName name engine version backend 7) >>= first invalid . canonicalValue)
      [minBound .. maxBound :: RecoveryPointObjective]
  unstaggeredCanonicals <-
    traverse
      (\preset -> decode invalid (renderUnstaggeredInventoryDbBackupCronJob preset namespaceName name engine version backend 7) >>= first invalid . canonicalValue)
      [minBound .. maxBound :: RecoveryPointObjective]
  safeValue <- decode invalid safe
  safeCanonical <- first invalid (canonicalValue safeValue)
  if backupCanonical == safeCanonical
    then pure (accepted, native)
    else do
      unless
        (backupCanonical `elem` ([legacyCanonical, previousSafeCanonical, previousSignedCanonical] <> otherPresetCanonicals <> unpinnedCanonicals <> unstaggeredCanonicals))
        (Left (invalid "accepted backup CronJob does not match a known earlier schedule"))
      cluster <- case backup ^. #address of
        Kubernetes clusterId _ _ _ _ -> Right clusterId
        _ -> Left (invalid "backup CronJob has no Kubernetes address")
      (rebound, changedBytes) <-
        first
          (:| [])
          ( bindKubernetesObject
              KubernetesInput
                { resourceId = backup ^. #identity
                , ownerScope = backup ^. #owner
                , clusterId = cluster
                , inputObject = safeValue
                , objectDigest = contentDigest safeCanonical
                , lifecyclePolicy = backup ^. #lifecycle
                , inputDataPolicy = backup ^. #dataPolicy
                , inputSensitivity = backup ^. #sensitivity
                , sourceLocation = backup ^. #source
                }
          )
      let updated = rebound {dependencies = backup ^. #dependencies}
      unless
        ((updated & #spec .~ backup ^. #spec) == backup)
        (Left (invalid "backup schedule changed outside its native script"))
      let replace bundle =
            bundle
              & #declarations
              %~ map
                ( \case
                    Managed member | member ^. #identity == backup ^. #identity -> Managed updated
                    declaration -> declaration
                )
      base <- mkScopeDeclaration (scopeId accepted) (map replace (scopeBundles accepted))
      let revised = withScopeOverrides (scopeOverrides accepted) $ case scopeConfigDigest accepted of
            Nothing -> base
            Just digest -> withScopeConfigDigest digest base
      pure (revised, Map.insert (backup ^. #identity) (updated, changedBytes) native)
  where
    acceptedBytes invalid member = case Map.lookup (member ^. #identity) native of
      Just (bound, bytes) | bound == member -> Right bytes
      _ -> Left (invalid "database member lacks matching accepted private native evidence")
    decode invalid bytes =
      first
        (invalid . T.pack . show)
        (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
    textAt invalid keys value = case foldM descend value keys of
      Right (String result) -> Right result
      _ -> Left (invalid "database native metadata is missing")
    descend (Object fields) key = maybe (Left ()) Right (KM.lookup key fields)
    descend _ _ = Left ()

-- | EP-181: a restart makes the pod run the current template. A token can
-- never roll a pod that is not Ready: RES-4 U15 (experiment E17, k3s 1.34.6) showed that a
-- template change, a restart annotation or a fix, only moves updateRevision
-- and leaves such a pod stuck. So when the StatefulSet's pod is observed not
-- Ready, the accepted scope is submitted unchanged:
--
-- * a pod stuck at an old revision: the plan proposes replace-stuck-pod;
-- * a pod not Ready at the update revision: its template never becomes
--   Ready, so nothing is planned, and the restart says to correct the spec
--   first.
--
-- Otherwise the restart stamps a new token. The note says which, for the plan
-- output.
data RestartDecision
  = -- | Review this scope with these native bytes; the note says why.
    RestartReview !ScopeDeclaration !(Map ResourceId (ManagedResource, ByteString)) !(Maybe T.Text)
  | -- | Plan nothing; the reason tells the operator what to do instead.
    RestartNotPlanned !T.Text
  deriving stock (Eq, Show)

compileStatefulSetRestart ::
  Maybe PodBlock ->
  NativeDataKind ->
  T.Text ->
  T.Text ->
  T.Text ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either (NonEmpty InventoryError) RestartDecision
compileStatefulSetRestart blocked dataKind name namespaceName stamp accepted native = case blocked of
  Just (PodStuck pod') ->
    Right (RestartReview accepted own (Just ("rollout stuck on pod " <> pod' ^. #pod <> " at revision " <> pod' ^. #podRevision <> "; proposing replace-stuck-pod instead of a restart token")))
  Just (PodBrokenAtRevision pod' revision) ->
    Right (RestartNotPlanned ("pod " <> pod' <> " at revision " <> revision <> ": the pod's current template doesn't become ready; correct the database spec, then run db restart to replace the stuck pod"))
  Nothing -> (\(revised, changed) -> RestartReview revised changed Nothing) <$> compileStatefulSetRestartScope dataKind name namespaceName stamp accepted own
  where
    -- F86: supply only this scope's own members. Planning regenerates
    -- contributed objects (an application's namespace, backend map or Shomei
    -- settings) and loads every other accepted member from its evidence, so
    -- supplying them as well refuses as an overlap.
    own = Map.restrictKeys native ownMembers
    ownMembers =
      Set.fromList
        [ resource ^. #identity
        | bundle <- scopeBundles accepted
        , Managed resource <- declarations bundle
        , resource ^. #source . #file /= "contribution"
        ]

-- | Restart one accepted data workload by changing only its pod template.
-- The scope's other declarations and private bytes remain those of the
-- accepted revision, including credentials, backup policy, and retained PVCs.
compileStatefulSetRestartScope ::
  NativeDataKind ->
  T.Text ->
  T.Text ->
  T.Text ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStatefulSetRestartScope dataKind name namespaceName stamp accepted native = do
  let invalid message =
        inventoryError "invalid-data-restart" message
          & #scopes
          .~ [scopeId accepted]
          & (:| [])
      matches resource = case resource ^. #address of
        Kubernetes _ "apps" kind (Just ns) nativeName ->
          nameText kind == "statefulset"
            && nameText ns == namespaceName
            && nameText nativeName == name
        _ -> False
      selected =
        [ resource
        | bundle <- scopeBundles accepted
        , Managed resource <- declarations bundle
        , matches resource
        ]
      companionMatches resource = case (dataKind, resource ^. #address) of
        (DatabaseObjects, Kubernetes _ "" kind (Just ns) nativeName) ->
          nameText kind == "secret"
            && nameText ns == namespaceName
            && nameText nativeName == dbSecretName name
        (BrokerObjects, Kubernetes _ "" kind (Just ns) nativeName) ->
          nameText kind == "persistentvolumeclaim"
            && nameText ns == namespaceName
            && nameText nativeName == brokerPvcName name
        _ -> False
      companions =
        [ resource
        | bundle <- scopeBundles accepted
        , Managed resource <- declarations bundle
        , companionMatches resource
        ]
  resource <- case selected of
    [single] -> Right single
    _ -> Left (invalid "accepted scope has no unique StatefulSet at the selected address")
  unless
    (scopeKind (scopeId accepted) `elem` [Application, Standalone])
    (Left (invalid "data restart requires an application or standalone scope"))
  unless
    (length companions == 1)
    (Left (invalid "accepted StatefulSet lacks its database or broker companion"))
  unless
    (not (T.null stamp) && T.all (>= ' ') stamp)
    (Left (invalid "restart stamp is invalid"))
  (bound, bytes) <-
    maybe
      (Left (invalid "accepted StatefulSet lacks private native evidence"))
      Right
      (Map.lookup (resource ^. #identity) native)
  unless
    (bound == resource)
    (Left (invalid "accepted StatefulSet differs from its private native evidence"))
  value <-
    first
      (invalid . T.pack . show)
      (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
  canonical <- first invalid (canonicalValue value)
  case resource ^. #spec of
    StatefulSet _ _ digest | digest == contentDigest canonical -> pure ()
    _ -> Left (invalid "accepted StatefulSet native digest differs from its declaration")
  cluster <- case resource ^. #address of
    Kubernetes clusterId _ _ _ _ -> Right clusterId
    _ -> Left (invalid "accepted StatefulSet has no Kubernetes address")
  changed <- first invalid (stampPodTemplate stamp value)
  canonicalChanged <- first invalid (canonicalValue changed)
  (rebound, changedBytes) <-
    first
      (:| [])
      ( bindKubernetesObject
          KubernetesInput
            { resourceId = resource ^. #identity
            , ownerScope = resource ^. #owner
            , clusterId = cluster
            , inputObject = changed
            , objectDigest = contentDigest canonicalChanged
            , lifecyclePolicy = resource ^. #lifecycle
            , inputDataPolicy = resource ^. #dataPolicy
            , inputSensitivity = resource ^. #sensitivity
            , sourceLocation = resource ^. #source
            }
      )
  let updated = rebound {dependencies = resource ^. #dependencies}
  unless
    ((updated & #spec .~ resource ^. #spec) == resource)
    (Left (invalid "restart changed StatefulSet data or replica intent"))
  let replace bundle =
        bundle
          & #declarations
          %~ map
            ( \case
                Managed member | member ^. #identity == resource ^. #identity -> Managed updated
                declaration -> declaration
            )
      overrides = Map.insert ("operational.restart." <> name) stamp (scopeOverrides accepted)
  base <- mkScopeDeclaration (scopeId accepted) (map replace (scopeBundles accepted))
  let revised = withScopeOverrides overrides $ case scopeConfigDigest accepted of
        Nothing -> base
        Just digest -> withScopeConfigDigest digest base
  pure (revised, Map.insert (resource ^. #identity) (updated, changedBytes) native)
  where
    stampPodTemplate token (Object root) = do
      spec <- objectAt "spec" root
      template <- objectAt "template" spec
      metadata <- case KM.lookup "metadata" template of
        Nothing -> Right KM.empty
        Just (Object fields) -> Right fields
        _ -> Left "StatefulSet template metadata is not an object"
      annotations <- case KM.lookup "annotations" metadata of
        Nothing -> Right KM.empty
        Just (Object fields) -> Right fields
        _ -> Left "StatefulSet template annotations are not an object"
      let stamped = KM.insert "nagare.dev/restartedAt" (String token) annotations
          newTemplate =
            KM.insert
              "metadata"
              ( Object
                  (KM.insert "annotations" (Object stamped) metadata)
              )
              template
      pure
        ( Object
            ( KM.insert
                "spec"
                ( Object
                    (KM.insert "template" (Object newTemplate) spec)
                )
                root
            )
        )
    stampPodTemplate _ _ = Left "StatefulSet native evidence is not an object"
    objectAt key fields = case KM.lookup key fields of
      Just (Object value) -> Right value
      _ -> Left "StatefulSet has no required object"

compileStandaloneDatabase ::
  DatabaseDirectInput ->
  DatabaseBackupTarget ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneDatabase input target
  | scopeKind owner /= Standalone =
      Left
        ( inventoryError "wrong-data-scope" "standalone database requires a standalone scope"
            & #scopes
            .~ [owner]
            & #sources
            .~ [directSourceLocation input]
            & (:| [])
        )
  | otherwise = do
      (bundle, native) <- compileDatabaseForBackend input target
      scope <- mkScopeDeclaration owner [bundle]
      pure (scope, native)
  where
    owner = directOwnerScope input

-- | Redpanda's three direct objects form one standalone data scope. The PVC
-- requires a recovery policy. Kafka topics are logical operations and cannot
-- silently disappear from a broker review.
compileStandaloneBroker ::
  Broker ->
  ScopeId ->
  ResourceId ->
  ResourceId ->
  RecoveryIntent ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneBroker broker owner cluster namespaceId recovery source = do
  unless
    (scopeKind owner == Standalone)
    (Left (invalid "broker requires a standalone scope"))
  unless
    (broker ^. #provider == Redpanda)
    (Left (invalid "broker provider has no native renderer"))
  let roles = ["pvc", "service", "statefulset"]
      objects = renderBroker broker
  unless
    (length objects == length roles)
    (Left (invalid "broker renderer membership differs from the declared roles"))
  members <- traverse bindOne (zip roles objects)
  stateful <- first invalid (brokerStatefulSetId broker owner)
  topics <- compileBrokerTopics owner broker stateful recovery source
  let bundle = ResourceBundle (map (Managed . fst) members <> topics) [] [] [] [] []
      native = Map.fromList [(member ^. #identity, pair) | pair@(member, _) <- members]
  scope <- mkScopeDeclaration owner [bundle]
  unless
    (Map.size native == length members)
    (Left (invalid "broker members share an identity"))
  pure (scope, native)
  where
    invalid message =
      inventoryError "invalid-standalone-broker" message
        & #scopes
        .~ [owner]
        & #sources
        .~ [source]
        & (:| [])
    bindOne (roleText, bytes) = do
      role <- first invalid (mkName roleText)
      resource <- first invalid (brokerResourceId owner role broker)
      value <- first (invalid . T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
      canonical <- first invalid (canonicalValue value)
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
                , lifecyclePolicy = if roleText == "pvc" then Retain else DeleteWhenUnreferenced
                , inputDataPolicy = if roleText == "pvc" then Durable recovery else Stateless
                , inputSensitivity = Private
                , sourceLocation = source {path = path source <> "/broker/" <> roleText}
                }
          )
      prerequisites <-
        if roleText == "statefulset"
          then
            traverse
              ( \dependencyRole -> do
                  name <- first invalid (mkName dependencyRole)
                  first invalid (brokerResourceId owner name broker)
              )
              ["pvc", "service"]
          else Right []
      let expectedKind = case roleText of
            "pvc" -> "PersistentVolumeClaim"
            "service" -> "Service"
            _ -> "StatefulSet"
          expectedApi = if roleText == "statefulset" then "apps/v1" else "v1"
          brokerName = brokerNameText (broker ^. #name)
          expectedName = if roleText == "pvc" then brokerPvcName brokerName else brokerName
      expected <-
        first
          invalid
          ( kubernetesAddress
              cluster
              expectedApi
              expectedKind
              (Just (namespaceText (broker ^. #namespace)))
              expectedName
          )
      unless
        (declaration ^. #address == expected)
        (Left (invalid "broker render has an unexpected native address"))
      pure (declaration {dependencies = map OrderedAfter (namespaceId : prerequisites)}, native)

-- | A delete command's display name is only a selector. Retirement authority
-- comes from accepted scope history, and a pinned logical key may differ from
-- the current native name.
standaloneRetirementScope ::
  T.Text -> T.Text -> T.Text -> Maybe T.Text -> ScopeSnapshot -> Either T.Text ScopeId
standaloneRetirementScope kind name namespaceName pinnedKey snapshot = do
  key <- mkLogicalKey (fromMaybe name pinnedKey)
  owner <- mkScopeId Standalone (kind <> "-" <> logicalKeyText key)
  scope <-
    maybe
      (Left "standalone scope is absent from accepted inventory history")
      (Right . snd)
      (Map.lookup owner (snapshotScopes snapshot))
  let statefulSets =
        [ resource
        | bundle <- scopeBundles scope
        , Managed resource <- declarations bundle
        , case resource ^. #address of
            Kubernetes _ "apps" resourceKind (Just nativeNamespace) nativeName ->
              nameText resourceKind == "statefulset"
                && nameText nativeNamespace == namespaceName
                && nameText nativeName == name
            _ -> False
        ]
  unless
    (length statefulSets == 1)
    (Left "accepted standalone scope has no unique StatefulSet for that name and namespace")
  pure owner

brokerStatefulSetId :: Broker -> ScopeId -> Either Text ResourceId
brokerStatefulSetId broker owner = do
  role <- mkName "statefulset"
  brokerResourceId owner role broker

-- | An omitted option and a legacy configuration both mean development
-- on create, but neither authorizes weakening an accepted broker.
reviewBrokerDurability ::
  Broker ->
  Maybe BrokerDurability ->
  Bool ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either Text (Maybe Text)
reviewBrokerDurability broker explicit saving accepted native = do
  target <- brokerStatefulSetId broker (scopeId accepted)
  let invalid :: Either Text a
      invalid = Left "cannot establish accepted broker durability from the reviewed StatefulSet"
      members =
        [ r
        | bundle <- scopeBundles accepted
        , Managed r <- declarations bundle
        , StatefulSet {} <- [r ^. #spec]
        ]
  member <- case members of
    [r] | r ^. #identity == target -> Right r
    _ -> invalid
  (bound, bytes) <- maybe invalid Right (Map.lookup target native)
  unless (bound == member) invalid
  value <- either (const invalid) Right (Yaml.decodeEither' bytes)
  canonical <- canonicalValue value
  case member ^. #spec of
    StatefulSet _ _ digest | digest == contentDigest canonical -> pure ()
    _ -> invalid
  prior <- maybe invalid Right (renderedBrokerDurability value)
  let mode = brokerDurability broker
      change = "broker durability " <> brokerDurabilityToken prior <> " -> " <> brokerDurabilityToken mode
  if prior == mode
    then pure Nothing
    else do
      when
        (mode == BrokerDevelopment && explicit /= Just BrokerDevelopment)
        (Left "downgrading a durable broker requires explicit --durability development and --save-plan using flags that preserve the complete declaration. Legacy --config cannot authorize a downgrade")
      unless saving (Left (change <> " requires --save-plan and a separate reviewed inventory apply"))
      pure (Just change)

-- | Data-policy changes need a saved review and a separate apply. Initial
-- broker creation can still use the single-invocation reviewed path.
brokerTopicChangeRequiresReview :: ScopeDeclaration -> ScopeDeclaration -> Bool
brokerTopicChangeRequiresReview desired accepted =
  any
    (\(resourceId, specification) -> Map.lookup resourceId oldTopics /= Just specification)
    (Map.toAscList newTopics)
  where
    topics scope =
      Map.fromList
        [ (resource ^. #identity, resource ^. #spec)
        | bundle <- scopeBundles scope
        , Managed resource <- declarations bundle
        , resource ^. #executor == BrokerExecutor
        ]
    oldTopics = topics accepted
    newTopics = topics desired

-- | Match the native workload address, independent of display or scope key.
-- Callers supply resources from both accepted and retained history.
standaloneStatefulSetOwned :: T.Text -> T.Text -> [ManagedResource] -> Bool
standaloneStatefulSetOwned name namespaceName = any matches
  where
    matches resource = case resource ^. #address of
      Kubernetes _ "apps" resourceKind (Just nativeNamespace) nativeName ->
        nameText resourceKind == "statefulset"
          && nameText nativeNamespace == namespaceName
          && nameText nativeName == name
      _ -> False

-- | Legacy data operations use a name rather than a full config. Check every
-- native address their command family can write, including companions left
-- behind after the StatefulSet has been collected.
data NativeDataKind = DatabaseObjects | BrokerObjects
  deriving stock (Eq, Show)

dataCommandNativeOwned ::
  NativeDataKind -> T.Text -> T.Text -> [ManagedResource] -> Bool
dataCommandNativeOwned kind name namespaceName = any (nativeOwned namespaceName addresses)
  where
    addresses = case kind of
      DatabaseObjects ->
        [ ("apps", "statefulset", name)
        , ("", "service", name)
        , ("", "secret", dbSecretName name)
        , ("", "configmap", dbConfigMapName name)
        , ("", "persistentvolumeclaim", dbPvcName name)
        , ("batch", "cronjob", "nagare-dbbackup-" <> name)
        ]
      BrokerObjects ->
        [ ("apps", "statefulset", name)
        , ("", "service", name)
        , ("", "persistentvolumeclaim", brokerPvcName name)
        ]

-- | The legacy create commands write companion objects before their
-- StatefulSets. Match every possible native address against accepted and
-- retained history before letting either direct create path proceed.
databaseNativeOwned :: Database -> [ManagedResource] -> Bool
databaseNativeOwned database = dataCommandNativeOwned DatabaseObjects name namespaceName
  where
    name = databaseNameText (database ^. #name)
    namespaceName = namespaceText (database ^. #namespace)

brokerNativeOwned :: Broker -> [ManagedResource] -> Bool
brokerNativeOwned broker = dataCommandNativeOwned BrokerObjects name namespaceName
  where
    name = brokerNameText (broker ^. #name)
    namespaceName = namespaceText (broker ^. #namespace)

nativeOwned :: T.Text -> [(T.Text, T.Text, T.Text)] -> ManagedResource -> Bool
nativeOwned namespaceName addresses resource = case resource ^. #address of
  Kubernetes _ group kind (Just nativeNamespace) nativeName ->
    nameText nativeNamespace == namespaceName
      && (group, nameText kind, nameText nativeName) `elem` addresses
  _ -> False

-- | Resolve the accepted platform Namespace by both stable identity and
-- provider address. A matching ID with a different native name is not enough
-- authority for a standalone workload to enter that namespace.
acceptedFoundationNamespace :: ScopeSnapshot -> T.Text -> Either T.Text (ResourceId, ResourceId)
acceptedFoundationNamespace snapshot requestedNamespace = do
  foundation <- mkScopeId Platform "foundation"
  clusterOwner <- mkScopeId Platform "cluster"
  clusterKey <- mkLogicalKey "cluster"
  foundationKey <- mkLogicalKey "foundation"
  clusterRole <- mkName "cluster"
  namespaceRole <- mkName ("namespace-" <> requestedNamespace)
  nativeName <- mkName requestedNamespace
  nativeKind <- mkName "namespace"
  accepted <-
    maybe
      (Left "platform foundation scope is absent from accepted inventory history")
      (Right . snd)
      (Map.lookup foundation (snapshotScopes snapshot))
  let cluster = mintResourceId clusterOwner clusterKey clusterRole
      namespaceId = mintResourceId foundation foundationKey namespaceRole
      members =
        [ resource
        | bundle <- scopeBundles accepted
        , Managed resource <- declarations bundle
        , resource ^. #identity == namespaceId
        , resource ^. #address == Kubernetes cluster "" nativeKind Nothing nativeName
        ]
  unless
    (length members == 1)
    (Left "accepted platform Namespace does not match the requested name and cluster")
  pure (cluster, namespaceId)

-- | A namespace an app, worker, task, site or storage command may use: a
-- platform foundation namespace, one an active accepted delegation owns
-- (EP-247 D2), or the installed Forge namespace (EP-300). Any other namespace is refused, even if the cluster has it.
acceptedAppNamespace :: ScopeSnapshot -> T.Text -> Either T.Text (ResourceId, ResourceId)
acceptedAppNamespace snapshot requested = case acceptedFoundationNamespace snapshot requested of
  Right found -> Right found
  Left foundationReason -> case acceptedForgeNamespace snapshot requested of
    Right found -> Right found
    Left _ -> first (\delegationReason -> foundationReason <> "; " <> delegationReason) (acceptedDelegatedNamespace snapshot requested)
