-- | @nagarectl db backup NAME@ and the scheduled-backup CronJob (MasterPlan 9,
-- EP-47, Integration Point IP6): an engine-appropriate logical dump of a managed
-- database, uploaded to @gs://\<backup-bucket>/databases/\<name\>/\<ts\>.\<ext\>@.
-- Reviewed schedules check the exact stored bytes and leave pruning to a
-- separate lifecycle decision. The old Job renderer remains for dry-run output.
--
-- The dump runs in a short-lived in-cluster Job with two containers sharing an
-- @emptyDir@: an initContainer running the engine's own client image writes the
-- dump to @\/dump@, and the main container (@google/cloud-sdk:slim@) gzips and
-- @gsutil cp@s it to GCS. Legacy CronJobs run daily; reviewed schedules run
-- every fifteen minutes with a signed pre-dump recovery-point timestamp.
-- and, in legacy contexts, self-prunes inline. The pure renderers and
-- path/extension helpers also support read-only legacy Job previews; reviewed
-- manual backup execution is owned by the inventory compiler and adapter.
module Nagare.Database.Backup
  ( -- * Pure object-key / extension helpers
    dbBackupObjectPath
  , dbBackupKeyPrefix
  , manualBackupKeyPrefix
  , manualBackupObjectPath
  , manualBackupJobName
  , manualDatabaseJobName
  , backupExt
  , backupRawExt
  , clickHouseSourceAffinity
  , volumeBackupKeyPrefix
  , volumeBackupScheduleName
  , volumeBackupFormat

    -- * Schedule
  , defaultBackupSchedule

    -- * Job / CronJob rendering (pure)
  , BackupDest (..)
  , BackupSource (..)
  , BackupReceipt (..)
  , BackupReceiptTarget (..)
  , BackupJobInputs (..)
  , renderBackupJob
  , backupJobSpecValue
  , uploadShell
  , BackupCronInputs (..)
  , renderBackupCronJob
  , renderDbBackupCronJob
  , renderInventoryDbBackupCronJob
  , renderPreviousInventoryDbBackupCronJob
  , renderPreviousSignedInventoryDbBackupCronJob
  , renderUnpinnedInventoryDbBackupCronJob
  , renderUnstaggeredInventoryDbBackupCronJob
  , renderInventoryVolumeBackupCronJob
  , appDatabaseBackupExt
  , appOwnedBackupFormat
  , renderScheduledCronJob

    -- * Read-only legacy preview
  , previewDbBackup
  )
where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Types (Pair)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Data.Yaml qualified as Y
import Nagare.Cluster.GcsJob
  ( DataMovementJob (..)
  , StoreBackend (..)
  , dataMovementJobSpec
  , previousStoreImage
  , storeCpCreateOnlyFromFile
  , storeCpFromStdin
  , storeCpToStdout
  , storeEnv
  , storeHostAliases
  , storeImage
  , storeLs
  , storeObjectUrl
  , storePrefixUrl
  , storeRmStdin
  , storeShellPreamble
  )
import Nagare.Database.AppDatabase.Sql (renderRoleFile)
import Nagare.Database.Backup.Shared
import Nagare.Database.Discover (DbRow (..), getDatabase)
import Nagare.Dsl.Database (Engine (..), dbSecretName, engineImage, parseEngine)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Render (pvcName)
import Nagare.Inventory.BackupFreshness
  ( RecoveryPointObjective (HourlyRecoveryPoint)
  , producerSchedule
  , recoveryPointObjectiveText
  )
import Nagare.Resource.Canonical (canonicalValue, contentDigest)
import Nagare.Resource.Types (digestText)
import Nagare.Storage.Snapshot (snapshotTimestamp)
import System.Exit (exitFailure)
import System.IO (stderr)

-- ---------------------------------------------------------------------------
-- Pure object-key / extension helpers

-- | The object key /within the bucket/ for one database backup (IP6):
-- @databases/\<name\>/\<timestamp\>.\<ext\>@. Backend-independent (EP-84 keeps
-- the key layout stable across GCS and MinIO); the @gs://@/@s3://@ URL is formed
-- by 'Nagare.Cluster.GcsJob.storeObjectUrl'. Bucket kept out so it is trivially
-- testable.
dbBackupObjectPath :: Text -> Text -> Text -> Text
dbBackupObjectPath name timestamp ext =
  "databases/" <> name <> "/" <> timestamp <> "." <> ext

