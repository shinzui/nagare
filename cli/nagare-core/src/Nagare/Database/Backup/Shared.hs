-- | What every scheduled backup producer shares (EP-289 moved it out of
-- "Nagare.Database.Backup", which is at the repository's file cap, so the
-- PostgreSQL chain producer can reuse it): the Job inputs, the source probe,
-- labels and env helpers, the CronJob wrapper with its schedule revision, and
-- the shell that signs, uploads and reads back a receipt. Nothing here changes
-- a rendered byte of an existing producer.
module Nagare.Database.Backup.Shared
  ( -- * Inputs
    BackupDest (..)
  , BackupReceiptTarget (..)
  , BackupReceipt (..)
  , BackupSource (..)
  , BackupJobInputs (..)
  , BackupCronInputs (..)
  , defaultBackupSchedule
  , clickHouseSource
  , sourceAttested

    -- * Job pieces
  , sourceProbeShell
  , jobMetadata
  , labelsValue
  , podLabelsValue
  , dumpMount
  , plainEnv
  , secretEnv
  , runIdEnv
  , dumpEnv
  , waitForServer
  , readyProbe
  , uploadImage

    -- * Shells
  , verifyToolsShell
  , versionedBucketShell
  , signPayloadShell
  , receiptStoreShell

    -- * CronJob
  , cronJobValueWith
  , renderScheduledCronJobWith
  )
where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Types (Pair)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Yaml qualified as Y
import Nagare.Cluster.GcsJob
  ( StoreBackend (..)
  , previousStoreImage
  , storeCpCreateOnlyFromFile
  , storeCpToStdout
  , storeImage
  )
import Nagare.Dsl.Database (Engine (..))
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.BackupFreshness
  ( RecoveryPointObjective (HourlyRecoveryPoint)
  , producerSchedule
  , recoveryPointObjectiveText
  )
import Nagare.Resource.Canonical (canonicalValue, contentDigest)
import Nagare.Resource.Types (digestText)

-- | The default scheduled-backup cron expression: 03:17 UTC daily (a quiet,
-- deterministic time; the odd minute avoids a top-of-hour thundering herd).
defaultBackupSchedule :: Text
defaultBackupSchedule = "17 3 * * *"

-- | Where the upload container writes the dump.
data BackupDest
  = -- | A fixed object URL: the on-demand Job names its timestamp up front.
    BackupDestUrl !Text
  | -- | A runtime-selected key. Reviewed schedules use the CronJob-created
    -- Job's UID; legacy self-pruning schedules retain their timestamp key.
    BackupDestStamped
  deriving stock (Generic, Eq, Show)

-- | A checked upload receipt. A scheduled receipt also records the physical
-- Job UID, but is not accepted backup authority until separate ingestion has
-- verified its delegation and source incarnation.
data BackupReceiptTarget = FixedReceiptTarget !Text | BackupObjectReceiptTarget
  deriving stock (Generic, Eq, Show)

data BackupReceipt = BackupReceipt
  { destination :: !BackupReceiptTarget
  , metadataJson :: !Text
  }
  deriving stock (Generic, Eq, Show)

-- | What a backup Job dumps: a managed database through its engine client, or
-- an application volume's claim (named by 'name'), mounted read-only and
-- archived with @tar@.
data BackupSource
  = DatabaseSource !Engine
  | VolumeSource
  | -- | An app database (EP-202): its logical databases, dumped with the
    -- app's own migration credential from the shared server, or as the
    -- server administrator with the app's role file when the app owns it
    -- (EP-257, EP-258): then its owner user is named.
    AppDatabaseSource !Engine ![Text] !(Maybe Text)
  deriving stock (Generic, Eq, Show)

-- | ClickHouse writes its archive on the server's own volume, so its Job reads
-- that claim from the server's node.
clickHouseSource :: BackupSource -> Bool
clickHouseSource = \case
  DatabaseSource ClickHouse -> True
  AppDatabaseSource ClickHouse _ _ -> True
  _ -> False

