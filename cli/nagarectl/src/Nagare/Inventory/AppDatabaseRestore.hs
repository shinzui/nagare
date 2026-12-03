-- | Reviewed scratch restore of one app database (EP-202). The archive is an
-- accepted, ingested scheduled run of that app database; the Job rereads and
-- checks its exact bytes, then, as the server's administrator, loads it under
-- scratch names owned by the app's migration user with the declared access.
-- No other app database's names are touched, and the target server is pinned
-- to its recorded incarnations. After losing the server, the run is verified
-- with its escrowed key instead (F145), because ingestion needs the cluster's
-- signing Secret and the server's old incarnation. On a PostgreSQL server
-- whose schedule is a chain (EP-290), the run may instead be a chain point of
-- the server: the Job combines it privately and dumps only this app's
-- database, and the load is the same.
module Nagare.Inventory.AppDatabaseRestore
  ( AppDatabaseRestoreRequest (..)
  , RestoreRun (..)
  , EscrowedRun (..)
  , RestoreTarget (..)
  , ClickHouseSource (..)
  , compileAppDatabaseRestoreScope
  , appDatabaseRestoreShell
  , appDatabaseRebuiltShell
  )
where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend, storeObjectUrl)
import Nagare.Database.AppDatabase.Backup (appDatabaseBackupKeyPrefix)
import Nagare.Database.AppDatabase.Sql (RoleRestore (..), renderRestoreRoles, renderScratchRestore)
import Nagare.Database.Backup (appDatabaseBackupExt, appOwnedBackupFormat, manualDatabaseJobName)
import Nagare.Database.Backup.ClickHouseChain (chChainFormat)
import Nagare.Database.Backup.PostgresChain (pgChainFormat)
import Nagare.Database.ChainRestore (appDatabaseChainDump, chainScratchSize, renderAppDatabaseChainRestoreJob, renderAppDatabaseClickHouseChainRestoreJob)
import Nagare.Database.Restore (ClickHouseSource (..), RestoreJobInputs (..), VerifiedRestoreSource (..), clickHouseArchive, clickHouseBackupsDirShell, clickHouseFrom, clickHousePlace, clickHouseRemove, renderAppDatabaseRestoreJob)
import Nagare.Dsl.AppDatabase (DatabasePrivileges, noDatabasePrivileges)
import Nagare.Dsl.Database (Engine (..), dbSecretName, parseEngine)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..))
import Nagare.Inventory.ChainRestore (chainRestoreLinks, chainedRun, evidenceChainLinks)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.LineageHistory (RebuildLineage (..))
import Nagare.Inventory.Restore (metadataText, scratchDatabaseName)
import Nagare.Inventory.RestoreNative (acceptedValue, sameCluster)
import Nagare.Inventory.ScheduledReceipt (ScheduledReceiptEvidence (..))
import Nagare.Inventory.Store (ScopeRevision (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy (DataPolicy (Stateless), LifecyclePolicy (DeleteWhenUnreferenced), RecoveryClass (VerifyBeforeRetry), Sensitivity (Private))
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data AppDatabaseRestoreRequest = AppDatabaseRestoreRequest
  { appDatabase :: !Text
  , namespace :: !Text
  , restoreId :: !Text
  , appScope :: !ScopeDeclaration
  -- ^ the accepted @appdb-@ scope
  , serverScope :: !ScopeDeclaration
  -- ^ the accepted scope of the server the app database lives in
  , run :: !RestoreRun
  -- ^ the scheduled run to restore
  , targetStatefulUid :: !PhysicalIdentity
  , targetPvcUid :: !PhysicalIdentity
  , backend :: !StoreBackend
  , source :: !SourceLocation
  , target :: !RestoreTarget
  , serverRevision :: !ScopeRevision
  -- ^ the server scope's accepted revision, which admission re-checks
  , chainBases :: ![RestoreRun]
  -- ^ EP-291: for a ClickHouse chain point, the runs it depends on, oldest
  -- first, vouched for as the run itself is
  , fromServer :: !Bool
  -- ^ EP-290: the run and its bases are chain points of the app database's
  -- PostgreSQL server, not runs of its own schedule
  }
  deriving stock (Generic, Eq, Show)

-- | What vouches for the run: its accepted ingestion, or its escrowed key.
data RestoreRun
  = IngestedRun !ScopeDeclaration
  | FromEscrow !EscrowedRun
  deriving stock (Eq, Show)

-- | A run of the server's previous incarnation, verified without the cluster.
-- It restores only into the incarnation a converged rebuild created from the
-- volume the escrow binds, the same exception to ADR 27 a server's own restore
-- takes. The server's volume may start fresh: its own backup never holds an app
-- database.
data EscrowedRun = EscrowedRun
  { backupId :: !Text
  , databases :: ![Text]
  -- ^ the databases the run's signed receipt says it holds
  , lineage :: !RebuildLineage
  , escrowPvcUid :: !PhysicalIdentity
  , evidence :: !ScheduledReceiptEvidence
  }
  deriving stock (Generic, Eq, Show)

-- | Scratch names beside the live databases, or (M6) the declared databases
-- themselves after a server rebuild, which must still be empty.
data RestoreTarget = ScratchTarget | RebuiltTarget
  deriving stock (Eq, Show)

compileAppDatabaseRestoreScope ::
  AppDatabaseRestoreRequest ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either (NonEmpty InventoryError) (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileAppDatabaseRestoreScope request native = do
  let appName = request ^. #appDatabase
      ns = request ^. #namespace
      appMembers = members (request ^. #appScope)
  unless
    (T.length (request ^. #restoreId) <= 20 && T.all (\c -> c `elem` ['a' .. 'z'] || c `elem` ['0' .. '9']) (request ^. #restoreId) && not (T.null (request ^. #restoreId)))
    (Left (invalid "restore ID must be 1-20 lowercase letters or digits"))
  facts <- runFacts
  -- An app-owned database (EP-258) restores as its owner and declared
  -- database owner, with its role file before its data.
  let owned = listToMaybe [(nameText owner', maybe (nameText owner') nameText role) | member <- appMembers, AppOwnedDatabase _ owner' role _ _ _ <- [member ^. #spec]]
  (engine, migration, runtime, declaredDatabases, stateful) <- case ( [(engineText, nameText user, role) | member <- appMembers, DatabaseUser _ user <- [member ^. #address], DatabaseUserSpec engineText role _ _ _ <- [member ^. #spec]]
                                                                    , [(nameText db, target) | member <- appMembers, DatabaseName target db <- [member ^. #address]]
                                                                    ) of
    ([(engineText, owner', "owner")], dbs@((_, target) : _))
      | Just engine <- parseEngine engineText
      , isJust owned ->
          Right (engine, owner', owner', sort (map fst dbs), target)
    (users@((engineText, _, _) : _), dbs@((_, target) : _))
      | Just engine <- parseEngine engineText
      , [migration] <- [user | (_, user, "migration") <- users]
      , [runtime] <- [user | (_, user, "runtime") <- users] ->
          Right (engine, migration, runtime, sort (map fst dbs), target)
    _ -> Left (invalid "the app database scope has no users and databases")
  -- EP-207: the databases the run holds. A run taken before a logical
  -- database was declared does not hold it; one ingested before EP-207 was
  -- ingested under its own revision, so the declared databases are its.
  databases <- case heldDatabases facts of
    Nothing -> Right declaredDatabases
    Just recorded
      | held <- sort recorded
      , not (null held)
      , all (`elem` declaredDatabases) held ->
          Right held
      | otherwise -> Left (invalid "the backup holds a database this app database no longer declares")
  serverStateful <- case [member | member <- members (request ^. #serverScope), member ^. #identity == stateful] of
    [member] -> Right member
    _ -> Left (invalid "the server scope lacks the app database's StatefulSet")
  server <- case serverStateful ^. #address of
    Kubernetes _ "apps" _ (Just _) name -> Right (nameText name)
    _ -> Left (invalid "the app database's server has no StatefulSet address")
  let byAddress objectKind name = [member | member <- members (request ^. #serverScope), Kubernetes _ "" k (Just n) nativeName <- [member ^. #address], nameText k == objectKind, nameText n == ns, nameText nativeName == name]
  pvc <- case byAddress "persistentvolumeclaim" (dbPvcName server) of
    [member] -> Right member
    _ -> Left (invalid "the server scope has no unique PVC")
  credential <- case byAddress "secret" (dbSecretName server) of
    [member] -> Right member
    _ -> Left (invalid "the server scope has no unique administrator credential")
  rebuild <- case request ^. #run of
    IngestedRun _ -> Right []
    FromEscrow escrowed -> do
      let lineage' = escrowed ^. #lineage
      unless
        (request ^. #target == RebuiltTarget)
        (Left (invalid "an escrowed run restores only into a rebuilt server's declared databases"))
      unless
        (lineage' ^. #resource == pvc ^. #identity && lineage' ^. #incarnation == request ^. #targetPvcUid)
        (Left (invalid "the server's volume is not the incarnation a reviewed rebuild created; ingest the run and restore it instead"))
      unless
        (Just (escrowed ^. #escrowPvcUid) == lineage' ^. #proof . #predecessor)
        (Left (invalid "the backup was verified with the escrow of another incarnation than the rebuild's predecessor"))
      Right
        [ ("restore.rebuild.review", digestText (lineage' ^. #review))
        , ("restore.rebuild.predecessor", physicalIdentityText (escrowed ^. #escrowPvcUid))
        ]
  statefulValue <- acceptedValue invalid native serverStateful
  _ <- acceptedValue invalid native pvc
  _ <- acceptedValue invalid native credential
  cluster <- case serverStateful ^. #address of
    Kubernetes clusterId _ _ _ _ -> Right clusterId
    _ -> Left (invalid "the server has no Kubernetes address")
  unless (all (sameCluster cluster) [pvc, credential]) (Left (invalid "restore resources belong to different clusters"))
  clientImage <- first invalid (containerImage statefulValue)
  let RunFacts backupId objectUrl receiptUrl checksum receiptDigest objectVersion receiptVersion _ backupScope receiptJobs = facts
      keyPrefix = if request ^. #fromServer then "databases/" <> server <> "/" else appDatabaseBackupKeyPrefix ns appName
      format = if request ^. #fromServer then pgChainFormat else chChainFormat
      sourceScope = scopeId (if request ^. #fromServer then request ^. #serverScope else request ^. #appScope)
      chained = case request ^. #run of
        IngestedRun scope -> chainedRun scope
        FromEscrow escrowed -> isJust (scheduledChain (scheduledReceipt (escrowed ^. #evidence)))
  unless (chained || null (request ^. #chainBases)) (Left (invalid "only a chain point restores with bases"))
  if request ^. #fromServer
    then unless (chained && engine == Postgres) (Left (invalid "only a PostgreSQL app database restores from a chain point of its server"))
    else when (chained && (engine /= ClickHouse || isJust owned)) (Left (invalid "only a ClickHouse app database restores from a chain point"))
  -- EP-291: the full and the point, each pinned and checked as one chain of
  -- this app database's source and incarnation.
  chainLinks <-
    if not chained
      then Right Nothing
      else fmap Just . first invalid $ case (request ^. #run, request ^. #chainBases) of
        (IngestedRun selected, bases)
          | Just scopes <- traverse (\case IngestedRun scope -> Just scope; FromEscrow _ -> Nothing) bases ->
              chainRestoreLinks format (request ^. #backend) keyPrefix (scopeIdText sourceScope) scopes selected
        (FromEscrow selected, bases)
          | Just escrowed <- traverse (\case FromEscrow one -> Just one; IngestedRun _ -> Nothing) bases ->
              evidenceChainLinks format (request ^. #backend) keyPrefix (map (^. #evidence) escrowed) (selected ^. #evidence)
        _ -> Left "a chain point's bases are vouched for differently than the point"
  let baseJobs = concat [[member ^. #identity | member <- members scope] | IngestedRun scope <- request ^. #chainBases]
  baseReceipts <- traverse (first invalid . mkContentDigest . (^. #receiptSha256)) (maybe [] (\links -> take (length links - 1) links) chainLinks)
  unless
    ( objectUrl == storeObjectUrl (request ^. #backend) (keyPrefix <> backupId <> "." <> (if chained then format else maybe (appDatabaseBackupExt engine) (const appOwnedBackupFormat) owned))
        && receiptUrl == objectUrl <> ".receipt.json"
        && all (not . T.null) [objectVersion, receiptVersion]
    )
    (Left (invalid "the backup has another address or lacks exact versions"))
  -- EP-290: a server point restores beside the live databases only from the
  -- incarnation that runs now.
  case request ^. #run of
    IngestedRun scope
      | request ^. #fromServer
      , request ^. #target == ScratchTarget ->
          unless
            ( Map.lookup "scheduled.backup.source.statefulset.uid" (scopeOverrides scope) == Just (physicalIdentityText (request ^. #targetStatefulUid))
                && Map.lookup "scheduled.backup.source.pvc.uid" (scopeOverrides scope) == Just (physicalIdentityText (request ^. #targetPvcUid))
            )
            (Left (invalid "the server point was taken from another incarnation of the server than the one running; restore it with --rebuilt"))
    _ -> Right ()
  scratches <- traverse (\db -> (db,) <$> first invalid (scratchDatabaseName db (request ^. #restoreId))) databases
  -- Every logical database carries the same declared privileges (EP-208).
  let declared = fromMaybe noDatabasePrivileges (listToMaybe [privileges | member <- appMembers, LogicalDatabase _ _ _ _ _ _ privileges <- [member ^. #spec]])
  let targets = if request ^. #target == RebuiltTarget then databases else map snd scratches
  (firstScratch, firstDatabase) <- case (targets, databases) of
    (target : _, database : _) -> Right (target, database)
    _ -> Left (invalid "the app database has no databases")
  owner <- first invalid (mkScopeId Standalone ("appdb-restore-" <> ns <> "-" <> appName <> "-" <> request ^. #restoreId))
  key <- first invalid (mkLogicalKey (request ^. #restoreId))
  jobRole <- first invalid (mkName "job")
  proofRole <- first invalid (mkName "restore")
  let jobId = mintResourceId owner key jobRole
      proofId = mintResourceId owner key proofRole
      jobName = manualDatabaseJobName "nagare-dbrestore-" appName (request ^. #restoreId)
      inputs =
        RestoreJobInputs
          { namespace = ns
          , jobName = jobName
          , engine = engine
          , clientImage = clientImage
          , serviceHost = server
          , secretName = dbSecretName server
          , name = server
          , sourceUrl = objectUrl
          , liveTarget = False
          , verifiedSource = Just (VerifiedRestoreSource receiptUrl (digestText receiptDigest) checksum firstScratch 0 (Just objectVersion) (Just receiptVersion))
          , backend = request ^. #backend
          }
  let source = case chainLinks of
        Just links
          | Just full <- listToMaybe links
          , Just point <- listToMaybe (reverse links) ->
              ClickHouseChain (full ^. #run) (point ^. #run)
        _ -> ClickHouseZip
      shell = case (owned, request ^. #target) of
        (Just (owner', databaseOwner'), ScratchTarget) -> appOwnedRestoreShell server owner' databaseOwner' scratches False
        (Just (owner', databaseOwner'), RebuiltTarget) -> appOwnedRestoreShell server owner' databaseOwner' [(db, db) | db <- databases] True
        (Nothing, ScratchTarget) -> appDatabaseRestoreShell source engine declared server scratches migration runtime
        (Nothing, RebuiltTarget) -> appDatabaseRebuiltShell source engine server databases (request ^. #restoreId)
  job' <- case chainLinks of
    Nothing -> Right (renderAppDatabaseRestoreJob inputs shell)
    Just links
      | request ^. #fromServer -> do
          size <- metadataText invalid "annotations" "nagare.dev/size" statefulValue
          scratchSize <- first invalid (chainScratchSize size)
          Right (renderAppDatabaseChainRestoreJob inputs shell (appDatabaseChainDump backupId firstDatabase (fst <$> owned)) scratchSize links)
      | otherwise -> Right (renderAppDatabaseClickHouseChainRestoreJob inputs shell links)
  rendered <- first (invalid . T.pack . show) (Yaml.decodeEither' job' :: Either Yaml.ParseException Value)
  job <- first invalid (annotate rendered [("nagare.dev/restore-id", request ^. #restoreId), ("nagare.dev/restore-backup-object", objectUrl), ("nagare.dev/restore-target-statefulset", resourceIdText stateful), ("nagare.dev/restore-target-statefulset-uid", physicalIdentityText (request ^. #targetStatefulUid)), ("nagare.dev/restore-target-pvc", resourceIdText (pvc ^. #identity)), ("nagare.dev/restore-target-pvc-uid", physicalIdentityText (request ^. #targetPvcUid)), ("nagare.dev/restore-target-database", firstScratch)])
  canonical <- first invalid (canonicalValue job)
  (bound, bytes) <-
    first
      (:| [])
      ( bindKubernetesObject
          KubernetesInput
            { resourceId = jobId
            , ownerScope = owner
            , clusterId = cluster
            , inputObject = job
            , objectDigest = contentDigest canonical
            , lifecyclePolicy = DeleteWhenUnreferenced
            , inputDataPolicy = Stateless
            , inputSensitivity = Private
            , sourceLocation = request ^. #source
            }
      )
  let member = bound {dependencies = sort (map OrderedAfter ([serverStateful ^. #identity, pvc ^. #identity, credential ^. #identity] <> receiptJobs <> baseJobs))}
      proof = DeclaredOperation proofId (jobId :| []) (sort ([ContentInput (contentDigest bytes), ContentInput receiptDigest] <> map ContentInput baseReceipts)) VerifyBeforeRetry RestoreData
      overrides =
        Map.fromList $
          rebuild
            <> [("restore.backup.scope", scopeIdText selected) | Just selected <- [backupScope]]
            <> [("restore.backup.chain", T.intercalate "," (map (^. #run) links)) | Just links <- [chainLinks]]
            <> [ ("restore.id", request ^. #restoreId)
               , ("restore.app-database", appName)
               , ("restore.namespace", ns)
               , ("restore.backup.id", backupId)
               , ("restore.backup.object", objectUrl)
               , ("restore.backup.receipt", receiptUrl)
               , ("restore.backup.receipt.digest", digestText receiptDigest)
               , ("restore.backup.sha256", checksum)
               , ("restore.target.scope", scopeIdText (scopeId (request ^. #serverScope)))
               , ("restore.target.generation", T.pack (show (generationNumber (revisionGeneration (request ^. #serverRevision)))))
               , ("restore.target.revision", digestText (revisionDigest (request ^. #serverRevision)))
               , ("restore.target.statefulset", resourceIdText stateful)
               , ("restore.target.statefulset.uid", physicalIdentityText (request ^. #targetStatefulUid))
               , ("restore.target.pvc", resourceIdText (pvc ^. #identity))
               , ("restore.target.pvc.uid", physicalIdentityText (request ^. #targetPvcUid))
               , ("restore.target.databases", T.intercalate "," targets)
               , ("restore.target.kind", if request ^. #target == RebuiltTarget then "rebuilt" else "scratch")
               ]
  base <- mkScopeDeclaration owner [ResourceBundle [Managed member] [] [] [] [proof] []]
  pure (withScopeOverrides overrides (withScopeConfigDigest (contentDigest canonical) base), Map.singleton jobId (member, bytes))
  where
    runFacts = case request ^. #run of
      -- An ingested run of exactly this app database.
      IngestedRun scope -> do
        let receipt = scopeOverrides scope
            required key = maybe (Left (invalid ("accepted backup lacks " <> key))) Right (Map.lookup key receipt)
        sourceScope <- required "scheduled.backup.source.scope"
        if request ^. #fromServer
          then
            unless
              (sourceScope == scopeIdText (scopeId (request ^. #serverScope)) && isNothing (Map.lookup "scheduled.backup.source.kind" receipt))
              (Left (invalid "the backup is not an ingested run of this app database's server"))
          else do
            kind <- required "scheduled.backup.source.kind"
            unless
              (sourceScope == scopeIdText (scopeId (request ^. #appScope)) && kind == "app-database")
              (Left (invalid "the backup is not an ingested run of this app database"))
        RunFacts
          <$> required "scheduled.backup.id"
          <*> required "scheduled.backup.object"
          <*> required "scheduled.backup.receipt"
          <*> required "scheduled.backup.object.sha256"
          <*> (required "scheduled.backup.receipt.digest" >>= first invalid . mkContentDigest)
          <*> required "scheduled.backup.object.version"
          <*> required "scheduled.backup.receipt.version"
          <*> pure (T.splitOn "," <$> Map.lookup "scheduled.backup.databases" receipt)
          <*> pure (Just (scopeId scope))
          <*> pure [member ^. #identity | member <- members scope]
      FromEscrow escrowed ->
        let checked = escrowed ^. #evidence
            object' = scheduledObjectAddress (scheduledReceipt checked)
         in Right
              RunFacts
                { factBackupId = escrowed ^. #backupId
                , factObject = object'
                , factReceipt = object' <> ".receipt.json"
                , factChecksum = scheduledSha256 (scheduledReceipt checked)
                , factReceiptDigest = scheduledReceiptDigest checked
                , factObjectVersion = scheduledObjectVersion checked
                , factReceiptVersion = scheduledReceiptVersion checked
                , -- A server point's receipt names no databases; it holds
                  -- every database the server had.
                  heldDatabases = if request ^. #fromServer then Nothing else Just (escrowed ^. #databases)
                , factScope = Nothing
                , factJobs = []
                }
    members scope = [member | bundle <- scopeBundles scope, Managed member <- declarations bundle]
    invalid message =
      (inventoryError "invalid-app-database-restore" message & #scopes .~ [scopeId (request ^. #appScope)] & #sources .~ [request ^. #source]) :| []
    annotate value pairs = case value of
      Object root
        | Just (Object metadata) <- KM.lookup "metadata" root ->
            Right (Object (KM.insert "metadata" (Object (KM.insert "annotations" (object [fromString' k .= v | (k, v) <- pairs]) metadata)) root))
      _ -> Left "app-database restore Job lacks metadata"
    fromString' = Key.fromText
    containerImage value = case value of
      Object root
        | Just (Object spec) <- KM.lookup "spec" root
        , Just (Object template) <- KM.lookup "template" spec
        , Just (Object podSpec) <- KM.lookup "spec" template
        , Just (Array containers) <- KM.lookup "containers" podSpec
        , [Object container] <- V.toList containers
        , Just (String found) <- KM.lookup "image" container ->
            Right found
      _ -> Left "server StatefulSet has no single container image"

-- | What the restore needs of a run, however it was vouched for.
data RunFacts = RunFacts
  { factBackupId :: !Text
  , factObject :: !Text
  , factReceipt :: !Text
  , factChecksum :: !Text
  , factReceiptDigest :: !ContentDigest
  , factObjectVersion :: !Text
  , factReceiptVersion :: !Text
  , heldDatabases :: !(Maybe [Text])
  , factScope :: !(Maybe ScopeId)
  , factJobs :: ![ResourceId]
  }

-- | M6: load into the declared databases of a rebuilt server, re-applied
-- empty by the app-database scope. Each engine first refuses a database that
-- already holds data; PostgreSQL then loads the dump keeping owners and ACLs,
-- ClickHouse restores the archive into the existing empty databases under
-- their own names (grants are kept by name).
appDatabaseRebuiltShell :: ClickHouseSource -> Engine -> Text -> [Text] -> Text -> Text
appDatabaseRebuiltShell source ClickHouse server databases restoreKey =
  let archive = clickHouseArchive source ("nagare-rebuild-" <> restoreKey)
      list = T.intercalate ", " ["'" <> db <> "'" | db <- databases]
   in "set -e; ch() { clickhouse-client -h "
        <> server
        <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" --query \"$1\"; }; "
        <> "test \"$(ch \"SELECT count() FROM system.databases WHERE name IN ("
        <> list
        <> ")\")\" = "
        <> T.pack (show (length databases))
        <> " || { echo \"the declared databases are not all present; re-apply the app database first\" >&2; exit 4; }; "
        <> "tables=\"$(ch \"SELECT count() FROM system.tables WHERE database IN ("
        <> list
        <> ")\")\"; test \"$tables\" = 0 || { echo \"the declared databases already hold $tables tables; refusing to restore over data\" >&2; exit 3; }; "
        <> "ARCHIVE=\"/source-data/backups/"
        <> archive
        <> "\"; test ! -e \"$ARCHIVE\"; "
        <> clickHouseBackupsDirShell
        <> clickHousePlace source
        <> "ch \"RESTORE "
        <> T.intercalate ", " ["DATABASE " <> db | db <- databases]
        <> " FROM "
        <> clickHouseFrom source archive
        <> "\"; "
        <> clickHouseRemove source
appDatabaseRebuiltShell _ _ server databases _ =
  "set -e; "
    <> T.concat
      [ "relations=\"$(psql -tA -v ON_ERROR_STOP=1 -h "
          <> server
          <> " -U \"$POSTGRES_USER\" -d "
          <> db
          <> " -c \"select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname not in ('pg_catalog', 'information_schema') and n.nspname not like 'pg_toast%' and n.nspname not like 'pg_temp%'\")\"; "
          <> "test \"$relations\" = 0 || { echo \"database "
          <> db
          <> " already holds $relations relations; refusing to restore over data\" >&2; exit 3; }; "
          <> "pg_restore --exit-on-error -h "
          <> server
          <> " -U \"$POSTGRES_USER\" -d "
          <> db
          <> " /dump/backup.sql; "
      | db <- databases
      ]

-- | EP-258: restore an app-owned database's archive, the tar of its dump and
-- its role file, as the administrator. The role file goes in before the data:
-- onto a rebuilt server it creates the app's roles, memberships and settings
-- (the re-apply made the owner and the owning role), into a scratch database
-- beside the live one it finds them present; either way it gives the target
-- the source's database grants and settings, then @pg_restore@ loads the
-- dump keeping owners and ACLs. A rebuilt target that holds a relation, a
-- leftover scratch name, or a role file that fails validation refuses before
-- anything changes.
appOwnedRestoreShell :: Text -> Text -> Text -> [(Text, Text)] -> Bool -> Text
appOwnedRestoreShell server owner databaseOwner targets rebuilt =
  "set -e; mkdir -p /dump/app; tar -C /dump/app -xf /dump/backup.sql; test -s /dump/app/roles.json; test -s /dump/app/backup.dump; "
    <> T.concat
      [ (if rebuilt then emptyCheck target' else "")
          <> "psql -v ON_ERROR_STOP=1 -X -q -h "
          <> server
          <> " -U \"$POSTGRES_USER\" -d postgres <<'SQL'\n"
          <> (if rebuilt then "" else "CREATE DATABASE \"" <> target' <> "\" OWNER \"" <> databaseOwner <> "\";\nREVOKE ALL ON DATABASE \"" <> target' <> "\" FROM PUBLIC;\n")
          <> renderRestoreRoles "/dump/app/roles.json" (RoleRestore owner databaseOwner target' rebuilt)
          <> "SQL\npg_restore --exit-on-error -h "
          <> server
          <> " -U \"$POSTGRES_USER\" -d "
          <> target'
          <> " /dump/app/backup.dump; "
      | (_, target') <- targets
      ]
  where
    emptyCheck db =
      "relations=\"$(psql -tA -v ON_ERROR_STOP=1 -h "
        <> server
        <> " -U \"$POSTGRES_USER\" -d "
        <> db
        <> " -c \"select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname not in ('pg_catalog', 'information_schema') and n.nspname not like 'pg_toast%' and n.nspname not like 'pg_temp%'\")\"; "
        <> "test \"$relations\" = 0 || { echo \"database "
        <> db
        <> " already holds $relations relations; refusing to restore over data\" >&2; exit 3; }; "

-- | The restore shell, run as the administrator: PostgreSQL creates the
-- scratch database with its declared access and loads the custom-format dump
-- keeping owners and ACLs; ClickHouse restores every database under its
-- scratch name from the archive placed on the server's volume, then grants
-- the declared access. A leftover scratch name refuses.
appDatabaseRestoreShell :: ClickHouseSource -> Engine -> DatabasePrivileges -> Text -> [(Text, Text)] -> Text -> Text -> Text
appDatabaseRestoreShell source ClickHouse declared server scratches migration runtime =
  let archive = clickHouseArchive source ("nagare-restore-" <> firstScratch)
      firstScratch = maybe "" snd (listToMaybe scratches)
   in "set -e; ARCHIVE=\"/source-data/backups/"
        <> archive
        <> "\"; test ! -e \"$ARCHIVE\"; "
        <> clickHouseBackupsDirShell
        <> clickHousePlace source
        <> "clickhouse-client -h "
        <> server
        <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" --multiquery <<'SQL'\n"
        <> renderScratchRestore ClickHouse declared scratches (clickHouseFrom source archive) migration runtime
        <> "SQL\n"
        <> clickHouseRemove source
appDatabaseRestoreShell _ engine declared server scratches migration runtime =
  "set -e; psql -v ON_ERROR_STOP=1 -X -q -h "
    <> server
    <> " -U \"$POSTGRES_USER\" -d postgres <<'SQL'\n"
    <> renderScratchRestore engine declared scratches "" migration runtime
    <> "SQL\n"
    <> T.concat ["pg_restore --exit-on-error -h " <> server <> " -U \"$POSTGRES_USER\" -d " <> scratch <> " /dump/backup.sql\n" | (_, scratch) <- scratches]