-- | The object-key prefix under which a database's backups live (for
-- listing/prune): @databases/\<name\>/@. Wrap with
-- 'Nagare.Cluster.GcsJob.storePrefixUrl' to form the backend URL.
dbBackupKeyPrefix :: Text -> Text
dbBackupKeyPrefix name = "databases/" <> name <> "/"

-- | Reviewed manual backups must stay outside the legacy scheduler's broad
-- @databases/<name>/@ pruning prefix, including while an older accepted
-- CronJob still runs. The namespace also separates same-named databases.
manualBackupKeyPrefix :: Text -> Text -> Text
manualBackupKeyPrefix namespaceName name =
  "manual-databases/" <> namespaceName <> "/" <> name <> "/"

-- | Exact reviewed manual object key, retained in its independent scope.
manualBackupObjectPath :: Text -> Text -> Text -> Text -> Text
manualBackupObjectPath name namespaceName backupId ext =
  manualBackupKeyPrefix namespaceName name <> backupId <> "." <> ext

-- | Keep the timestamp in a one-off Job's native name even when the database
-- name is long. A digest of the full database name distinguishes equal prefixes.
manualBackupJobName :: Text -> Text -> Text
manualBackupJobName = manualDatabaseJobName "nagare-dbbackup-"

manualDatabaseJobName :: Text -> Text -> Text -> Text
manualDatabaseJobName prefix databaseName timestamp =
  T.toLower $
    if T.length full <= 63
      then full
      else prefix <> T.take available databaseName <> suffix
  where
    full = prefix <> databaseName <> "-" <> timestamp
    suffix =
      "-"
        <> T.take 20 (digestText (contentDigest (TE.encodeUtf8 databaseName)))
        <> "-"
        <> timestamp
    available = 63 - T.length prefix - T.length suffix

-- | The final (gzipped) object extension per engine.
backupExt :: Engine -> Text
backupExt Postgres = "sql.gz"
backupExt Redis = "rdb.gz"
backupExt ClickHouse = "zip.gz"

-- | The uncompressed dump-file extension per engine (the gzip strips the @.gz@).
backupRawExt :: Engine -> Text
backupRawExt Postgres = "sql"
backupRawExt Redis = "rdb"
backupRawExt ClickHouse = "zip"

-- | The stored and uncompressed extensions of one backup source.
sourceExt :: BackupSource -> Text
sourceExt (DatabaseSource engine) = backupExt engine
sourceExt VolumeSource = volumeBackupFormat
sourceExt (AppDatabaseSource _ _ (Just _)) = appOwnedBackupFormat
sourceExt (AppDatabaseSource engine _ Nothing) = appDatabaseBackupExt engine

sourceRawExt :: BackupSource -> Text
sourceRawExt (DatabaseSource engine) = backupRawExt engine
sourceRawExt VolumeSource = "tar"
sourceRawExt (AppDatabaseSource ClickHouse _ _) = "zip"
sourceRawExt (AppDatabaseSource _ _ (Just _)) = "tar"
sourceRawExt (AppDatabaseSource _ _ Nothing) = "dump"

-- | An app database's archive: a PostgreSQL custom-format dump that keeps
-- owners and ACLs, or a ClickHouse archive of every logical database.
appDatabaseBackupExt :: Engine -> Text
appDatabaseBackupExt ClickHouse = "zip.gz"
appDatabaseBackupExt _ = "dump.gz"

-- | An app-owned database's archive (EP-258): a tar of the custom-format dump
-- (@backup.dump@) and the app's role file (@roles.json@), gzipped.
appOwnedBackupFormat :: Text
appOwnedBackupFormat = "tar.gz"

-- | Scheduled application-volume archives (EP-183 M3) live outside the manual
-- snapshot space, one prefix per volume:
-- @scheduled-volumes/\<namespace\>/\<app\>/\<volume\>/@.
volumeBackupKeyPrefix :: Text -> Text -> Text -> Text
volumeBackupKeyPrefix namespaceName app volume =
  "scheduled-volumes/" <> namespaceName <> "/" <> app <> "/" <> volume <> "/"

-- | A volume archive is a gzipped tar of the whole claim, as @storage snapshot@ writes.
volumeBackupFormat :: Text
volumeBackupFormat = "tar.gz"