data BackupJobInputs = BackupJobInputs
  { namespace :: !Text
  , jobName :: !Text
  , source :: !BackupSource
  , clientImage :: !Text
  , unpinnedStoreImage :: !Bool
  -- ^ when True, only to recognize a schedule accepted before the image was pinned (F143).
  , serviceHost :: !Text
  , secretName :: !Text
  , name :: !Text
  -- ^ the database name, or the volume's claim name
  , destination :: !BackupDest
  -- ^ the destination (Job: a fixed timestamped object; CronJob: stamped at run time)
  , prefix :: !Text
  -- ^ the @gs://@ listing prefix (for the self-prune step)
  , keep :: !Int
  , selfPrune :: !Bool
  -- ^ when True (only a legacy CronJob), the upload container prunes inline
  , verifyStored :: !Bool
  -- ^ when True, a successful Job read back the exact compressed object bytes.
  , receipt :: !(Maybe BackupReceipt)
  -- ^ an optional create-only per-object receipt for reviewed manual backups.
  , backend :: !StoreBackend
  -- ^ the object-store backend (EP-84): GCS in cloud mode, MinIO in local mode.
  -- Drives the upload container's image, env, destination URL, and shell verbs.
  }
  deriving stock (Generic, Eq, Show)

-- | Only reviewed schedules use a dedicated account to observe their source.
-- A manual backup already pins the source through its accepted review.
sourceAttested :: BackupJobInputs -> Bool
sourceAttested i = case i ^. #receipt of
  Just (BackupReceipt BackupObjectReceiptTarget _) -> True
  _ -> False

-- | A volume's source is its claim alone; a database's is its StatefulSet and
-- data claim. The volume form names the claim through @BACKUP_SOURCE_NAME@.
sourceProbeShell :: BackupSource -> Text
sourceProbeShell VolumeSource = sourceProbeWith "paths={\"pvcUid\":\"/api/v1/namespaces/\"+ns+\"/persistentvolumeclaims/\"+name}; "
sourceProbeShell _ =
  sourceProbeWith
    ( "paths={\"statefulSetUid\":\"/apis/apps/v1/namespaces/\"+ns+\"/statefulsets/\"+name,"
        <> "\"pvcUid\":\"/api/v1/namespaces/\"+ns+\"/persistentvolumeclaims/nagare-db-\"+name+\"-data\"}; "
    )

sourceProbeWith :: Text -> Text
sourceProbeWith paths =
  "python3 -c 'import json,os,ssl,urllib.request; "
    <> "p=\"/var/run/secrets/kubernetes.io/serviceaccount/\"; "
    <> "ns=open(p+\"namespace\").read().strip(); "
    <> "token=open(p+\"token\").read().strip(); "
    <> "ctx=ssl.create_default_context(cafile=p+\"ca.crt\"); "
    <> "base=\"https://\"+os.environ[\"KUBERNETES_SERVICE_HOST\"]+\":\"+os.environ.get(\"KUBERNETES_SERVICE_PORT_HTTPS\",\"443\"); "
    <> "name=os.environ[\"BACKUP_SOURCE_NAME\"]; "
    <> paths
    <> "result={key:json.load(urllib.request.urlopen(urllib.request.Request(base+path,headers={\"Authorization\":\"Bearer \"+token}),context=ctx,timeout=20))[\"metadata\"][\"uid\"] for key,path in paths.items()}; "
    <> "assert all(result.values()); print(json.dumps(result,sort_keys=True,separators=(\",\",\":\")))'"

