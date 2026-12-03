-- | App databases on shared servers (EP-202). An app database is its own
-- standalone scope, @appdb-\<key\>@, holding typed references into an accepted
-- server scope (@database-\<key\>@). A server is either bound directly by
-- workloads, as before, or shared by app databases, never both: planning
-- refuses an app database on a directly bound server here, and a direct
-- binding of a shared server where bindings are resolved.
module Nagare.Inventory.AppDatabase
  ( AppDatabaseServer (..)
  , appDatabaseScopeId
  , acceptedAppDatabaseServer
  , directServerBindings
  , serverHostsAppDatabases
  , compileStandaloneAppDatabase
  , namedAppDatabaseScope
  , retireAppDatabaseScope
  , scheduleSuspended
  , AppDatabaseScheduleSource (..)
  , appDatabaseScheduleSource
  , rotateAppDatabaseScope
  , quiesceAppDatabaseScope
  , resumeAppDatabaseScope
  , quiescedRoles
  , retiredAppDatabase
  , chainSchedule
  , appDatabaseServerName
  , ownedAppDatabase
  , closeOwnedLogins
  , AppDatabaseRow (..)
  , appDatabaseRows
  )
where

import Control.Monad (forM)
import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LBS
import Data.Char (isDigit)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Database.AppDatabase.Backup (AppDatabaseBackup (..), appDatabaseBackupScheduleName, renderInventoryAppDatabaseBackupCronJob)
import Nagare.Database.Backup.ClickHouseChain (renderInventoryAppDatabaseClickHouseChainCronJob)
import Nagare.Database.Backup.PostgresChain (pgChainFormat)
import Nagare.Dsl.AppDatabase (AppDatabase (..), AppDatabaseAccess (..), AppDatabaseReader (..), AppDatabaseRole (OwnerRole), Ownership (..), ReaderObject (..), UserExtension (..), appDatabaseNameText, appDatabaseRoles, appDatabaseUser, appOwned, logicalDatabaseNameText, noAppDatabaseAccess, resolvedReaderObject, roleNameText)
import Nagare.Dsl.Config (encodeAppDatabases)
import Nagare.Dsl.Database (Engine (ClickHouse), engineToken)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (databaseNameText, namespaceText)
import Nagare.Inventory.Database (DatabaseBackupTarget)
import Nagare.Inventory.DatabaseCredential (databaseCredentialKind)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Resource.AppDatabase
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy (RecoveryClass (VerifyBeforeRetry), RecoveryIntent)
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue, encodeCanonicalScope)
import Text.Read (readMaybe)

-- | The accepted server an app database lives in.
data AppDatabaseServer = AppDatabaseServer
  { statefulSet :: !ManagedResource
  , engine :: !Engine
  , image :: !Text
  -- ^ the server's engine image, which the backup schedule runs as its client
  , chained :: !Bool
  -- ^ EP-290: the server's accepted schedule is the PostgreSQL chain
  -- producer, whose points hold every app database on it
  }
  deriving stock (Generic, Eq, Show)

appDatabaseScopeId :: AppDatabase -> Either Text ScopeId
appDatabaseScopeId db = do
  key <- appDatabaseScopeKey db
  mkScopeId Standalone ("appdb-" <> logicalKeyText key)

-- | Find the server by its native StatefulSet address in a standalone
-- @database-@ scope, and read its engine from that scope's credential
-- template. A server of the same name in another namespace is reported as a
-- namespace mismatch, not as absent.
acceptedAppDatabaseServer ::
  ScopeSnapshot ->
  Map ResourceId (ManagedResource, ByteString) ->
  ResourceId ->
  AppDatabase ->
  Either InventoryError AppDatabaseServer
