-- | The typed managed-database model (MasterPlan 9, IP1). A 'Database' names an
-- engine, pins a version, requests a disk size and resource limits, and sets a
-- retention policy. Every constrained field goes through a smart constructor, so
-- an illegal database (bad name, unpinned version, unsupported engine/version)
-- cannot be written down. Reuses 'Namespace', 'Quantity', 'Resources', and
-- 'RetentionPolicy' from "Nagare.Dsl.Types"; it does not duplicate them.
--
-- Engine facts ('engineImage' / 'enginePort' / 'enginePorts' / 'engineDataPath' /
-- 'engineSecretKeys') and the ClickHouse memory cap were verified against the live
-- single-node cluster by EP-43
-- (@docs/plans/43-managed-database-substrate-spike-and-stateful-rendering-feasibility.md@):
-- Postgres 18, Redis 8, and ClickHouse 25.8 (LTS) each run as a single-replica
-- StatefulSet with a @local-path@ PVC and credentials sourced from the managed
-- Secret @nagare-db-\<name\>@.
module Nagare.Dsl.Database
  ( -- * Engine
    Engine (..)
  , engineToken
  , parseEngine
  , engineImage
  , enginePort
  , enginePorts
  , engineDataPath
  , engineSecretKeys
  , engineStartupSecretKeys
  , defaultEngineVersion

    -- * ClickHouse server settings
  , ClickHouseLogLevel (..)
  , clickHouseLogLevelToken
  , parseClickHouseLogLevel
  , ClickHouseLogs (..)
  , defaultClickHouseLogs
  , ClickHouseMemory
  , mkClickHouseMemoryMiB
  , clickHouseMemoryMiB
  , defaultClickHouseMemory
  , ClickHouseServer (..)
  , defaultClickHouseServer
  , clickHouseServerConfig

    -- * Server configuration
  , ServerConfig (..)
  , databaseServerConfig
  , postgresHbaConfig
  , incrementalBaseBackups
  , incrementalBaseBackupsFor

    -- * DatabaseName (re-exported from "Nagare.Dsl.Types")
  , DatabaseName
  , mkDatabaseName
  , databaseNameText

    -- * EngineVersion
  , EngineVersion
  , mkEngineVersion
  , engineVersionText

    -- * Database
  , Database (..)

    -- * Managed Secret naming (IP3)
  , dbSecretName
  )
where

import Data.Char (isDigit)
import Data.Foldable (find)
import Data.Generics.Labels ()
import Data.Text qualified as Text
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types
  ( DatabaseName
  , Namespace
  , Quantity
  , Resources
  , RetentionPolicy
  , databaseNameText
  , mkDatabaseName
  )
import Nagare.Resource.Types (LogicalKey)
import Text.Read (readMaybe)

-- | The supported database engines. A typed dimension, not a unit of
-- decomposition: every engine shares the renderer and the JSON shape and differs
-- only in the data tabulated by 'engineImage' / 'enginePort' / 'engineDataPath'
-- / 'engineSecretKeys'.
data Engine = Postgres | Redis | ClickHouse
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | The lowercase token used in JSON, labels, and resource names:
-- @Postgres -> "postgres"@, @Redis -> "redis"@, @ClickHouse -> "clickhouse"@.
engineToken :: Engine -> Text
engineToken Postgres = "postgres"
engineToken Redis = "redis"
engineToken ClickHouse = "clickhouse"

-- | Parse an engine token back (the loader uses this). Unknown tokens are
-- 'Nothing' so the caller can raise a precise 'MarshalError'.
parseEngine :: Text -> Maybe Engine
parseEngine "postgres" = Just Postgres
parseEngine "redis" = Just Redis
parseEngine "clickhouse" = Just ClickHouse
parseEngine _ = Nothing

-- | The official container image repository for an engine (no tag; the tag is
-- the pinned 'EngineVersion'). Confirmed against EP-43's verified manifests.
engineImage :: Engine -> Text
engineImage Postgres = "postgres"
engineImage Redis = "redis"
engineImage ClickHouse = "clickhouse/clickhouse-server"