-- | The volume's backup schedule, ServiceAccount and signing-Secret stem. A
-- CronJob name has at most 52 characters; a longer pair keeps a readable
-- prefix plus a digest of the full pair, so distinct volumes never collide.
volumeBackupScheduleName :: Text -> Text -> Text
volumeBackupScheduleName app volume
  | T.length full <= 52 = full
  | otherwise = prefix <> T.take (52 - T.length prefix - 21) (app <> "-" <> volume) <> "-" <> T.take 20 (digestText (contentDigest (TE.encodeUtf8 (app <> "/" <> volume))))
  where
    prefix = "nagare-volbackup-"
    full = prefix <> app <> "-" <> volume

-- ---------------------------------------------------------------------------
-- Job / CronJob rendering

-- | Render the one-shot @batch/v1@ Job.
renderBackupJob :: BackupJobInputs -> ByteString
renderBackupJob i =
  Y.encode $
    object
      [ "apiVersion" .= ("batch/v1" :: Text)
      , "kind" .= ("Job" :: Text)
      , "metadata" .= jobMetadata i
      , "spec" .= backupJobSpecValue i
      ]

-- | The shared Job @.spec@ body (backoffLimit + pod template with the two
-- containers). Reused verbatim as a CronJob's @jobTemplate.spec@.
backupJobSpecValue :: BackupJobInputs -> Value
backupJobSpecValue = backupJobSpecValueWithRecoveryPoint True