acceptedAppDatabaseServer snapshot native cluster db = do
  let serverName = databaseNameText (db ^. #server)
      namespaceName = namespaceText (db ^. #namespace)
      servers =
        [ (owner, resource, resources)
        | (owner, (_, scope)) <- Map.toList (snapshotScopes snapshot)
        , scopeKind owner == Standalone
        , "database-" `T.isPrefixOf` nameText (scopeName owner)
        , let resources = [member | bundle <- scopeBundles scope, Managed member <- declarations bundle]
        , resource <- resources
        , Kubernetes target "apps" kind (Just _) name <- [resource ^. #address]
        , target == cluster
        , nameText kind == "statefulset"
        , nameText name == serverName
        ]
      inNamespace = [found | found@(_, resource, _) <- servers, statefulNamespace resource == Just namespaceName]
  (_, stateful, resources) <- case (inNamespace, servers) of
    ([found], _) -> Right found
    ([], []) -> Left (refuse "app-database-server-absent" ("server " <> serverName <> " is not an accepted managed database"))
    ([], _) -> Left (refuse "app-database-server-namespace" ("server " <> serverName <> " is not in namespace " <> namespaceName))
    _ -> Left (refuse "app-database-server-ambiguous" ("server " <> serverName <> " has more than one accepted StatefulSet"))
  credential <- case [member | member <- resources, Just prefix <- [T.stripSuffix "/statefulset" (resourceIdText (stateful ^. #identity))], resourceIdText (member ^. #identity) == prefix <> "/credential"] of
    [member] -> Right member
    _ -> Left (refuse "app-database-server-absent" ("server " <> serverName <> " has no accepted credential"))
  bytes <- case Map.lookup (credential ^. #identity) native of
    Just (member, nativeBytes) | member == credential -> Right nativeBytes
    _ -> Left (refuse "app-database-server-absent" ("server " <> serverName <> " credential has no private native template"))
  value <- first (refuse "app-database-server-absent" . T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
  serverEngine <- case databaseCredentialKind value of
    Right (Just (_, _, parsed)) -> Right parsed
    _ -> Left (refuse "app-database-server-absent" ("server " <> serverName <> " credential is not a database credential"))
  unless
    (serverEngine == db ^. #engine)
    ( Left
        ( refuse
            "app-database-server-engine"
            ("server " <> serverName <> " runs " <> engineToken serverEngine <> ", not " <> engineToken (db ^. #engine))
        )
    )
  serverImage <- case Map.lookup (stateful ^. #identity) native of
    Just (member, nativeBytes) | member == stateful -> first (refuse "app-database-server-absent") (containerImage nativeBytes)
    _ -> Left (refuse "app-database-server-absent" ("server " <> serverName <> " StatefulSet has no private native object"))
  let chained' =
        or
          [ chainSchedule scheduleBytes
          | member <- resources
          , Kubernetes _ "batch" kind _ name <- [member ^. #address]
          , nameText kind == "cronjob"
          , nameText name == "nagare-dbbackup-" <> serverName
          , Just (accepted, scheduleBytes) <- [Map.lookup (member ^. #identity) native]
          , accepted == member
          ]
  pure (AppDatabaseServer stateful serverEngine serverImage chained')
  where
    statefulNamespace resource = case resource ^. #address of
      Kubernetes _ _ _ (Just namespace) _ -> Just (nameText namespace)
      _ -> Nothing
    refuse = inventoryError
    containerImage bytes = do
      value <- first (T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
      case value of
        Object root
          | Just (Object spec) <- KM.lookup "spec" root
          , Just (Object template) <- KM.lookup "template" spec
          , Just (Object podSpec) <- KM.lookup "spec" template
          , Just (Array containers) <- KM.lookup "containers" podSpec
          , [Object container] <- V.toList containers
          , Just (String found) <- KM.lookup "image" container ->
              Right found
        _ -> Left "server StatefulSet has no single container image"

-- | A CronJob value with @suspend: true@ when the condition holds.
suspendWhen :: Bool -> Value -> Value
suspendWhen covered = \case
  Object root
    | covered
    , Just (Object spec) <- KM.lookup "spec" root ->
        Object (KM.insert "spec" (Object (KM.insert "suspend" (Bool True) spec)) root)
  value -> value

-- | Whether the accepted server of an app database's scope has the
-- PostgreSQL chain producer as its schedule (EP-290), from accepted native
-- bytes alone.
scopeServerChained :: Map ResourceId (ManagedResource, ByteString) -> ScopeDeclaration -> Bool
scopeServerChained native scope =
  or
    [ chainSchedule bytes
    | DatabaseUser stateful _ <- map (^. #address) (scopeMembers scope)
    , Just (server, _) <- [Map.lookup stateful native]
    , Kubernetes cluster "apps" _ serverNamespace serverName <- [server ^. #address]
    , (member, bytes) <- Map.elems native
    , Kubernetes cluster' "batch" kind namespace' name <- [member ^. #address]
    , cluster' == cluster
    , namespace' == serverNamespace
    , nameText kind == "cronjob"
    , nameText name == "nagare-dbbackup-" <> nameText serverName
    ]

-- | The name of the server an accepted app database's users live in.
appDatabaseServerName :: ScopeSnapshot -> ScopeDeclaration -> Maybe Text
appDatabaseServerName snapshot scope =
  listToMaybe
    [ nameText name
    | DatabaseUser stateful _ <- map (^. #address) (scopeMembers scope)
    , (_, other) <- Map.elems (snapshotScopes snapshot)
    , member <- scopeMembers other
    , member ^. #identity == stateful
    , Kubernetes _ "apps" _ _ name <- [member ^. #address]
    ]

-- | Whether an accepted app database is retired (F132): its databases are
-- turned off.
retiredAppDatabase :: ScopeDeclaration -> Bool
retiredAppDatabase scope =
  or
    [ True
    | member <- scopeMembers scope
    , case member ^. #spec of
        LogicalDatabase _ _ _ False _ _ _ -> True
        AppOwnedDatabase _ _ _ False _ _ -> True
        _ -> False
    ]

-- | Whether a server's schedule bytes are the PostgreSQL chain producer
-- (EP-289): its receipts' metadata names the chain format.
chainSchedule :: ByteString -> Bool
chainSchedule bytes = case Yaml.decodeEither' bytes :: Either Yaml.ParseException Value of
  Right value -> any chainMetadata (envValues value)
  Left _ -> False
  where
    envValues = \case
      Object o
        | Just (String "BACKUP_RECEIPT_METADATA") <- KM.lookup "name" o
        , Just (String metadata) <- KM.lookup "value" o ->
            [metadata]
        | otherwise -> concatMap envValues (KM.elems o)
      Array items -> concatMap envValues (V.toList items)
      _ -> []
    chainMetadata metadata = case Aeson.decodeStrict (TE.encodeUtf8 metadata) :: Maybe Value of
      Just (Object o) -> KM.lookup "format" o == Just (String pgChainFormat)
      _ -> False

-- | Accepted members that bind a server directly: anything ordered after its
-- StatefulSet outside the server's own scope, its rebuild-restore scopes
-- (@database-*@) and app-database scopes (@appdb-*@). Workloads that bind a
-- database list its StatefulSet among their dependencies.
directServerBindings :: ScopeSnapshot -> ManagedResource -> [ManagedResource]
directServerBindings snapshot stateful =
  [ member
  | (owner, (_, scope)) <- Map.toList (snapshotScopes snapshot)
  , owner /= stateful ^. #owner
  , not (any (`T.isPrefixOf` nameText (scopeName owner)) ["database-", "appdb-"])
  , bundle <- scopeBundles scope
  , Managed member <- declarations bundle
  , OrderedAfter (stateful ^. #identity) `elem` member ^. #dependencies
  ]

-- | Whether any accepted app database claims a user or database on the server.
serverHostsAppDatabases :: ScopeSnapshot -> ResourceId -> Bool
serverHostsAppDatabases snapshot stateful =
  or
    [ case member ^. #address of
        DatabaseName target _ -> target == stateful
        DatabaseUser target _ -> target == stateful
        _ -> False
    | (_, (_, scope)) <- Map.toList (snapshotScopes snapshot)
    , bundle <- scopeBundles scope
    , Managed member <- declarations bundle
    ]

-- | Compile one app database into its own standalone scope against the
-- accepted server. Refuses an absent server, a different engine or
-- namespace, and a server that a workload binds directly.
compileStandaloneAppDatabase ::
  ScopeSnapshot ->
  Map ResourceId (ManagedResource, ByteString) ->
  DatabaseBackupTarget ->
  AppDatabase ->
  ResourceId ->
  Maybe ResourceId ->
  RecoveryIntent ->
  SourceLocation ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileStandaloneAppDatabase snapshot acceptedNative target db cluster namespaceId recovery source = do
  owner <- first (invalid Nothing) (appDatabaseScopeId db)
  serverFound <- first (\err -> (err & #scopes .~ [owner] & #sources .~ [source]) :| []) (acceptedAppDatabaseServer snapshot acceptedNative cluster db)
  let stateful = serverFound ^. #statefulSet
  -- A scratch reader names a completed, accepted restore of this membership
  -- on this exact declared server. It never enrolls scratch databases as managed.
  restoredDependencies <- fmap concat $ forM [(object', restore) | reader' <- db ^. #access . #readers, object'@(ReaderRestoredRelation _ restore _) <- NE.toList (reader' ^. #objects)] $ \(object', restore) -> do
    let matching =
          [ scope
          | (_, scope) <- Map.elems (snapshotScopes snapshot)
          , let facts = scopeOverrides scope
          , Map.lookup "restore.id" facts == Just restore
          , Map.lookup "restore.app-database" facts == Just (appDatabaseNameText (db ^. #name))
          , Map.lookup "restore.namespace" facts == Just (namespaceText (db ^. #namespace))
          , Map.lookup "restore.target.kind" facts == Just "scratch"
          , Just (serverGeneration, serverScope) <- [Map.lookup (stateful ^. #owner) (snapshotScopes snapshot)]
          , Map.lookup "restore.target.revision" facts == Just (digestText (contentDigest (encodeCanonicalScope serverScope)))
          , Map.lookup "restore.target.generation" facts == Just (T.pack (show (generationNumber serverGeneration)))
          , Map.lookup "restore.target.statefulset" facts == Just (resourceIdText (stateful ^. #identity))
          , logicalDatabaseNameText (resolvedReaderObject object' ^. #database) `elem` maybe [] (T.splitOn ",") (Map.lookup "restore.target.databases" facts)
          ]
    case matching of
      [scope] -> pure [member ^. #identity | member <- scopeMembers scope]
      _ -> Left (invalid (Just owner) "scratch reader needs one accepted restore of this app database on its declared server")
  case directServerBindings snapshot stateful of
    [] -> pure ()
    bound ->
      Left
        . (:| [])
        $ ( inventoryError
              "app-database-on-direct-server"
              ( "server "
                  <> databaseNameText (db ^. #server)
                  <> " is bound directly by a workload; a server is either bound directly or shared by app databases"
              )
              & #scopes
              .~ [owner]
              & #resources
              .~ map (^. #identity) bound
              & #sources
              .~ [source]
          )
  either (Left . (:| []) . (\err -> err & #scopes .~ [owner] & #sources .~ [source])) pure (ownershipRefusal snapshot owner (serverFound ^. #image) (stateful ^. #identity) db)
  -- Every app database has its own schedule, dumped with its migration
  -- credential (an app-owned one's as the server administrator, EP-257);
  -- its receipts pin this declaration's digest. Reviewed access
  -- (EP-204) changes no byte a backup holds, so it is left out: declaring or
  -- changing it keeps the schedule revision, and the runs taken before it stay
  -- current for ingestion and prune.
  -- EP-291: a ClickHouse app database's runs form a chain of native backups.
  let producer = if db ^. #engine == ClickHouse && not (appOwned db) then renderInventoryAppDatabaseClickHouseChainCronJob else renderInventoryAppDatabaseBackupCronJob
      schedule =
        producer
          (target ^. #objective)
          AppDatabaseBackup
            { namespace = namespaceText (db ^. #namespace)
            , appDatabase = appDatabaseNameText (db ^. #name)
            , server = databaseNameText (db ^. #server)
            , engine = db ^. #engine
            , clientImage = serverFound ^. #image
            , databases = map logicalDatabaseNameText (NE.toList (db ^. #logicalDatabases))
            , declaration = digestText (contentDigest (LBS.toStrict (encodeAppDatabases [db & #access .~ noAppDatabaseAccess])))
            , appOwner = if appOwned db then Just (appDatabaseUser (db ^. #name) OwnerRole) else Nothing
            }
          (target ^. #backend)
          7
  -- EP-290: on a server whose schedule is the chain producer, the server's
  -- points hold this app database, so its own schedule stops firing. It
  -- stays, suspended, as the template of an on-demand backup; the schedule
  -- revision does not cover @suspend@, so its earlier runs stay current.
  scheduleValue <-
    suspendWhen (serverFound ^. #chained)
      <$> first (invalid (Just owner) . T.pack . show) (Yaml.decodeEither' schedule :: Either Yaml.ParseException Value)
  (bundle, native) <-
    compileAppDatabase
      digestOf
      AppDatabaseInput
        { appDatabase = db
        , owner = owner
        , cluster = cluster
        , namespaceResource = namespaceId
        , server = stateful ^. #identity
        , recovery = recovery
        , source = source
        , backupSchedule = Just scheduleValue
        }
  bound <- traverse (bindOne owner bundle) native
  let nativeById = Map.fromList bound
  unless
    (Map.size nativeById == length native && Set.fromList (map fst native) == Map.keysSet nativeById)
    (Left (invalid (Just owner) "app-database native members share an identity"))
  -- A retired reader (EP-206) stays declared; it is refused while an accepted
  -- workload outside the scope still binds its credential or user.
  let members = [member | Managed member <- declarations bundle]
      retiredRoles = [role | member <- members, DatabaseUserSpec _ role LoginClosed _ extension <- [member ^. #spec], isJust (extension ^. #reader)]
      retiredSecrets = Set.fromList [appDatabaseNameText (db ^. #name) <> "-" <> role | role <- retiredRoles]
      retired =
        Set.fromList
          ( [member ^. #identity | member <- members, Kubernetes _ "" _ _ name <- [member ^. #address], Set.member (nameText name) retiredSecrets]
              <> [member ^. #identity | member <- members, DatabaseUserSpec _ role LoginClosed _ _ <- [member ^. #spec], role `elem` retiredRoles]
          )
      readerConsumers =
        [ member
        | (other, (_, otherScope)) <- Map.toList (snapshotScopes snapshot)
        , bindsAppDatabases owner other
        , member <- scopeMembers otherScope
        , any (\case OrderedAfter producer -> Set.member producer retired; _ -> False) (member ^. #dependencies)
        ]
  unless
    (null readerConsumers)
    ( Left
        ( ( inventoryError "app-database-reader-in-use" "an accepted workload still binds a retired reader; remove its appDatabaseReaders binding first"
              & #scopes
              .~ [owner]
              & #resources
              .~ map (^. #identity) readerConsumers
              & #sources
              .~ [source]
          )
            :| []
        )
    )
  let withRestoreDependency = \case
        Managed member | DatabaseUserSpec _ _ _ _ extension <- member ^. #spec, isJust (extension ^. #reader) -> Managed (member & #dependencies %~ (<> map OrderedAfter (Set.toList (Set.fromList restoredDependencies))))
        other -> other
  scope <- mkScopeDeclaration owner [bundle {declarations = map withRestoreDependency (declarations bundle)}]
  pure (scope, nativeById)
  where
    digestOf value = contentDigest <$> canonicalValue value
    invalid owner message =
      inventoryError "invalid-app-database" message
        & #scopes
        .~ maybe [] pure owner
        & #sources
        .~ [source]
        & (:| [])
    bindOne owner bundle (resource, value) = do
      declaration <-
        maybe
          (Left (invalid (Just owner) "app-database native object has no declaration"))
          Right
          (lookup resource [(member ^. #identity, member) | Managed member <- declarations bundle])
      digest <- first (invalid (Just owner)) (digestOf value)
      (recompiled, bytes) <-
        first (:| []) $
          bindKubernetesObject
            KubernetesInput
              { resourceId = resource
              , ownerScope = owner
              , clusterId = cluster
              , inputObject = value
              , objectDigest = digest
              , lifecyclePolicy = declaration ^. #lifecycle
              , inputDataPolicy = declaration ^. #dataPolicy
              , inputSensitivity = declaration ^. #sensitivity
              , sourceLocation = declaration ^. #source
              }
      unless
        (recompiled {dependencies = declaration ^. #dependencies} == declaration)
        (Left (invalid (Just owner) "app-database native object changed during binding"))
      pure (resource, (declaration, bytes))

-- | EP-257: the refusals an app-owned database needs, as pure functions of
-- the declaration and the accepted snapshot. A review is admitted only at
-- the head it was planned against (@stale-head@), so they hold at admission.
--
-- An app-owned database needs PostgreSQL 18 or later, where a @CREATEROLE@
-- role administers only the roles it created; ownership, including the
-- owning role, is fixed when the database is created; and a role name is
-- server-wide, so the owning role may not be a name another accepted app
-- database on the server derives or owns, and no app database may derive a
-- user named as another's owning role.
ownershipRefusal :: ScopeSnapshot -> ScopeId -> Text -> ResourceId -> AppDatabase -> Either InventoryError ()
ownershipRefusal snapshot owner image stateful db = do
  when (appOwned db) $ case imageMajorVersion image of
    Just major | major >= 18 -> pure ()
    found -> Left (inventoryError "app-database-owned-server-version" ("an app-owned database needs PostgreSQL 18 or later; server " <> databaseNameText (db ^. #server) <> " runs " <> image <> maybe ", whose version cannot be read" (const "") found))
  case accepted of
    Just was | was /= desired -> Left (inventoryError "app-database-ownership-fixed" ("app database " <> appDatabaseNameText (db ^. #name) <> " was created " <> describe was <> " and is now declared " <> describe desired <> "; ownership is fixed at creation, so move the data to a new app database instead"))
    _ -> pure ()
  case [role | Just role <- [owningRole], role `elem` othersNames] of
    role : _ -> Left (inventoryError "app-database-owning-role-taken" ("role " <> role <> " is already a user or owning role of another app database on server " <> databaseNameText (db ^. #server)))
    [] -> pure ()
  case [user | user <- ownUsers, user `elem` othersOwningRoles] of
    user : _ -> Left (inventoryError "app-database-owning-role-taken" ("user " <> user <> " is another app database's owning role on server " <> databaseNameText (db ^. #server)))
    [] -> pure ()
  where
    owningRole = case db ^. #ownership of
      AppOwned (Just role) -> Just (roleNameText role)
      _ -> Nothing
    desired = case db ^. #ownership of
      NagareManaged -> Nothing
      AppOwned _ -> Just owningRole
    describe = maybe "Nagare-managed" (maybe "app-owned" ("app-owned through " <>))
    -- The accepted scope's ownership, read from its database member.
    accepted = case Map.lookup owner (snapshotScopes snapshot) of
      Just (_, scope) -> listToMaybe [ownedSpec spec | member <- scopeMembers scope, DatabaseName target _ <- [member ^. #address], target == stateful, let spec = member ^. #spec, isDatabaseSpec spec]
      Nothing -> Nothing
    ownedSpec = \case
      AppOwnedDatabase _ _ role _ _ _ -> Just (nameText <$> role)
      _ -> Nothing
    isDatabaseSpec = \case
      AppOwnedDatabase {} -> True
      LogicalDatabase {} -> True
      _ -> False
    others = [member | (other, (_, scope)) <- Map.toList (snapshotScopes snapshot), other /= owner, member <- scopeMembers scope]
    othersNames = [nameText user | member <- others, DatabaseUser target user <- [member ^. #address], target == stateful] <> othersOwningRoles
    othersOwningRoles = [nameText role | member <- others, DatabaseName target _ <- [member ^. #address], target == stateful, AppOwnedDatabase _ _ (Just role) _ _ _ <- [member ^. #spec]]
    ownUsers = [appDatabaseUser (db ^. #name) role | role <- appDatabaseRoles db]

-- | The major version in an image's tag: @postgres:18@ and
-- @postgres:18.1-bookworm\@sha256:…@ are 18.
imageMajorVersion :: Text -> Maybe Int
imageMajorVersion image = case T.breakOnEnd ":" (fst (T.breakOn "@" image)) of
  ("", _) -> Nothing
  (_, tag) -> case T.span isDigit tag of
    ("", _) -> Nothing
    (digits, _) -> readMaybe (T.unpack digits)

-- | Whether a scope's members can be workloads binding an app database: any
-- scope but the app databases' own, whose on-demand backups are ordered after
-- the schedule they copy and are not bindings.
bindsAppDatabases :: ScopeId -> ScopeId -> Bool
bindsAppDatabases owner other = other /= owner && not ("appdb-" `T.isPrefixOf` nameText (scopeName other))

-- | The accepted app-database scope a command names: @appdb-\<key\>@, where
-- the key is the pinned one or the app-database name.
namedAppDatabaseScope :: ScopeSnapshot -> Text -> Maybe Text -> Either Text ScopeDeclaration
namedAppDatabaseScope snapshot name pinned = do
  key <- mkLogicalKey (fromMaybe name pinned)
  owner <- mkScopeId Standalone ("appdb-" <> logicalKeyText key)
  scope <- maybe (Left ("app database " <> name <> " is not in accepted inventory history")) (Right . snd) (Map.lookup owner (snapshotScopes snapshot))
  unless
    (any (\member -> member ^. #executor == AppDatabaseExecutor) (scopeMembers scope))
    (Left ("accepted scope " <> nameText (scopeName owner) <> " is not an app database"))
  pure scope

-- | Retirement turns the users' logins and the declared access off, suspends
-- the backup schedule (F131), and keeps the databases and Secrets. It refuses
-- while any accepted member outside the scope is ordered after one of its
-- members (a workload binding it). The suspended schedule's receipt metadata,
-- and so its schedule revision, is unchanged, so earlier runs still ingest.
retireAppDatabaseScope ::
  ScopeSnapshot ->
  Map ResourceId (ManagedResource, ByteString) ->
  ScopeDeclaration ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
retireAppDatabaseScope snapshot native scope = do
  let owner = scopeId scope
      ours = Set.fromList (map (^. #identity) (scopeMembers scope))
      consumers =
        [ member
        | (other, (_, otherScope)) <- Map.toList (snapshotScopes snapshot)
        , bindsAppDatabases owner other
        , member <- scopeMembers otherScope
        , any (\case OrderedAfter producer -> Set.member producer ours; _ -> False) (member ^. #dependencies)
        ]
  unless
    (null consumers)
    ( Left
        ( ( inventoryError "app-database-in-use" "an accepted workload still binds this app database; remove the binding first"
              & #scopes
              .~ [owner]
              & #resources
              .~ map (^. #identity) consumers
          )
            :| []
        )
    )
  suspended <- withSchedules native scope "invalid-app-database-retirement" (KM.insert "suspend" (Bool True))
  revised <- reviseScope scope (map (\bundle -> bundle & #declarations %~ map (off suspended)) (scopeBundles scope))
  pure (revised, suspended)
  where
    off suspended = \case
      Managed member -> Managed (maybe (member & #spec %~ disable) fst (Map.lookup (member ^. #identity) suspended))
      other -> other
    disable = \case
      LogicalDatabase engine' migration runtime _ digest monitoring privileges -> LogicalDatabase engine' migration runtime False digest monitoring privileges
      AppOwnedDatabase engine' owner' owningRole _ digest closed -> AppOwnedDatabase engine' owner' owningRole False digest closed
      DatabaseUserSpec engine' role _ digest access -> DatabaseUserSpec engine' role LoginClosed digest access
      other -> other

-- | Rewrite the @spec@ of the scope's backup CronJob in its accepted native
-- bytes: retirement and quiesce set @suspend: true@; resume deletes the key,
-- which the render never writes, so the accepted pre-quiesce bytes come back.
withSchedules ::
  Map ResourceId (ManagedResource, ByteString) ->
  ScopeDeclaration ->
  Text ->
  (KM.KeyMap Value -> KM.KeyMap Value) ->
  Either (NonEmpty InventoryError) (Map ResourceId (ManagedResource, ByteString))
withSchedules native scope code edit = Map.fromList <$> traverse rewrite [member | member <- scopeMembers scope, Kubernetes _ "batch" kind _ _ <- [member ^. #address], nameText kind == "cronjob"]
  where
    rewrite member = do
      bytes <- case Map.lookup (member ^. #identity) native of
        Just (accepted, bytes) | accepted == member -> Right bytes
        _ -> Left (refusal member "the backup schedule has no private native object")
      value <- first (refusal member . T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Value)
      changed <- case value of
        Object root | Just (Object spec) <- KM.lookup "spec" root -> Right (Object (KM.insert "spec" (Object (edit spec)) root))
        _ -> Left (refusal member "the backup schedule has no spec")
      changedBytes <- first (refusal member) (canonicalValue changed)
      let updated = member & #spec .~ NativeObject (contentDigest changedBytes)
      pure (member ^. #identity, (updated, changedBytes))
    refusal member message = (inventoryError code message & #scopes .~ [scopeId scope] & #resources .~ [member ^. #identity]) :| []

-- | The roles of an accepted app database's users that are quiesced
-- (EP-205); for an app-owned database whose logins a quiesce closed, also
-- @logins@ (EP-258).
quiescedRoles :: ScopeDeclaration -> [Text]
quiescedRoles scope =
  [role | member <- scopeMembers scope, DatabaseUserSpec _ role LoginQuiesced _ _ <- [member ^. #spec]]
    <> ["logins" | or [not (null closed) | member <- scopeMembers scope, AppOwnedDatabase _ _ _ True _ closed <- [member ^. #spec]]]

-- | The owner user of an accepted app-owned database (EP-257), and its database.
ownedAppDatabase :: ScopeDeclaration -> Maybe (Text, Text)
ownedAppDatabase scope = listToMaybe [(nameText owner', nameText db) | member <- scopeMembers scope, DatabaseName _ db <- [member ^. #address], AppOwnedDatabase _ owner' _ _ _ _ <- [member ^. #spec]]

-- | EP-258: record on an app-owned database the logins of the app a quiesce
-- or retirement closes, as the plan observed them, so the review lists them
-- and resume or a re-plan reopens exactly them. A Nagare-managed scope is
-- unchanged.
closeOwnedLogins :: [Text] -> ScopeDeclaration -> Either (NonEmpty InventoryError) ScopeDeclaration
closeOwnedLogins logins scope
  | isNothing (ownedAppDatabase scope) = Right scope
  | otherwise = reviseScope scope (map (#declarations %~ map close) (scopeBundles scope))
  where
    close = \case
      Managed member | AppOwnedDatabase engine' owner' role on digest _ <- member ^. #spec -> Managed (member & #spec .~ AppOwnedDatabase engine' owner' role on digest (Set.toList (Set.fromList logins)))
      other -> other

-- | Quiesce (EP-205) closes the chosen users' logins until resume, suspends
-- the backup schedule, and declares the @drain@ operation, which ends what is
-- still open and proves the app database idle. It refuses a quiesced or
-- retired app database, and a user set without the runtime user. Unlike
-- retirement it keeps the databases' declared access, and a workload binding
-- still resolves.
quiesceAppDatabaseScope ::
  Map ResourceId (ManagedResource, ByteString) ->
  ScopeDeclaration ->
  [Text] ->
  Text ->
  Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
quiesceAppDatabaseScope native scope roles stamp = do
  let owner = scopeId scope
      logins = [login | member <- scopeMembers scope, DatabaseUserSpec _ _ login _ _ <- [member ^. #spec]]
      owned = isJust (ownedAppDatabase scope)
  when (LoginQuiesced `elem` logins || not (null (quiescedRoles scope))) (Left (sessionRefusal owner "app-database-quiesced" "the app database is already quiesced; resume it first"))
  when (LoginClosed `elem` logins) (Left (sessionRefusal owner "invalid-app-database-quiesce" "a retired app database is not quiesced"))
  -- EP-258: an app-owned database always closes the app's logins, and its
  -- owner only when asked, so the app's migrator can run in the window.
  if owned
    then unless (all (`elem` ["runtime", "owner"]) roles) (Left (sessionRefusal owner "invalid-app-database-quiesce" "an app-owned database's quiesce closes the app's logins and takes only the user owner"))
    else do
      unless ("runtime" `elem` roles) (Left (sessionRefusal owner "invalid-app-database-quiesce" "quiesce always includes the runtime user"))
      unless (all (`elem` ["runtime", "migration"]) roles) (Left (sessionRefusal owner "invalid-app-database-quiesce" "quiesce takes the users runtime and migration"))
  suspended <- withSchedules native scope "invalid-app-database-quiesce" (KM.insert "suspend" (Bool True))
  revised <- sessionScope scope suspended (setLogin (`elem` roles) LoginQuiesced) "drain" DrainSessions stamp
  pure (revised, suspended)

-- | Resume (EP-205) reopens exactly the quiesced users' logins, gives the
-- backup schedule its accepted bytes back, and declares the @resume@
-- operation, which proves the server is the one the drain observed.
resumeAppDatabaseScope ::
  Map ResourceId (ManagedResource, ByteString) ->
  ScopeDeclaration ->
  Text ->
  Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
resumeAppDatabaseScope native scope stamp = do
  let owner = scopeId scope
      quiesced = quiescedRoles scope
  when (null quiesced) (Left (sessionRefusal owner "invalid-app-database-resume" "the app database is not quiesced"))
  -- EP-290: a covered app database's schedule stays suspended.
  resumed <- withSchedules native scope "invalid-app-database-resume" (if scopeServerChained native scope then KM.insert "suspend" (Bool True) else KM.delete "suspend")
  revised <- sessionScope scope resumed (reopenLogins . setLogin (`elem` quiesced) LoginOpen) "resume" ResumeSessions stamp
  pure (revised, resumed)

-- | Resume clears an app-owned database's closed logins (EP-258); the adapter
-- reopens exactly those the accepted scope listed.
reopenLogins :: DesiredSpec -> DesiredSpec
reopenLogins = \case
  AppOwnedDatabase engine' owner' role True digest _ -> AppOwnedDatabase engine' owner' role True digest []
  other -> other

setLogin :: (Text -> Bool) -> UserLogin -> DesiredSpec -> DesiredSpec
setLogin chosen login = \case
  DatabaseUserSpec engine' role _ digest access | chosen role -> DatabaseUserSpec engine' role login digest access
  other -> other

-- | The revised scope of a quiesce or resume: the users' specs, the
-- rewritten schedule, and the step's operation, keyed by its fixed name and
-- affecting the runtime user; a new stamp makes a new operation, so each
-- step runs once.
sessionScope ::
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  (DesiredSpec -> DesiredSpec) ->
  Text ->
  OperationKind ->
  Text ->
  Either (NonEmpty InventoryError) ScopeDeclaration
sessionScope scope schedules respec step kind' stamp = do
  let owner = scopeId scope
  -- The step affects the runtime user, or for an app-owned database the
  -- database member, which closes the app's logins (EP-258).
  runtime <- case [member | member <- scopeMembers scope, DatabaseUserSpec _ "runtime" _ _ _ <- [member ^. #spec]] <> [member | member <- scopeMembers scope, AppOwnedDatabase {} <- [member ^. #spec]] of
    [member] -> Right member
    _ -> Left (sessionRefusal owner "invalid-app-database-quiesce" "the app database has no runtime user")
  key <- first (sessionRefusal owner "invalid-app-database-quiesce") (mkLogicalKey (nameText (scopeName owner)))
  operationName <- first (sessionRefusal owner "invalid-app-database-quiesce") (mkName step)
  let operation =
        DeclaredOperation
          { identity = mintResourceId owner key operationName
          , affects = runtime ^. #identity :| []
          , inputs = [ContentInput (contentDigest (TE.encodeUtf8 (step <> " at " <> stamp)))]
          , recovery = VerifyBeforeRetry
          , operationKind = kind'
          }
      member' resource = case Map.lookup (resource ^. #identity) schedules of
        Just (rewritten, _) -> rewritten
        Nothing -> resource & #spec %~ respec
      revise = \case
        Managed resource -> Managed (member' resource)
        other -> other
      bundles = map (#declarations %~ map revise) (scopeBundles scope)
  case bundles of
    first' : rest -> reviseScope scope ((first' & #operations %~ ((operation :) . filter (\existing -> existing ^. #identity /= operation ^. #identity))) : rest)
    [] -> Left (sessionRefusal owner "invalid-app-database-quiesce" "the app-database scope has no bundle")

sessionRefusal :: ScopeId -> Text -> Text -> NonEmpty InventoryError
sessionRefusal owner code message = (inventoryError code message & #scopes .~ [owner]) :| []

-- | Whether an accepted schedule's native bytes are suspended, as a retired
-- app database's are.
scheduleSuspended :: ByteString -> Bool
scheduleSuspended bytes = case Yaml.decodeEither' bytes :: Either Yaml.ParseException Value of
  Right (Object root) | Just (Object spec) <- KM.lookup "spec" root -> KM.lookup "suspend" spec == Just (Bool True)
  _ -> False

-- | The accepted members an app database's schedule reads (EP-202): the
-- CronJob and signing Secret of its own scope, and the StatefulSet and claim
-- of the server its users live in, which the server's scope owns.
data AppDatabaseScheduleSource = AppDatabaseScheduleSource
  { scope :: !ScopeDeclaration
  , serverScope :: !ScopeDeclaration
  , statefulSet :: !ManagedResource
  , claim :: !ManagedResource
  , schedule :: !ManagedResource
  , signing :: !ManagedResource
  }
  deriving stock (Generic, Eq, Show)

appDatabaseScheduleSource :: ScopeSnapshot -> ResourceId -> Text -> Text -> Either Text AppDatabaseScheduleSource
appDatabaseScheduleSource snapshot cluster namespaceName appDatabase = do
  let scheduleName = appDatabaseBackupScheduleName appDatabase
      scopes = map snd (Map.elems (snapshotScopes snapshot))
      address api kind = kubernetesAddress cluster api kind (Just namespaceName)
      at target scope' = [member | member <- scopeMembers scope', member ^. #address == target]
  cronAddress <- address "batch/v1" "CronJob" scheduleName
  signingAddress <- address "v1" "Secret" (scheduleName <> "-signing")
  (owner, cron) <- case [(scope', member) | scope' <- scopes, member <- at cronAddress scope'] of
    [single] -> Right single
    _ -> Left "app-database schedule requires one accepted backup CronJob"
  signingSecret <- case at signingAddress owner of
    [single] -> Right single
    _ -> Left "app-database schedule requires one accepted backup signing Secret"
  statefulId <- case [target | member <- scopeMembers owner, DatabaseUser target _ <- [member ^. #address]] of
    target : _ -> Right target
    [] -> Left "app-database backup scope names no server"
  (server, stateful) <- case [(scope', member) | scope' <- scopes, member <- scopeMembers scope', member ^. #identity == statefulId] of
    [single] -> Right single
    _ -> Left "app-database schedule requires its accepted server StatefulSet"
  pvcAddress <- case stateful ^. #address of
    Kubernetes _ _ _ _ serverName -> address "v1" "PersistentVolumeClaim" (dbPvcName (nameText serverName))
    _ -> Left "app-database server has no Kubernetes address"
  pvc <- case at pvcAddress server of
    [single] -> Right single
    _ -> Left "app-database schedule requires one accepted server PVC"
  pure (AppDatabaseScheduleSource owner server stateful pvc cron signingSecret)

-- | Rotation is one forward-only operation on one user member, keyed by the
-- role: a new stamp makes a new operation, so each rotation runs once.
rotateAppDatabaseScope :: ScopeDeclaration -> Text -> Text -> Either (NonEmpty InventoryError) ScopeDeclaration
rotateAppDatabaseScope scope role stamp = do
  let owner = scopeId scope
      users = [member | member <- scopeMembers scope, DatabaseUserSpec _ memberRole _ _ _ <- [member ^. #spec], memberRole == role]
  unless (null (quiescedRoles scope)) (Left (sessionRefusal owner "app-database-quiesced" "the app database is quiesced; resume it before rotating a credential"))
  user <- case users of
    [member] -> Right member
    _ -> Left (single owner ("the app database has no " <> role <> " user"))
  key <- first (single owner) (mkLogicalKey (nameText (scopeName owner)))
  operationName <- first (single owner) (mkName ("rotate-" <> role))
  let operation =
        DeclaredOperation
          { identity = mintResourceId owner key operationName
          , affects = user ^. #identity :| []
          , inputs = [ContentInput (contentDigest (TE.encodeUtf8 ("rotate " <> role <> " at " <> stamp)))]
          , recovery = VerifyBeforeRetry
          , operationKind = RotateCredential
          }
      replace bundle = bundle & #operations %~ ((operation :) . filter (\existing -> existing ^. #identity /= operation ^. #identity))
  case scopeBundles scope of
    first' : rest -> reviseScope scope (replace first' : rest)
    [] -> Left (single owner "the app-database scope has no bundle")
  where
    single owner message = (inventoryError "invalid-app-database-rotation" message & #scopes .~ [owner]) :| []

-- | One accepted app database, as @db app-database list@ shows it.
data AppDatabaseRow = AppDatabaseRow
  { name :: !Text
  , server :: !Text
  , namespace :: !Text
  , engine :: !Text
  , databases :: ![Text]
  , retired :: !Bool
  , quiesced :: !Bool
  }
  deriving stock (Generic, Eq, Show)

appDatabaseRows :: ScopeSnapshot -> [AppDatabaseRow]
appDatabaseRows snapshot =
  [ AppDatabaseRow
      (fromMaybe (nameText (scopeName owner)) (T.stripPrefix "appdb-" (nameText (scopeName owner))))
      serverName
      serverNamespace
      engineText
      [nameText db | member <- members, DatabaseName _ db <- [member ^. #address]]
      -- A retired reader does not retire the app database (EP-206).
      (and [login == LoginClosed | member <- members, DatabaseUserSpec _ "runtime" login _ _ <- [member ^. #spec]])
      (or [login == LoginQuiesced | member <- members, DatabaseUserSpec _ _ login _ _ <- [member ^. #spec]])
  | (owner, (_, scope)) <- Map.toList (snapshotScopes snapshot)
  , "appdb-" `T.isPrefixOf` nameText (scopeName owner)
  , let members = filter ((== AppDatabaseExecutor) . (^. #executor)) (scopeMembers scope)
  , (stateful, engineText) : _ <- [[(target, engine') | member <- members, DatabaseUser target _ <- [member ^. #address], DatabaseUserSpec engine' _ _ _ _ <- [member ^. #spec]]]
  , let (serverName, serverNamespace) = fromMaybe ("?", "?") (Map.lookup stateful statefulSets)
  ]
  where
    statefulSets =
      Map.fromList
        [ (member ^. #identity, (nameText name, nameText ns))
        | (_, (_, scope)) <- Map.toList (snapshotScopes snapshot)
        , member <- scopeMembers scope
        , Kubernetes _ "apps" _ (Just ns) name <- [member ^. #address]
        ]

scopeMembers :: ScopeDeclaration -> [ManagedResource]
scopeMembers scope = [member | bundle <- scopeBundles scope, Managed member <- declarations bundle]

-- | A revision of an accepted scope keeps its config digest and overrides.
reviseScope :: ScopeDeclaration -> [ResourceBundle] -> Either (NonEmpty InventoryError) ScopeDeclaration
reviseScope scope bundles = do
  base <- mkScopeDeclaration (scopeId scope) bundles
  pure $ withScopeOverrides (scopeOverrides scope) $ case scopeConfigDigest scope of
    Nothing -> base
    Just digest -> withScopeConfigDigest digest base
