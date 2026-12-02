-- | Bind the pure database bundle to exact canonical Kubernetes members.
-- The private bytes returned here are the only native inputs suitable for a
-- reviewed Kubernetes adapter; no YAML is rendered again at apply time.
module Nagare.Inventory.Database
  ( DatabaseBackupTarget (DatabaseBackupTarget)
  , compileDatabaseForBackend
  , ScheduledProducer (..)
  , scheduledProducer
  , renderScheduledProducer
  , platformPostgresVersion
  )
where

import Data.Aeson (Value)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend)
import Nagare.Database.Backup (renderInventoryDbBackupCronJob)
import Nagare.Database.Backup.ClickHouseChain (renderInventoryClickHouseChainCronJob)
import Nagare.Database.Backup.PostgresChain (renderInventoryPostgresChainCronJob)
import Nagare.Dsl.Database (Database (..), Engine (ClickHouse, Postgres), EngineVersion, engineVersionText, incrementalBaseBackupsFor, mkEngineVersion)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (RetentionPolicy (..), databaseNameText, namespaceText)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Resource.Database
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

compileDatabaseNative ::
  DatabaseDirectInput ->
  Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileDatabaseNative input = do
  compiled <- compileDatabaseDirect digestOf input
  bindDatabaseMembers input compiled
  where
    digestOf value = contentDigest <$> canonicalValue value

compileDatabaseNativeWithBackup ::
  DatabaseDirectInput ->
  Value ->
  Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileDatabaseNativeWithBackup input backupObject = do
  compiled <- compileDatabaseBundle digestOf input backupObject
  bindDatabaseMembers input compiled
  where
    digestOf value = contentDigest <$> canonicalValue value

-- | Where a context's scheduled database backups are stored and which
-- recovery-point objective sets their cadence. Both come from the active
-- context; the objective is written into the reviewed CronJob.
data DatabaseBackupTarget = DatabaseBackupTarget
  { backend :: !StoreBackend
  , objective :: !RecoveryPointObjective
  }
  deriving stock (Eq, Show, Generic)

-- | The reviewed producer of a database server's scheduled recovery points
-- (EP-289): a PostgreSQL 17+ server's form a chain of base backups, a full a
-- day with an increment every run between; a ClickHouse server's (EP-291) a
-- chain of native backups, each increment on the day's full; every other
-- server's are logical dumps.
data ScheduledProducer = LogicalProducer | PostgresChainProducer | ClickHouseChainProducer
  deriving stock (Eq, Show)

-- | The producer for a server's engine and accepted version text. A version
-- that does not parse keeps the logical producer.
scheduledProducer :: Engine -> Text -> ScheduledProducer
scheduledProducer ClickHouse _ = ClickHouseChainProducer
scheduledProducer engine version = case mkEngineVersion engine version of
  Right parsed | incrementalBaseBackupsFor engine parsed -> PostgresChainProducer
  _ -> LogicalProducer

-- | The current schedule of a server's producer.
renderScheduledProducer :: RecoveryPointObjective -> Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderScheduledProducer objective ns name engine version backend keep = case scheduledProducer engine version of
  PostgresChainProducer -> renderInventoryPostgresChainCronJob objective ns name version backend keep
  ClickHouseChainProducer -> renderInventoryClickHouseChainCronJob objective ns name version backend keep
  LogicalProducer -> renderInventoryDbBackupCronJob objective ns name engine version backend keep

-- | Compile the same scheduled backup manifest the legacy database command
-- renders, using the selected backend and the complete typed Database value.
-- Throwaway databases intentionally have no scheduled backup.
compileDatabaseForBackend ::
  DatabaseDirectInput ->
  DatabaseBackupTarget ->
  Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
compileDatabaseForBackend input target
  | directDatabase input ^. #retention == Delete = compileDatabaseNative input
  | otherwise = do
      let database = directDatabase input
          rendered =
            renderScheduledProducer
              (target ^. #objective)
              (namespaceText (database ^. #namespace))
              (databaseNameText (database ^. #name))
              (database ^. #engine)
              (engineVersionText (database ^. #version))
              (target ^. #backend)
              7
      backup <- first (\err -> invalid (T.pack (show err))) (Yaml.decodeEither' rendered)
      compileDatabaseNativeWithBackup input backup
  where
    invalid message =
      inventoryError "invalid-database-backup" message
        & #scopes
        .~ [directOwnerScope input]
        & #sources
        .~ [directSourceLocation input]
        & (:| [])

bindDatabaseMembers ::
  DatabaseDirectInput ->
  (ResourceBundle, [(ResourceId, Value)]) ->
  Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString))
bindDatabaseMembers input (bundle, native) = do
  bound <- traverse bindOne native
  let declarationsById = [member ^. #identity | Managed member <- declarations bundle]
      nativeById = Map.fromList bound
  unless
    ( length declarationsById == length native
        && Map.size nativeById == length native
        && Map.keysSet nativeById == Set.fromList declarationsById
    )
    (Left (single (invalid "database native membership differs from its declarations")))
  pure (bundle, nativeById)
  where
    digestOf value = contentDigest <$> canonicalValue value
    bindOne (resource, value) = do
      declaration <-
        maybe
          (Left (single (invalid "database native object has no declaration")))
          Right
          (lookup resource [(r ^. #identity, r) | Managed r <- declarations bundle])
      digest <- first (single . invalid) (digestOf value)
      (recompiled, bytes) <-
        first single $
          bindKubernetesObject
            KubernetesInput
              { resourceId = resource
              , ownerScope = declaration ^. #owner
              , clusterId = directClusterId input
              , inputObject = value
              , objectDigest = digest
              , lifecyclePolicy = declaration ^. #lifecycle
              , inputDataPolicy = declaration ^. #dataPolicy
              , inputSensitivity = declaration ^. #sensitivity
              , sourceLocation = declaration ^. #source
              }
      unless
        (recompiled {dependencies = declaration ^. #dependencies} == declaration)
        (Left (single (invalid "database native object changed during binding")))
      pure (resource, (declaration, bytes))
    invalid message =
      inventoryError "invalid-database-native" message
        & #scopes
        .~ [directOwnerScope input]
        & #sources
        .~ [directSourceLocation input]
    single err = err :| []

-- | F156: the PostgreSQL version of Nagare's own databases, Shomei's, En's,
-- each En tenant's and the Nix cache's. It is not 'defaultEngineVersion', so a
-- new default for operator databases never plans an in-place major change of
-- an accepted platform database, which F86 refuses. Moving it needs a reviewed
-- side-by-side path first (MasterPlan 36, decision D5).
platformPostgresVersion :: EngineVersion
platformPostgresVersion = either (error . T.unpack) id (mkEngineVersion Postgres "18")