-- | The /primary/ in-container port for an engine — the one its connection URL
-- uses (EP-46 composes URLs against this). For ClickHouse this is the native
-- protocol port @9000@ (the @clickhouse://@ URL and @clickhouse-client@ use it),
-- not the HTTP port; the HTTP port is additionally exposed via 'enginePorts'.
enginePort :: Engine -> Int
enginePort Postgres = 5432
enginePort Redis = 6379
enginePort ClickHouse = 9000

-- | The named ports the ClusterIP Service and the StatefulSet container expose.
-- Single-port for Postgres/Redis; ClickHouse exposes both the native protocol
-- (@9000@) and the HTTP interface (@8123@), as EP-43 verified.
enginePorts :: Engine -> [(Text, Int)]
enginePorts Postgres = [("postgres", 5432)]
enginePorts Redis = [("redis", 6379)]
enginePorts ClickHouse = [("native", 9000), ("http", 8123)]

-- | The in-container path the data volume mounts at.
engineDataPath :: Engine -> Text
engineDataPath Postgres = "/var/lib/postgresql/data"
engineDataPath Redis = "/data"
engineDataPath ClickHouse = "/var/lib/clickhouse"

-- | The keys of the managed credential Secret 'dbSecretName', per engine (IP3).
-- The composed @*_URL@ keys are part of the contract (EP-46 injects them into
-- consuming apps) but are NOT wired into the database container itself; see
-- 'engineStartupSecretKeys'. The VALUES are filled by EP-45 at create time,
-- never by this pure model.
engineSecretKeys :: Engine -> [Text]
engineSecretKeys Postgres = ["POSTGRES_PASSWORD", "POSTGRES_USER", "POSTGRES_DB", "DATABASE_URL"]
engineSecretKeys Redis = ["REDIS_PASSWORD", "REDIS_URL"]
engineSecretKeys ClickHouse = ["CLICKHOUSE_PASSWORD", "CLICKHOUSE_USER", "CLICKHOUSE_URL"]

-- | The Secret keys the engine container reads at startup, wired into the
-- StatefulSet as @valueFrom.secretKeyRef@ env. This is 'engineSecretKeys' minus
-- the composed @*_URL@ (which embeds the password and is for consuming apps, not
-- the engine). Postgres reads @POSTGRES_*@ directly; Redis reads only the
-- password (interpolated into @--requirepass@ by the renderer's command, since
-- the @redis@ image does not honor a password env var on its own — EP-43);
-- ClickHouse reads @CLICKHOUSE_USER@/@CLICKHOUSE_PASSWORD@.
engineStartupSecretKeys :: Engine -> [Text]
engineStartupSecretKeys Postgres = ["POSTGRES_PASSWORD", "POSTGRES_USER", "POSTGRES_DB"]
engineStartupSecretKeys Redis = ["REDIS_PASSWORD"]
engineStartupSecretKeys ClickHouse = ["CLICKHOUSE_PASSWORD", "CLICKHOUSE_USER"]

-- | How verbose a ClickHouse server's @text_log@ table and file log are.
data ClickHouseLogLevel = LogWarning | LogInformation | LogDebug | LogTrace
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | ClickHouse's own level names: @"warning"@, @"information"@, @"debug"@ and
-- @"trace"@.
clickHouseLogLevelToken :: ClickHouseLogLevel -> Text
clickHouseLogLevelToken LogWarning = "warning"
clickHouseLogLevelToken LogInformation = "information"
clickHouseLogLevelToken LogDebug = "debug"
clickHouseLogLevelToken LogTrace = "trace"

parseClickHouseLogLevel :: Text -> Maybe ClickHouseLogLevel
parseClickHouseLogLevel t = find ((== t) . clickHouseLogLevelToken) [minBound .. maxBound]

-- | The diagnostics a ClickHouse server keeps about itself. Every kept system
-- log has daily partitions and expires; this record only chooses which of the
-- costly ones exist and how verbose the server is.
data ClickHouseLogs = ClickHouseLogs
  { metricLog :: !Bool
  -- ^ Keep @system.metric_log@ (about 2,100 columns, one row a second).
  , traceLog :: !Bool
  -- ^ Keep @system.trace_log@, which the query and memory profilers fill.
  , level :: !ClickHouseLogLevel
  }
  deriving stock (Generic, Eq, Show)

-- | Sized for a small shared node: neither log, information level.
defaultClickHouseLogs :: ClickHouseLogs
defaultClickHouseLogs = ClickHouseLogs {metricLog = False, traceLog = False, level = LogInformation}

-- | The server's @max_server_memory_usage@, in MiB. At least 512.
newtype ClickHouseMemory = ClickHouseMemory Int
  deriving stock (Generic, Eq, Ord, Show)

mkClickHouseMemoryMiB :: Int -> Either Text ClickHouseMemory
mkClickHouseMemoryMiB mib
  | mib < 512 = Left ("ClickHouse server memory must be at least 512 MiB, got " <> Text.pack (show mib))
  | otherwise = Right (ClickHouseMemory mib)

clickHouseMemoryMiB :: ClickHouseMemory -> Int
clickHouseMemoryMiB (ClickHouseMemory mib) = mib

-- | 1536 MiB: the cap EP-43 proved keeps a small node out of memory pressure.
defaultClickHouseMemory :: ClickHouseMemory
defaultClickHouseMemory = ClickHouseMemory 1536

-- | What a ClickHouse server's declaration can set beyond the common fields.
-- Ignored by the renderer for other engines; the loader refuses it there.
data ClickHouseServer = ClickHouseServer
  { maxServerMemory :: !ClickHouseMemory
  -- ^ The mark cache is one sixth of it. Keep the container's memory limit above it.
  , logs :: !ClickHouseLogs
  }
  deriving stock (Generic, Eq, Show)

defaultClickHouseServer :: ClickHouseServer
defaultClickHouseServer = ClickHouseServer {maxServerMemory = defaultClickHouseMemory, logs = defaultClickHouseLogs}

-- | The @config.d@ file Nagare mounts into a ClickHouse server.
--
-- * An absolute @max_server_memory_usage@, so the engine cannot assume it owns
--   most of the shared host's RAM and starve the rest of the cluster (EP-43).
-- * @enable_read_write_grants@, so an app-database migration user's
--   @WRITE ON FILE@ is stored and reloaded as written; without it the server
--   stores the legacy @FILE@ and a restart reloads READ as well (BUG-7).
-- * Bounded logs (IR-63). The image's system logs never expire and log at trace
--   level, and merging the very wide @metric_log@ alone reaches the memory cap.
--   Every kept log gets daily partitions, so an expired day is dropped as whole
--   files, and a TTL; the file log is rotated at 100M with three archives.
clickHouseServerConfig :: ClickHouseServer -> Text
clickHouseServerConfig server =
  Text.unlines . element "clickhouse" $
    [ leaf "max_server_memory_usage" (showInteger memoryBytes)
    , leaf "mark_cache_size" (showInteger (memoryBytes `div` 6))
    ]
      <> element "access_control_improvements" [leaf "enable_read_write_grants" "true"]
      <> element "logger" [leaf "level" levelToken, leaf "size" "100M", leaf "count" "3"]
      <> optionalLog "metric_log" (server ^. #logs . #metricLog)
      <> optionalLog "trace_log" (server ^. #logs . #traceLog)
      <> element "text_log" (leaf "level" levelToken : expiry 7)
      <> element "asynchronous_metric_log" (expiry 3)
      -- The stock section sets a whole engine, and the table has no event_date.
      <> element
        "opentelemetry_span_log"
        [leaf "engine" "ENGINE = MergeTree PARTITION BY finish_date ORDER BY (finish_date, finish_time_us) TTL finish_date + INTERVAL 7 DAY DELETE"]
      <> concatMap boundedLog clickHouseEventLogs
  where
    memoryBytes = toInteger (clickHouseMemoryMiB (server ^. #maxServerMemory)) * 1048576
    levelToken = clickHouseLogLevelToken (server ^. #logs . #level)
    showInteger = Text.pack . show
    leaf tag value = "<" <> tag <> ">" <> value <> "</" <> tag <> ">"
    element tag body = ["<" <> tag <> ">"] <> map ("  " <>) body <> ["</" <> tag <> ">"]
    expiry :: Int -> [Text]
    expiry days =
      [ leaf "partition_by" "event_date"
      , leaf "ttl" ("event_date + INTERVAL " <> Text.pack (show days) <> " DAY DELETE")
      ]
    boundedLog tag = element tag (expiry 7)
    optionalLog tag keep
      | keep = boundedLog tag
      | otherwise = ["<" <> tag <> " remove=\"1\"/>"]

-- | The image's other system logs, all kept for 7 days. With the logs
-- 'clickHouseServerConfig' names itself, these are every log section of the
-- 26.8 image's @config.xml@; a log a later image adds belongs here.
clickHouseEventLogs :: [Text]
clickHouseEventLogs =
  [ "query_log"
  , "query_thread_log"
  , "query_views_log"
  , "part_log"
  , "background_schedule_pool_log"
  , "error_log"
  , "instrumentation_trace_log"
  , "query_metric_log"
  , "iceberg_metadata_log"
  , "delta_lake_metadata_log"
  , "crash_log"
  , "processors_profile_log"
  , "asynchronous_insert_log"
  , "backup_log"
  , "s3queue_log"
  , "blob_storage_log"
  , "aggregated_zookeeper_log"
  , "zookeeper_log"
  , "zookeeper_connection_log"
  ]

-- | The modern default image tag for an engine, per user direction and verified
-- on the cluster by EP-43: Postgres @18@, Redis @8@. ClickHouse is @26.8@, the
-- supported LTS line (EP-199; ClickHouse uses @YY.M@ calendar versioning, there
-- is no bare @26@ tag). EP-45's @db create@ uses this when the author does not
-- pin a version; a database that pins its version keeps it.
defaultEngineVersion :: Engine -> EngineVersion
defaultEngineVersion Postgres = EngineVersion "18"
defaultEngineVersion Redis = EngineVersion "8"
defaultEngineVersion ClickHouse = EngineVersion "26.8"

-- | A pinned engine image tag (e.g. @"18"@, @"8"@, @"26.8"@). Validated per
-- engine: must be non-empty, must not be the floating tag @"latest"@ (a database
-- image must be reproducible), must not contain spaces or a @':'@, and must start
-- with a digit. ClickHouse's @YY.M@ form (e.g. @"26.8"@) passes these rules. The
-- @engine@ argument is accepted so a future per-engine allow-list (from EP-43's
-- findings) can be added without changing the type.
newtype EngineVersion = EngineVersion Text
  deriving stock (Generic, Eq, Ord, Show)

mkEngineVersion :: Engine -> Text -> Either Text EngineVersion
mkEngineVersion eng t
  | Text.null t = Left "engine version must not be empty"
  | t == "latest" =
      Left "engine version must be pinned, not 'latest'"
  | Text.elem ' ' t = Left ("engine version must not contain spaces: " <> t)
  | Text.elem ':' t = Left ("engine version must not contain ':': " <> t)
  | not (firstCharOk t) =
      Left ("engine version must start with a digit (e.g. \"18\"): " <> t)
  | otherwise = Right (EngineVersion t)
  where
    _ = eng
    firstCharOk s = case Text.uncons s of
      Just (c, _) -> isDigit c
      Nothing -> False

engineVersionText :: EngineVersion -> Text
engineVersionText (EngineVersion t) = t

-- | The leading number of a version tag: @18@ for @"18"@, @"17.2"@ or
-- @"18-bookworm"@. Every tag starts with a digit ('mkEngineVersion').
engineMajorVersion :: EngineVersion -> Int
engineMajorVersion (EngineVersion t) = fromMaybe 0 (readMaybe (Text.unpack (Text.takeWhile isDigit t)))

-- | A server's configuration file, mounted by @subPath@ from the database's
-- ConfigMap, and the server arguments that use it.
data ServerConfig = ServerConfig
  { file :: !Text
  -- ^ The ConfigMap key and the mounted file's name.
  , mountPath :: !Text
  , content :: !Text
  , arguments :: ![Text]
  -- ^ Container @args@; empty leaves the image's command as it is.
  }
  deriving stock (Eq, Show, Generic)

-- | A PostgreSQL server of version 17 or later can take incremental base
-- backups (EP-289): it summarizes its WAL and admits a password replication
-- connection from another pod.
incrementalBaseBackups :: Database -> Bool
incrementalBaseBackups db = incrementalBaseBackupsFor (db ^. #engine) (db ^. #version)

-- | Whether a server of this engine and version runs WAL summaries and takes
-- incremental base backups (EP-289): PostgreSQL 17 and later. The server's
-- configuration and its backup producer are both chosen by this rule.
incrementalBaseBackupsFor :: Engine -> EngineVersion -> Bool
incrementalBaseBackupsFor engine version = engine == Postgres && engineMajorVersion version >= 17

-- | The image's own records (initdb's defaults and the entrypoint's
-- password rule) plus a password replication rule for the backup Job.
postgresHbaConfig :: Text
postgresHbaConfig =
  "local all all trust\n\
  \host all all 127.0.0.1/32 trust\n\
  \host all all ::1/128 trust\n\
  \local replication all trust\n\
  \host replication all 127.0.0.1/32 trust\n\
  \host replication all ::1/128 trust\n\
  \host all all all scram-sha-256\n\
  \host replication all all scram-sha-256\n"

-- | The configuration a server needs beyond its image: ClickHouse's
-- memory cap and bounded logs, and a PostgreSQL 17+ server's WAL summaries and replication rule.
-- 'Nothing' renders the image as it is.
databaseServerConfig :: Database -> Maybe ServerConfig
databaseServerConfig db = case db ^. #engine of
  ClickHouse ->
    Just
      ServerConfig
        { file = "low-memory.xml"
        , mountPath = "/etc/clickhouse-server/config.d/low-memory.xml"
        , content = clickHouseServerConfig (db ^. #clickhouse)
        , arguments = []
        }
  Postgres
    | incrementalBaseBackups db ->
        Just
          ServerConfig
            { file = "pg_hba.conf"
            , mountPath = "/etc/nagare/pg_hba.conf"
            , content = postgresHbaConfig
            , arguments = ["-c", "summarize_wal=on", "-c", "hba_file=/etc/nagare/pg_hba.conf"]
            }
  _ -> Nothing

-- | A managed database. There is no hidden constructor for 'Database' — the
-- safety guarantee comes from the field types, not from hiding this record
-- (mirrors 'Nagare.Dsl.Types.Deployment').
data Database = Database
  { name :: !DatabaseName
  , logicalKey :: !(Maybe LogicalKey)
  , engine :: !Engine
  , version :: !EngineVersion
  , namespace :: !Namespace
  , size :: !Quantity
  , resources :: !(Maybe Resources)
  , retention :: !RetentionPolicy
  , clickhouse :: !ClickHouseServer
  -- ^ Read only when 'engine' is 'ClickHouse'.
  }
  deriving stock (Generic, Eq, Show)

-- | The deterministic managed-credential Secret name for a database (IP3):
-- @dbSecretName "pg-main" == "nagare-db-pg-main"@. EP-45 writes this Secret;
-- EP-46/EP-47 discover it by this name (and by the IP3 labels). The pure
-- renderer references it but never emits its data.
dbSecretName :: Text -> Text
dbSecretName n = "nagare-db-" <> n