backupJobSpecValueWithRecoveryPoint :: Bool -> BackupJobInputs -> Value
backupJobSpecValueWithRecoveryPoint timed i =
  dataMovementJobSpec
    DataMovementJob
      { -- The frozen pre-recovery-point renderers keep their original pod labels.
        templateLabels = Just (if timed then podLabelsValue i else labelsValue i)
      , serviceAccountName = if sourceAttested i then Just (i ^. #jobName) else Nothing
      , backoffLimit = 2
      , hostAliases = storeHostAliases (i ^. #backend)
      , affinity =
          if clickHouseSource (i ^. #source)
            then
              Just (clickHouseSourceAffinity (i ^. #namespace) (i ^. #name))
            else Nothing
      , initContainers = [sourceProbeContainer timed i | sourceAttested i] <> [dumpContainer i]
      , containers = [uploadContainer timed i]
      , volumes =
          [object ["name" .= ("dump" :: Text), "emptyDir" .= object []]]
            <> [ object
                   [ "name" .= ("source-data" :: Text)
                   , "persistentVolumeClaim" .= object ["claimName" .= dbPvcName (i ^. #name)]
                   ]
               | clickHouseSource (i ^. #source)
               ]
            <> [ object
                   [ "name" .= ("source-data" :: Text)
                   , "persistentVolumeClaim" .= object ["claimName" .= (i ^. #name), "readOnly" .= True]
                   ]
               | i ^. #source == VolumeSource
               ]
      }

-- | ClickHouse writes its consistent database archive on the server's data
-- volume. Read that exact PVC from a Job placed on the server's node; the
-- accepted source PVC/StatefulSet are independently pinned by the review.
clickHouseSourceAffinity :: Text -> Text -> Value
clickHouseSourceAffinity namespaceName databaseName =
  object
    [ "podAffinity"
        .= object
          [ "requiredDuringSchedulingIgnoredDuringExecution"
              .= toJSON
                [ object
                    [ "labelSelector"
                        .= object
                          [ "matchLabels"
                              .= object
                                [ "nagare.dev/database" .= databaseName
                                , "nagare.dev/engine" .= ("clickhouse" :: Text)
                                ]
                          ]
                    , "namespaces" .= toJSON [namespaceName]
                    , "topologyKey" .= ("kubernetes.io/hostname" :: Text)
                    ]
                ]
          ]
    ]

-- | Capture the actual source incarnation before the database dump starts.
-- The same read runs after stored-byte verification, rejecting a replacement
-- that occurred while this Job was active. The account can read only these two
-- named objects in its namespace.
sourceProbeContainer :: Bool -> BackupJobInputs -> Value
sourceProbeContainer timed i =
  object
    [ "name" .= ("source" :: Text)
    , "image" .= uploadImage i
    , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
    , "args" .= toJSON [(if timed then "set -eu; python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime(\"%Y-%m-%dT%H:%M:%SZ\"))' > /dump/recovery-point; " else "") <> sourceProbeShell (i ^. #source) <> " > /dump/source.json"]
    , "env" .= toJSON [plainEnv "BACKUP_SOURCE_NAME" (i ^. #name)]
    , "volumeMounts" .= toJSON [dumpMount]
    ]

-- | The dump initContainer: the engine client image, credentials from the
-- managed Secret, writing the uncompressed dump to @\/dump\/backup.\<rawext\>@.
dumpContainer :: BackupJobInputs -> Value
dumpContainer i = case i ^. #source of
  DatabaseSource engine -> databaseDumpContainer engine (dumpShell engine (i ^. #serviceHost)) i
  AppDatabaseSource engine databases administrator -> databaseDumpContainer engine (appDatabaseDumpShell engine databases administrator (i ^. #serviceHost)) i
  VolumeSource ->
    object
      [ "name" .= ("dump" :: Text)
      , "image" .= uploadImage i
      , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
      , "args" .= toJSON ["set -e; " <> storeShellPreamble (i ^. #backend) <> "tar -C /source-data -cf /dump/backup.tar ."]
      , "volumeMounts"
          .= toJSON
            [ dumpMount
            , object ["name" .= ("source-data" :: Text), "mountPath" .= ("/source-data" :: Text), "readOnly" .= True]
            ]
      ]

databaseDumpContainer :: Engine -> Text -> BackupJobInputs -> Value
databaseDumpContainer engine dump i =
  object
    [ "name" .= ("dump" :: Text)
    , "image" .= (i ^. #clientImage)
    , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
    , "args" .= toJSON ["set -e; " <> waitForServer engine (i ^. #serviceHost) <> dump]
    , "env"
        .= toJSON
          ( dumpEnv engine (i ^. #secretName)
              <> [backupRunEnv i | engine == ClickHouse]
          )
    , "volumeMounts"
        .= toJSON
          ( dumpMount
              : [ object
                    [ "name" .= ("source-data" :: Text)
                    , "mountPath" .= ("/source-data" :: Text)
                    ]
                | engine == ClickHouse
                ]
          )
    ]

backupRunEnv :: BackupJobInputs -> Value
backupRunEnv i = case i ^. #destination of
  BackupDestUrl _ -> plainEnv "BACKUP_RUN_ID" (i ^. #jobName)
  BackupDestStamped -> runIdEnv

-- | The upload main container: the backend's data-movement image gzips the
-- dump and uploads it to @$DEST@. Reviewed fixed-key Jobs create only; reviewed
-- reviewed schedules use the Job UID and create only; legacy schedules retain
-- their timestamp key and inline keep-last-N deletion.
uploadContainer :: Bool -> BackupJobInputs -> Value
uploadContainer timed i =
  object
    [ "name" .= ("upload" :: Text)
    , "image" .= uploadImage i
    , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
    , "args" .= toJSON [uploadShellWithRecoveryPoint timed i]
    , "env"
        .= toJSON
          ( [plainEnv "DEST" url | BackupDestUrl url <- [i ^. #destination]]
              ++ [ plainEnv "PREFIX" (i ^. #prefix)
                 , plainEnv "KEEP" (T.pack (show (i ^. #keep)))
                 ]
              ++ [ runIdEnv
                 | BackupDestStamped <- [i ^. #destination]
                 , not (i ^. #selfPrune)
                 ]
              ++ [plainEnv "BACKUP_SOURCE_NAME" (i ^. #name) | sourceAttested i]
              ++ [secretEnv "BACKUP_SIGNING_KEY" (i ^. #jobName <> "-signing") "HMAC_KEY" | sourceAttested i]
              ++ maybe
                []
                ( \r ->
                    [plainEnv "BACKUP_RECEIPT_METADATA" (r ^. #metadataJson)]
                      ++ case r ^. #destination of
                        FixedReceiptTarget address -> [plainEnv "BACKUP_RECEIPT_DEST" address]
                        BackupObjectReceiptTarget -> []
                )
                (i ^. #receipt)
              ++ storeEnv (i ^. #backend)
          )
    , "volumeMounts" .= toJSON [dumpMount]
    ]

-- | The per-engine dump command, writing @\/dump\/backup.\<rawext\>@.
dumpShell :: Engine -> Text -> Text
dumpShell Postgres svc =
  "pg_dump --no-owner --no-privileges -h "
    <> svc
    <> " -U \"$POSTGRES_USER\" -d \"$POSTGRES_DB\" > /dump/backup.sql"
dumpShell Redis svc =
  "redis-cli -h " <> svc <> " -a \"$REDIS_PASSWORD\" --rdb /dump/backup.rdb"
dumpShell ClickHouse svc =
  "case \"$BACKUP_RUN_ID\" in ''|*[!a-zA-Z0-9-]*) exit 1;; esac; "
    <> "ARCHIVE=\"/source-data/backups/${BACKUP_RUN_ID}.zip\"; "
    <> "test ! -e \"$ARCHIVE\"; "
    <> "clickhouse-client -h "
    <> svc
    <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" "
    <> "--query \"BACKUP DATABASE default TO File('${BACKUP_RUN_ID}.zip')\"; "
    <> "test -s \"$ARCHIVE\"; cp \"$ARCHIVE\" /dump/backup.zip; "
    <> "rm -- \"$ARCHIVE\""

-- | An app database's dump, run as its migration user: PostgreSQL in custom
-- format with owners and ACLs (the migration user owns every object), or one
-- consistent ClickHouse archive of all its databases, copied off the server's
-- volume exactly as a server's archive is.
appDatabaseDumpShell :: Engine -> [Text] -> Maybe Text -> Text -> Text
appDatabaseDumpShell ClickHouse databases _ svc =
  "case \"$BACKUP_RUN_ID\" in ''|*[!a-zA-Z0-9-]*) exit 1;; esac; "
    <> "ARCHIVE=\"/source-data/backups/${BACKUP_RUN_ID}.zip\"; "
    <> "test ! -e \"$ARCHIVE\"; "
    <> "clickhouse-client -h "
    <> svc
    <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" "
    <> "--query \"BACKUP "
    <> T.intercalate ", " ["DATABASE " <> db | db <- databases]
    <> " TO File('${BACKUP_RUN_ID}.zip')\"; "
    <> "test -s \"$ARCHIVE\"; cp \"$ARCHIVE\" /dump/backup.zip; "
    <> "rm -- \"$ARCHIVE\""
-- The administrator's Secret names the server's initial database, so an
-- app-owned database's dump names its own (EP-257); the role file beside it
-- is read in the same Job as the administrator (EP-258).
appDatabaseDumpShell _ databases (Just owner) svc =
  let db = T.concat (take 1 databases); psql = "psql -X -q -A -t -v ON_ERROR_STOP=1 -h " <> svc <> " -U \"$POSTGRES_USER\" -d postgres"
   in "pg_dump -Fc -h " <> svc <> " -U \"$POSTGRES_USER\" -d " <> db <> " > /dump/backup.dump; " <> psql <> " > /dump/roles.json <<'SQL'\n" <> renderRoleFile owner db <> "SQL\ntest -s /dump/roles.json; tar -C /dump -cf /dump/backup.tar backup.dump roles.json"
appDatabaseDumpShell _ _ Nothing svc =
  "pg_dump -Fc -h " <> svc <> " -U \"$POSTGRES_USER\" -d \"$POSTGRES_DB\" > /dump/backup.dump"

-- | The upload shell: gzip + a backend copy to @$DEST@. Reviewed Jobs and
-- schedules read back the exact stored bytes and compare SHA-256; fixed-key
-- Jobs create only. Legacy schedules can still use keep-last-N deletion.
uploadShell :: BackupJobInputs -> Text
uploadShell = uploadShellWithRecoveryPoint True

uploadShellWithRecoveryPoint :: Bool -> BackupJobInputs -> Text
uploadShellWithRecoveryPoint timed i =
  base <> if i ^. #selfPrune then "; " <> prune else ""
  where
    backend = i ^. #backend
    raw = sourceRawExt (i ^. #source)
    ext = sourceExt (i ^. #source)
    stamp = case i ^. #destination of
      BackupDestUrl _ -> ""
      BackupDestStamped
        | i ^. #selfPrune ->
            "DEST=\"${PREFIX}$(date -u +%Y%m%dT%H%M%SZ)." <> ext <> "\"; "
        | otherwise ->
            "test -n \"$BACKUP_RUN_ID\"; "
              <> "case \"$BACKUP_RUN_ID\" in *[!a-f0-9-]* ) exit 1;; esac; "
              <> "DEST=\"${PREFIX}${BACKUP_RUN_ID}."
              <> ext
              <> "\"; "
    base =
      "set -e; "
        <> stamp
        <> storeShellPreamble backend
        <> if i ^. #verifyStored then verifiedUpload else streamedUpload
    streamedUpload =
      "gzip -9 -c /dump/backup."
        <> raw
        <> " | "
        <> storeCpFromStdin backend "\"$DEST\""
    verifyTools = verifyToolsShell backend
    createOnly = case i ^. #destination of
      BackupDestUrl _ -> not (i ^. #selfPrune)
      BackupDestStamped -> not (i ^. #selfPrune)
    uploadVerified =
      if createOnly
        then versionedBucketShell backend <> storeCpCreateOnlyFromFile backend "/dump/backup.gz" "\"$DEST\""
        else storeCpFromStdin backend "\"$DEST\"" <> " < /dump/backup.gz"
    verifiedUpload =
      verifyTools
        <> "gzip -n -9 -c /dump/backup."
        <> raw
        <> " > /dump/backup.gz; "
        <> "EXPECTED=$(sha256sum /dump/backup.gz | cut -d' ' -f1); test ${#EXPECTED} -eq 64; "
        <> uploadVerified
        <> "; "
        <> "ACTUAL=$("
        <> storeCpToStdout backend "\"$DEST\""
        <> " | sha256sum | cut -d' ' -f1); test ${#ACTUAL} -eq 64; "
        <> "test \"$EXPECTED\" = \"$ACTUAL\""
        <> ( if sourceAttested i
               then
                 "; "
                   <> sourceProbeShell (i ^. #source)
                   <> " > /dump/source-after.json; "
                   <> "test \"$(sha256sum < /dump/source.json)\" = \"$(sha256sum < /dump/source-after.json)\"; "
                   <> "rm -f /dump/source-after.json"
               else ""
           )
        <> receiptUpload
        <> "; rm -f /dump/backup.gz"
    receiptUpload = case i ^. #receipt of
      Nothing -> ""
      Just receiptInput ->
        receiptPreamble (receiptInput ^. #destination)
          <> "; "
          <> receiptBody (receiptInput ^. #destination)
          <> " > /dump/backup.receipt.json; "
          <> receiptStoreShell backend
          <> "; rm -f /dump/backup.receipt.json /dump/backup.receipt.readback.json"
          <> (if sourceAttested i then " /dump/backup.payload.json" else "")
    receiptPreamble (FixedReceiptTarget _) = ""
    receiptPreamble BackupObjectReceiptTarget =
      "; BACKUP_RECEIPT_DEST=\"${DEST}.receipt.json\""
        <> ( if timed
               then
                 "; printf '{\"sha256\":\"%s\",\"jobUid\":\"%s\",\"object\":\"%s\",\"source\":%s,\"backup\":%s,\"recoveryPoint\":\"%s\"}\\n'"
                   <> " \"$EXPECTED\" \"$BACKUP_RUN_ID\" \"$DEST\" \"$(cat /dump/source.json)\" \"$BACKUP_RECEIPT_METADATA\" \"$(cat /dump/recovery-point)\""
               else
                 "; printf '{\"sha256\":\"%s\",\"jobUid\":\"%s\",\"object\":\"%s\",\"source\":%s,\"backup\":%s}\\n'"
                   <> " \"$EXPECTED\" \"$BACKUP_RUN_ID\" \"$DEST\" \"$(cat /dump/source.json)\" \"$BACKUP_RECEIPT_METADATA\""
           )
        <> " > /dump/backup.payload.json; "
        <> signPayloadShell
    receiptBody (FixedReceiptTarget _) =
      "printf '{\"version\":1,\"sha256\":\"%s\",\"backup\":%s}\\n'"
        <> " \"$EXPECTED\" \"$BACKUP_RECEIPT_METADATA\""
    receiptBody BackupObjectReceiptTarget =
      (if timed then "printf '{\"version\":5,\"payload\":%s,\"hmacSha256\":\"%s\"}\\n'" else "printf '{\"version\":4,\"payload\":%s,\"hmacSha256\":\"%s\"}\\n'")
        <> " \"$(cat /dump/backup.payload.json)\" \"$RECEIPT_SIGNATURE\""
    -- keep the last $KEEP objects under $PREFIX (newest sort last with reverse sort)
    prune =
      "echo pruning; "
        <> storeLs backend "\"$PREFIX\""
        <> " | sort -r | tail -n +$((KEEP+1)) "
        <> "| (grep . | "
        <> storeRmStdin backend
        <> " || true)"

-- | Render the @batch/v1@ CronJob wrapping the shared backup Job body on a
-- schedule. Named deterministically @nagare-dbbackup-\<name\>@ (the singleton
-- schedule), never overlapping (@concurrencyPolicy: Forbid@). The base inputs
-- determines its own upload verification and pruning policy.
renderBackupCronJob :: BackupCronInputs -> ByteString
renderBackupCronJob = Y.encode . backupCronJobValue

backupCronJobValue :: BackupCronInputs -> Value
backupCronJobValue = backupCronJobValueWithRecoveryPoint True

backupCronJobValueWithRecoveryPoint :: Bool -> BackupCronInputs -> Value
backupCronJobValueWithRecoveryPoint timed = cronJobValueWith (backupJobSpecValueWithRecoveryPoint timed)

-- | Legacy scheduled backup. Inline keep-last-N deletion is confined to
-- unadmitted contexts while reviewed pruning remains a separate lifecycle action.
renderDbBackupCronJob :: Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderDbBackupCronJob = renderDbBackupCronJobWithOptions False True HourlyRecoveryPoint True False True

-- | A reviewed database may schedule uploads, but the CronJob must not delete
-- older backup objects without a separate reviewed pruning decision. The Job
-- downloads the exact object and checks its SHA-256 before reporting success.
-- The context's recovery-point objective selects the cadence; a daily
-- objective is also written into the signed receipt metadata so freshness is
-- graded against the accepted schedule. Hourly omits the field, keeping the
-- bytes of schedules accepted before the objective became configurable.
renderInventoryDbBackupCronJob :: RecoveryPointObjective -> Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderInventoryDbBackupCronJob objective = renderDbBackupCronJobWithOptions True False objective False True True

-- | The current producer as accepted before hourly schedules were staggered, to recognize it.
renderUnstaggeredInventoryDbBackupCronJob :: RecoveryPointObjective -> Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderUnstaggeredInventoryDbBackupCronJob objective = renderDbBackupCronJobWithOptions False False objective False True True

-- | The current producer as accepted before its image was pinned (F143), to recognize it.
renderUnpinnedInventoryDbBackupCronJob :: RecoveryPointObjective -> Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderUnpinnedInventoryDbBackupCronJob objective = renderDbBackupCronJobWithOptions False True objective False True True

-- | Native bytes issued before reviewed backup readback verification was added.
-- Used only to recognize and upgrade an already accepted schedule.
renderPreviousInventoryDbBackupCronJob :: Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderPreviousInventoryDbBackupCronJob = renderDbBackupCronJobWithOptions False True HourlyRecoveryPoint False False True

-- | Exact signed-v4 daily producer, for recognition of accepted schedules only.
renderPreviousSignedInventoryDbBackupCronJob :: Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderPreviousSignedInventoryDbBackupCronJob = renderDbBackupCronJobWithOptions False True HourlyRecoveryPoint False True False

renderDbBackupCronJobWithOptions :: Bool -> Bool -> RecoveryPointObjective -> Bool -> Bool -> Bool -> Text -> Text -> Engine -> Text -> StoreBackend -> Int -> ByteString
renderDbBackupCronJobWithOptions staggered unpinned objective shouldPrune shouldVerify timed ns name eng version backend keep =
  renderScheduledCronJob staggered objective shouldVerify timed baseInputs $ \revision ->
    [ "database" .= name
    , "namespace" .= ns
    , "engine" .= T.toLower (T.pack (show eng))
    , "format" .= backupExt eng
    , "schedule" .= ("nagare-dbbackup-" <> name)
    , "scheduleRevision" .= revision
    , "keep" .= keep
    ]
  where
    baseInputs =
      BackupJobInputs
        { namespace = ns
        , jobName = "nagare-dbbackup-" <> name
        , source = DatabaseSource eng
        , clientImage = engineImage eng <> ":" <> version
        , unpinnedStoreImage = unpinned
        , serviceHost = name
        , secretName = dbSecretName name
        , name = name
        , destination = BackupDestStamped
        , prefix = storePrefixUrl backend (dbBackupKeyPrefix name)
        , keep = keep
        , selfPrune = shouldPrune
        , verifyStored = shouldVerify
        , receipt = Nothing
        , backend = backend
        }

-- | A backup-included application volume's reviewed schedule (EP-183 M3):
-- the same signed, read-back producer as a database, dumping a @tar@ of the
-- claim mounted read-only. The receipt's source is the claim's UID alone.
renderInventoryVolumeBackupCronJob :: RecoveryPointObjective -> Text -> Text -> Text -> StoreBackend -> Int -> ByteString
renderInventoryVolumeBackupCronJob objective ns app volume backend keep =
  renderScheduledCronJob True objective True True baseInputs $ \revision ->
    [ "app" .= app
    , "volume" .= volume
    , "namespace" .= ns
    , "format" .= volumeBackupFormat
    , "schedule" .= schedule
    , "scheduleRevision" .= revision
    , "keep" .= keep
    ]
  where
    schedule = volumeBackupScheduleName app volume
    baseInputs =
      BackupJobInputs
        { namespace = ns
        , jobName = schedule
        , source = VolumeSource
        , clientImage = storeImage backend
        , unpinnedStoreImage = False
        , serviceHost = ""
        , secretName = ""
        , name = pvcName app volume
        , destination = BackupDestStamped
        , prefix = storePrefixUrl backend (volumeBackupKeyPrefix ns app volume)
        , keep = keep
        , selfPrune = False
        , verifyStored = True
        , receipt = Nothing
        , backend = backend
        }

-- | Wrap one source's Job body as a CronJob ('renderScheduledCronJobWith').
renderScheduledCronJob ::
  Bool ->
  RecoveryPointObjective ->
  Bool ->
  Bool ->
  BackupJobInputs ->
  (Text -> [Pair]) ->
  ByteString
renderScheduledCronJob staggered objective shouldVerify timed =
  renderScheduledCronJobWith (backupJobSpecValueWithRecoveryPoint timed) staggered objective shouldVerify timed

-- ---------------------------------------------------------------------------
-- Command driver

-- | Render the old backup Job and CronJob without submitting either to Kubernetes.
-- This preview is read-only; live manual backups use reviewed Job scopes.
previewDbBackup :: Text -> Text -> StoreBackend -> Int -> IO ()
previewDbBackup ns databaseName backend keep = do
  erow <- getDatabase ns databaseName
  case erow of
    Left err -> die err
    Right r -> case parseEngine (r ^. #engine) of
      Nothing -> die ("database '" <> databaseName <> "' has an unknown engine: " <> r ^. #engine)
      Just eng -> do
        now <- getCurrentTime
        let ts = snapshotTimestamp now
            image = engineImage eng <> ":" <> r ^. #version
            dest = storeObjectUrl backend (dbBackupObjectPath databaseName ts (backupExt eng))
            jobInputs =
              BackupJobInputs
                { namespace = ns
                , jobName = manualBackupJobName databaseName ts
                , source = DatabaseSource eng
                , clientImage = image
                , unpinnedStoreImage = False
                , serviceHost = databaseName
                , secretName = dbSecretName databaseName
                , name = databaseName
                , destination = BackupDestUrl dest
                , prefix = storePrefixUrl backend (dbBackupKeyPrefix databaseName)
                , keep = keep
                , selfPrune = False
                , verifyStored = False
                , receipt = Nothing
                , backend = backend
                }
            cronInputs =
              BackupCronInputs
                { schedule = defaultBackupSchedule
                , base =
                    jobInputs
                      & #jobName
                      .~ "nagare-dbbackup-"
                      <> databaseName
                        & #destination
                        .~ BackupDestStamped
                        & #selfPrune
                        .~ True
                }
        TIO.putStrLn "--- Backup Job manifest ---"
        BS.putStr (renderBackupJob jobInputs)
        TIO.putStrLn ""
        TIO.putStrLn "--- Backup CronJob manifest ---"
        BS.putStr (renderBackupCronJob cronInputs)

die :: Text -> IO a
die msg = do
  TIO.hPutStrLn stderr ("nagarectl: " <> msg)
  exitFailure