jobMetadata :: BackupJobInputs -> Value
jobMetadata i =
  object
    [ "name" .= (i ^. #jobName)
    , "namespace" .= (i ^. #namespace)
    , "labels" .= labelsValue i
    ]

labelsValue :: BackupJobInputs -> Value
labelsValue i =
  object
    [ "nagare.dev/managed-by" .= ("nagarectl" :: Text)
    , (if i ^. #source == VolumeSource then "nagare.dev/volume-claim" else "nagare.dev/database") .= (i ^. #name)
    ]

-- | A Job's pods never carry @nagare.dev/database@: the server's Service
-- selects that label, and would route connections to a running Job pod.
podLabelsValue :: BackupJobInputs -> Value
podLabelsValue i =
  object
    [ "nagare.dev/managed-by" .= ("nagarectl" :: Text)
    , (if i ^. #source == VolumeSource then "nagare.dev/volume-claim" else "nagare.dev/database-job") .= (i ^. #name)
    ]

dumpMount :: Value
dumpMount = object ["name" .= ("dump" :: Text), "mountPath" .= ("/dump" :: Text)]

plainEnv :: Text -> Text -> Value
plainEnv n v = object ["name" .= n, "value" .= v]

-- | An env var sourced from a key of the managed Secret.
secretEnv :: Text -> Text -> Text -> Value
secretEnv n secret key =
  object
    [ "name" .= n
    , "valueFrom" .= object ["secretKeyRef" .= object ["name" .= secret, "key" .= key]]
    ]

-- | The dump container's credential env, per engine. Postgres' @pg_dump@ reads
-- @PGPASSWORD@; the others read the password directly.
dumpEnv :: Engine -> Text -> [Value]
dumpEnv Postgres secret =
  [ secretEnv "PGPASSWORD" secret "POSTGRES_PASSWORD"
  , secretEnv "POSTGRES_USER" secret "POSTGRES_USER"
  , secretEnv "POSTGRES_DB" secret "POSTGRES_DB"
  ]
dumpEnv Redis secret = [secretEnv "REDIS_PASSWORD" secret "REDIS_PASSWORD"]
dumpEnv ClickHouse secret =
  [ secretEnv "CLICKHOUSE_USER" secret "CLICKHOUSE_USER"
  , secretEnv "CLICKHOUSE_PASSWORD" secret "CLICKHOUSE_PASSWORD"
  ]

-- | Wait up to five minutes for the database to accept connections. A CronJob
-- that missed its schedule while the VM was stopped runs right after boot: first
-- CoreDNS does not yet resolve the Service, then the server refuses connections
-- while it starts (the pod reports Ready before Postgres listens). Each probe
-- uses the engine's own client, so it covers both.
waitForServer :: Engine -> Text -> Text
waitForServer eng svc =
  "i=0; until "
    <> readyProbe eng svc
    <> " >/dev/null 2>&1; do i=$((i+1)); if [ \"$i\" -ge 150 ]; then echo \""
    <> svc
    <> " is not accepting connections\" >&2; exit 1; fi; sleep 2; done; "

-- | A command that succeeds once the server accepts authenticated queries.
readyProbe :: Engine -> Text -> Text
readyProbe Postgres svc = "pg_isready -q -h " <> svc
readyProbe Redis svc = "redis-cli -h " <> svc <> " -a \"$REDIS_PASSWORD\" --no-auth-warning ping | grep -q PONG"
readyProbe ClickHouse svc =
  "clickhouse-client -h " <> svc <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" --query \"SELECT 1\""

-- | Inputs to the CronJob renderer: the schedule plus the shared backup body.
data BackupCronInputs = BackupCronInputs
  { schedule :: !Text
  , base :: !BackupJobInputs
  }
  deriving stock (Generic, Eq, Show)

uploadImage :: BackupJobInputs -> Text
uploadImage i
  | i ^. #unpinnedStoreImage = previousStoreImage (i ^. #backend)
  | otherwise = storeImage (i ^. #backend)

-- | A Job's run id: the controller UID the Job controller stamps on its pods.
runIdEnv :: Value
runIdEnv =
  object
    [ "name" .= ("BACKUP_RUN_ID" :: Text)
    , "valueFrom"
        .= object
          [ "fieldRef"
              .= object
                ["fieldPath" .= ("metadata.labels['batch.kubernetes.io/controller-uid']" :: Text)]
          ]
    ]

-- | Make sure @sha256sum@ exists in the store image.
verifyToolsShell :: StoreBackend -> Text
verifyToolsShell = \case
  GcsBackend {} -> "command -v sha256sum >/dev/null 2>&1; "
  MinioBackend {} ->
    "command -v sha256sum >/dev/null 2>&1 || dnf install -y -q coreutils >/dev/null 2>&1; "
      <> "command -v sha256sum >/dev/null 2>&1; "

-- | Reviewed local backups need a provider version ID for a later exact
-- object deletion. Existing unversioned objects are never silently pruned.
versionedBucketShell :: StoreBackend -> Text
versionedBucketShell = \case
  GcsBackend {} -> ""
  MinioBackend ref ->
    "aws s3api put-bucket-versioning --bucket "
      <> ref ^. #bucket
      <> " --versioning-configuration Status=Enabled --endpoint-url "
      <> ref ^. #endpoint
      <> "; "

-- | Sign @/dump/backup.payload.json@'s canonical JSON with the schedule's
-- HMAC key into @$RECEIPT_SIGNATURE@.
signPayloadShell :: Text
signPayloadShell =
  "RECEIPT_SIGNATURE=$(python3 -c 'import hashlib,hmac,json,os; "
    <> "payload=json.load(open(\"/dump/backup.payload.json\")); "
    <> "body=json.dumps(payload,sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False).encode(\"utf-8\"); "
    <> "print(hmac.new(bytes.fromhex(os.environ[\"BACKUP_SIGNING_KEY\"]),body,hashlib.sha256).hexdigest())')"
    <> "; test ${#RECEIPT_SIGNATURE} -eq 64"

-- | Upload @/dump/backup.receipt.json@ create-only to @$BACKUP_RECEIPT_DEST@,
-- read it back, compare SHA-256 and report it on the termination log.
receiptStoreShell :: StoreBackend -> Text
receiptStoreShell backend =
  "RECEIPT_EXPECTED=$(sha256sum /dump/backup.receipt.json | cut -d' ' -f1)"
    <> "; test ${#RECEIPT_EXPECTED} -eq 64"
    <> "; "
    <> storeCpCreateOnlyFromFile backend "/dump/backup.receipt.json" "\"$BACKUP_RECEIPT_DEST\""
    <> "; "
    <> storeCpToStdout backend "\"$BACKUP_RECEIPT_DEST\""
    <> " > /dump/backup.receipt.readback.json"
    <> "; RECEIPT_ACTUAL=$(sha256sum /dump/backup.receipt.readback.json | cut -d' ' -f1)"
    <> "; test ${#RECEIPT_ACTUAL} -eq 64"
    <> "; test \"$RECEIPT_EXPECTED\" = \"$RECEIPT_ACTUAL\""
    <> "; cat /dump/backup.receipt.readback.json > \"${BACKUP_TERMINATION_LOG_PATH:-/dev/termination-log}\""

-- | The @batch/v1@ CronJob around a Job body, named and labelled like the
-- Job, never overlapping.
cronJobValueWith :: (BackupJobInputs -> Value) -> BackupCronInputs -> Value
cronJobValueWith jobSpec i =
  object
    [ "apiVersion" .= ("batch/v1" :: Text)
    , "kind" .= ("CronJob" :: Text)
    , "metadata" .= jobMetadata (i ^. #base)
    , "spec"
        .= object
          [ "schedule" .= (i ^. #schedule)
          , "concurrencyPolicy" .= ("Forbid" :: Text)
          , "successfulJobsHistoryLimit" .= (3 :: Int)
          , "failedJobsHistoryLimit" .= (1 :: Int)
          , "jobTemplate" .= object ["spec" .= jobSpec (i ^. #base)]
          ]
    ]

-- | Wrap one source's Job body as a CronJob. A verified schedule signs its
-- receipts; their metadata names the schedule revision, which is the digest of
-- the same CronJob rendered with a zero revision. A non-hourly objective adds
-- its name to the metadata so freshness is graded against the accepted cadence.
-- Only current producers stagger (EP-238 M3); recognizers of earlier bytes do not.
renderScheduledCronJobWith ::
  (BackupJobInputs -> Value) ->
  Bool ->
  RecoveryPointObjective ->
  Bool ->
  Bool ->
  BackupJobInputs ->
  (Text -> [Pair]) ->
  ByteString
renderScheduledCronJobWith jobSpec staggered objective shouldVerify timed baseInputs metadataFields =
  Y.encode . cronJobValueWith jobSpec $
    if shouldVerify
      then
        let provisional = withReceipt (T.replicate 64 "0")
            revision =
              digestText
                ( contentDigest
                    ( either
                        (error . T.unpack)
                        id
                        (canonicalValue (cronJobValueWith jobSpec provisional))
                    )
                )
         in withReceipt revision
      else BackupCronInputs defaultBackupSchedule baseInputs
  where
    withReceipt revision =
      let metadata =
            object $
              metadataFields revision
                <> [ "recoveryPoint" .= recoveryPointObjectiveText objective
                   | timed && objective /= HourlyRecoveryPoint
                   ]
          scheduledReceipt =
            BackupReceipt
              BackupObjectReceiptTarget
              (TE.decodeUtf8 (LBS.toStrict (Aeson.encode metadata)))
       in BackupCronInputs
            (if timed then producerSchedule staggered objective (baseInputs ^. #jobName) else defaultBackupSchedule)
            (baseInputs {receipt = Just scheduledReceipt})
