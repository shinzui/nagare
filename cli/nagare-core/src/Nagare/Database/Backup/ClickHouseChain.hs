-- | A ClickHouse server's, or a ClickHouse app database's, scheduled recovery
-- points as a chain of native backups (EP-291, ADR 43): a full a day and,
-- every run in between, an increment that ClickHouse makes against that full
-- with @SETTINGS base_backup@, holding only the data parts the full lacks.
-- Every increment's base is the full, so a chain is at most two runs deep.
--
-- The Job has the shape of every reviewed producer (source, dump, upload),
-- placed on the server's node and mounting the server's data volume, because
-- ClickHouse writes its backups there:
--
-- * The schedule keeps @backups/chain/SCHEDULE/@ on that volume: @head.json@
--   names the chain's full and the SHA-256 of its stored receipt, and the
--   directory @FULL/@ keeps only the full's @.backup@ index, which is all
--   ClickHouse reads to make an increment.
-- * The @source@ container builds on the full only after checking that
--   receipt's HMAC and digest, the same source UIDs and the full's age
--   ('fullInterval'); any failed check, a missing index, and any increment
--   the server refuses make the run a full.
-- * Each run is a directory backup uploaded as one gzipped tar,
--   @PREFIX/RUN.chchain.tar.gz@, whose single top directory is the run id.
--   @head.json@ is replaced only after a full's receipt is stored and read
--   back, so it always names a fully signed run.
--
-- An app database's runs are all fulls, stored as chains of one: it backs up
-- with its migration user, whose @FILE@ grant is write-only (ADR 30), and an
-- increment has to read its base. Its schedule's full interval is zero, which
-- makes the @source@ container name no base.
module Nagare.Database.Backup.ClickHouseChain
  ( chChainFormat
  , clickHouseChainDirectory
  , renderInventoryClickHouseChainCronJob
  , renderInventoryAppDatabaseClickHouseChainCronJob
  , clickHouseChainSourceShell
  , clickHouseChainDumpShell
  , clickHouseChainUploadShell
  )
where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Nagare.Cluster.GcsJob
  ( DataMovementJob (..)
  , StoreBackend
  , dataMovementJobSpec
  , storeCpCreateOnlyFromFile
  , storeCpToStdout
  , storeEnv
  , storeHostAliases
  , storePrefixUrl
  , storeShellPreamble
  )
import Nagare.Database.AppDatabase.Backup (AppDatabaseBackup (..), appDatabaseBackupKeyPrefix, appDatabaseBackupScheduleName)
import Nagare.Database.Backup (clickHouseSourceAffinity, dbBackupKeyPrefix)
import Nagare.Database.Backup.Shared
import Nagare.Dsl.Database (Engine (ClickHouse), dbSecretName, engineImage)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.BackupChain (fullInterval)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective)

-- | The archive extension and receipt @format@ of a ClickHouse chain run.
chChainFormat :: Text
chChainFormat = "chchain.tar.gz"

-- | Where a schedule keeps its chain on the server's volume, relative to
-- ClickHouse's backups directory.
clickHouseChainDirectory :: Text -> Text
clickHouseChainDirectory schedule = "chain/" <> schedule

-- | A ClickHouse server's chain schedule. Its receipt metadata has the seven
-- fields of every database schedule, with @format@ 'chChainFormat'.
renderInventoryClickHouseChainCronJob :: RecoveryPointObjective -> Text -> Text -> Text -> StoreBackend -> Int -> ByteString
renderInventoryClickHouseChainCronJob objective ns name version backend keep =
  renderScheduledCronJobWith (chainJobSpec (round (fullInterval objective)) "DATABASE default") True objective True True baseInputs $ \revision ->
    [ "database" .= name
    , "namespace" .= ns
    , "engine" .= ("clickhouse" :: Text)
    , "format" .= chChainFormat
    , "schedule" .= ("nagare-dbbackup-" <> name)
    , "scheduleRevision" .= revision
    , "keep" .= keep
    ]
  where
    baseInputs =
      BackupJobInputs
        { namespace = ns
        , jobName = "nagare-dbbackup-" <> name
        , source = DatabaseSource ClickHouse
        , clientImage = engineImage ClickHouse <> ":" <> version
        , unpinnedStoreImage = False
        , serviceHost = name
        , secretName = dbSecretName name
        , name = name
        , destination = BackupDestStamped
        , prefix = storePrefixUrl backend (dbBackupKeyPrefix name)
        , keep = keep
        , selfPrune = False
        , verifyStored = True
        , receipt = Nothing
        , backend = backend
        }

-- | A ClickHouse app database's chain schedule: all of its logical databases
-- in each run, with its migration credential, every run a full, and the
-- receipt metadata of every app-database schedule with @format@
-- 'chChainFormat'.
renderInventoryAppDatabaseClickHouseChainCronJob :: RecoveryPointObjective -> AppDatabaseBackup -> StoreBackend -> Int -> ByteString
renderInventoryAppDatabaseClickHouseChainCronJob objective backup backend keep =
  renderScheduledCronJobWith (chainJobSpec 0 targets) True objective True True baseInputs $ \revision ->
    [ "appDatabase" .= (backup ^. #appDatabase)
    , "server" .= (backup ^. #server)
    , "databases" .= (backup ^. #databases)
    , "declaration" .= (backup ^. #declaration)
    , "namespace" .= (backup ^. #namespace)
    , "engine" .= ("clickhouse" :: Text)
    , "format" .= chChainFormat
    , "schedule" .= schedule
    , "scheduleRevision" .= revision
    , "keep" .= keep
    ]
  where
    schedule = appDatabaseBackupScheduleName (backup ^. #appDatabase)
    targets = T.intercalate ", " ["DATABASE " <> database | database <- backup ^. #databases]
    baseInputs =
      BackupJobInputs
        { namespace = backup ^. #namespace
        , jobName = schedule
        , source = AppDatabaseSource ClickHouse (backup ^. #databases) Nothing
        , clientImage = backup ^. #clientImage
        , unpinnedStoreImage = False
        , serviceHost = backup ^. #server
        , secretName = backup ^. #appDatabase <> "-migration"
        , name = backup ^. #server
        , destination = BackupDestStamped
        , prefix = storePrefixUrl backend (appDatabaseBackupKeyPrefix (backup ^. #namespace) (backup ^. #appDatabase))
        , keep = keep
        , selfPrune = False
        , verifyStored = True
        , receipt = Nothing
        , backend = backend
        }

-- | The chain Job; a full interval of zero seconds makes every run a full.
chainJobSpec :: Int -> Text -> BackupJobInputs -> Value
chainJobSpec interval targets i =
  dataMovementJobSpec
    DataMovementJob
      { templateLabels = Just (podLabelsValue i)
      , serviceAccountName = Just (i ^. #jobName)
      , backoffLimit = 2
      , hostAliases = storeHostAliases backend
      , affinity = Just (clickHouseSourceAffinity (i ^. #namespace) (i ^. #name))
      , initContainers = [sourceContainer, dumpContainer]
      , containers = [uploadContainer]
      , volumes =
          [ object ["name" .= ("dump" :: Text), "emptyDir" .= object []]
          , object
              [ "name" .= ("source-data" :: Text)
              , "persistentVolumeClaim" .= object ["claimName" .= dbPvcName (i ^. #name)]
              ]
          ]
      }
  where
    backend = i ^. #backend
    scheduleEnv = plainEnv "CHAIN_SCHEDULE" (i ^. #jobName)
    signingEnv = secretEnv "BACKUP_SIGNING_KEY" (i ^. #jobName <> "-signing") "HMAC_KEY"
    sourceData readOnly = object (["name" .= ("source-data" :: Text), "mountPath" .= ("/source-data" :: Text)] <> ["readOnly" .= True | readOnly])
    sourceContainer =
      object
        [ "name" .= ("source" :: Text)
        , "image" .= uploadImage i
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [clickHouseChainSourceShell backend]
        , "env"
            .= toJSON
              ( [ plainEnv "BACKUP_SOURCE_NAME" (i ^. #name)
                , plainEnv "PREFIX" (i ^. #prefix)
                , scheduleEnv
                , plainEnv "CHAIN_FULL_INTERVAL" (T.pack (show interval))
                , signingEnv
                ]
                  <> storeEnv backend
              )
        , "volumeMounts" .= toJSON [dumpMount, sourceData True]
        ]
    dumpContainer =
      object
        [ "name" .= ("dump" :: Text)
        , "image" .= (i ^. #clientImage)
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [clickHouseChainDumpShell targets (i ^. #serviceHost)]
        , "env" .= toJSON (dumpEnv ClickHouse (i ^. #secretName) <> [runIdEnv, scheduleEnv])
        , "volumeMounts" .= toJSON [dumpMount, sourceData False]
        ]
    uploadContainer =
      object
        [ "name" .= ("upload" :: Text)
        , "image" .= uploadImage i
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [clickHouseChainUploadShell backend]
        , "env"
            .= toJSON
              ( [ plainEnv "PREFIX" (i ^. #prefix)
                , plainEnv "KEEP" (T.pack (show (i ^. #keep)))
                , runIdEnv
                , plainEnv "BACKUP_SOURCE_NAME" (i ^. #name)
                , scheduleEnv
                , signingEnv
                ]
                  <> [plainEnv "BACKUP_RECEIPT_METADATA" (r ^. #metadataJson) | Just r <- [i ^. #receipt]]
                  <> storeEnv backend
              )
        , "volumeMounts" .= toJSON [dumpMount, sourceData False]
        ]

-- | The chain directory on the mounted volume, from @$CHAIN_SCHEDULE@.
chainPath :: Text
chainPath = "/source-data/backups/chain/${CHAIN_SCHEDULE}"

-- | Record the recovery point and the source, then name the full to build on
-- in @/dump/base@ only if every check on its receipt passes.
clickHouseChainSourceShell :: StoreBackend -> Text
clickHouseChainSourceShell backend =
  "set -eu; python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime(\"%Y-%m-%dT%H:%M:%SZ\"))' > /dump/recovery-point; "
    <> sourceProbeShell (DatabaseSource ClickHouse)
    <> " > /dump/source.json; "
    <> storeShellPreamble backend
    <> "case \"$CHAIN_SCHEDULE\" in ''|*[!a-z0-9-]*) exit 1;; esac; "
    <> "rm -rf /dump/base; mkdir -p /dump/base; HEAD=\""
    <> chainPath
    <> "/head.json\"; "
    <> "if [ \"$CHAIN_FULL_INTERVAL\" -gt 0 ] && [ -s \"$HEAD\" ]; then "
    <> "FULL_RUN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"run\"])' \"$HEAD\" 2>/dev/null || true); "
    <> "case \"$FULL_RUN\" in ''|*[!a-f0-9-]*) FULL_RUN='';; esac; "
    <> "if [ -n \"$FULL_RUN\" ] && "
    <> storeCpToStdout backend ("\"${PREFIX}${FULL_RUN}." <> chChainFormat <> ".receipt.json\"")
    <> " > /dump/base-receipt.json 2>/dev/null; then "
    <> "FULL_RUN=\"$FULL_RUN\" HEAD=\"$HEAD\" python3 -c '"
    <> verifyFullProgram
    <> "' || { echo \"the chain's full $FULL_RUN does not verify; taking a full\" >&2; rm -f /dump/base/full /dump/base/link.json; }; "
    <> "fi; fi; rm -f /dump/base-receipt.json"

-- | Check the full named by @head.json@ against its stored receipt: its HMAC,
-- run id, that it is a full, the digest @head.json@ pinned, the source, and
-- its age. On success, write the full's run and the link this run will sign.
verifyFullProgram :: Text
verifyFullProgram =
  T.intercalate
    "\n"
    [ "import datetime,hashlib,hmac,json,os"
    , "raw=open(\"/dump/base-receipt.json\",\"rb\").read()"
    , "receipt=json.loads(raw)"
    , "payload=receipt[\"payload\"]"
    , "chain=payload[\"chain\"]"
    , "run=os.environ[\"FULL_RUN\"]"
    , "head=json.load(open(os.environ[\"HEAD\"]))"
    , "body=json.dumps(payload,sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False).encode(\"utf-8\")"
    , "signature=hmac.new(bytes.fromhex(os.environ[\"BACKUP_SIGNING_KEY\"]),body,hashlib.sha256).hexdigest()"
    , "assert receipt[\"version\"]==6 and hmac.compare_digest(signature,receipt[\"hmacSha256\"])"
    , "assert payload[\"jobUid\"]==run and chain[\"full\"]==run and chain[\"base\"] is None"
    , "digest=hashlib.sha256(raw).hexdigest()"
    , "assert head[\"run\"]==run and head[\"receiptSha256\"]==digest"
    , "assert payload[\"source\"]==json.load(open(\"/dump/source.json\"))"
    , "stamp=lambda text: datetime.datetime.strptime(text,\"%Y-%m-%dT%H:%M:%SZ\")"
    , "age=(stamp(open(\"/dump/recovery-point\").read().strip())-stamp(payload[\"recoveryPoint\"])).total_seconds()"
    , "assert 0<=age<int(os.environ[\"CHAIN_FULL_INTERVAL\"])"
    , "open(\"/dump/base/full\",\"w\").write(run)"
    , "open(\"/dump/base/link.json\",\"w\").write(json.dumps({\"full\":run,\"base\":run,\"baseReceipt\":digest}))"
    ]

-- | Clear everything in the chain directory but the verified full's index,
-- then take an increment against that index, or a full when there is none
-- or the server refuses the increment, and pack the run's directory. A full
-- then keeps only its @.backup@ on the volume.
clickHouseChainDumpShell :: Text -> Text -> Text
clickHouseChainDumpShell targets svc =
  "set -e; "
    <> waitForServer ClickHouse svc
    <> "case \"$BACKUP_RUN_ID\" in ''|*[!a-f0-9-]*) exit 1;; esac; "
    <> "case \"$CHAIN_SCHEDULE\" in ''|*[!a-z0-9-]*) exit 1;; esac; "
    <> "CHAIN=\""
    <> chainPath
    <> "\"; FULL=''; "
    <> "if [ -s /dump/base/link.json ] && [ -s /dump/base/full ]; then FULL=$(cat /dump/base/full); fi; "
    <> "case \"$FULL\" in *[!a-f0-9-]*) FULL='';; esac; "
    <> "if [ -n \"$FULL\" ] && [ ! -s \"$CHAIN/$FULL/.backup\" ]; then echo \"the full's index is missing; taking a full\" >&2; FULL=''; fi; "
    <> "for entry in \"$CHAIN\"/*; do [ -e \"$entry\" ] || continue; name=${entry##*/}; "
    <> "if [ \"$name\" = head.json ] || { [ -n \"$FULL\" ] && [ \"$name\" = \"$FULL\" ]; }; then continue; fi; rm -rf -- \"$entry\"; done; "
    <> "if [ -n \"$FULL\" ]; then "
    <> backup ("inc/${BACKUP_RUN_ID}/') SETTINGS base_backup = File('" <> chainRelative <> "/${FULL}/')")
    <> " || { echo 'incremental backup refused; taking a full' >&2; rm -rf \"$CHAIN/inc\"; FULL=''; }; fi; "
    <> "if [ -z \"$FULL\" ]; then rm -f /dump/base/full /dump/base/link.json; "
    <> backup "${BACKUP_RUN_ID}/')"
    <> "; PARENT=\"$CHAIN\"; else PARENT=\"$CHAIN/inc\"; fi; "
    <> "test -s \"$PARENT/$BACKUP_RUN_ID/.backup\"; "
    <> "tar -C \"$PARENT\" -czf /dump/backup."
    <> chChainFormat
    <> " \"$BACKUP_RUN_ID\"; "
    <> "if [ -z \"$FULL\" ]; then find \"$PARENT/$BACKUP_RUN_ID\" -mindepth 1 ! -type d ! -name .backup -delete; "
    <> "find \"$PARENT/$BACKUP_RUN_ID\" -mindepth 1 -type d -empty -delete; else rm -rf \"$CHAIN/inc\"; fi"
  where
    chainRelative = clickHouseChainDirectory "${CHAIN_SCHEDULE}"
    backup rest =
      "clickhouse-client -h "
        <> svc
        <> " --user \"$CLICKHOUSE_USER\" --password \"$CLICKHOUSE_PASSWORD\" --query \"BACKUP "
        <> targets
        <> " TO File('"
        <> chainRelative
        <> "/"
        <> rest
        <> "\""

-- | Store the archive create-only and read it back, check the source again,
-- sign a version 6 receipt with this run's chain link, store and read it
-- back, and only then, for a full, name it in @head.json@ and remove the
-- previous full's index.
clickHouseChainUploadShell :: StoreBackend -> Text
clickHouseChainUploadShell backend =
  "set -e; test -n \"$BACKUP_RUN_ID\"; "
    <> "case \"$BACKUP_RUN_ID\" in *[!a-f0-9-]* ) exit 1;; esac; "
    <> "case \"$CHAIN_SCHEDULE\" in ''|*[!a-z0-9-]*) exit 1;; esac; "
    <> "CHAIN=\""
    <> chainPath
    <> "\"; DEST=\"${PREFIX}${BACKUP_RUN_ID}."
    <> chChainFormat
    <> "\"; "
    <> storeShellPreamble backend
    <> verifyToolsShell backend
    <> "EXPECTED=$(sha256sum /dump/backup."
    <> chChainFormat
    <> " | cut -d' ' -f1); test ${#EXPECTED} -eq 64; "
    <> versionedBucketShell backend
    <> storeCpCreateOnlyFromFile backend ("/dump/backup." <> chChainFormat) "\"$DEST\""
    <> "; ACTUAL=$("
    <> storeCpToStdout backend "\"$DEST\""
    <> " | sha256sum | cut -d' ' -f1); test ${#ACTUAL} -eq 64; "
    <> "test \"$EXPECTED\" = \"$ACTUAL\"; "
    <> sourceProbeShell (DatabaseSource ClickHouse)
    <> " > /dump/source-after.json; "
    <> "test \"$(sha256sum < /dump/source.json)\" = \"$(sha256sum < /dump/source-after.json)\"; "
    <> "rm -f /dump/source-after.json; "
    <> "python3 -c 'import json,os; run=os.environ[\"BACKUP_RUN_ID\"]; "
    <> "link=json.load(open(\"/dump/base/link.json\")) if os.path.exists(\"/dump/base/link.json\") else {\"full\":run,\"base\":None,\"baseReceipt\":None}; "
    <> "open(\"/dump/chain.json\",\"w\").write(json.dumps({\"full\":link[\"full\"],\"base\":link[\"base\"],\"baseReceipt\":link[\"baseReceipt\"],\"state\":None},sort_keys=True,separators=(\",\",\":\")))'; "
    <> "BACKUP_RECEIPT_DEST=\"${DEST}.receipt.json\"; "
    <> "printf '{\"sha256\":\"%s\",\"jobUid\":\"%s\",\"object\":\"%s\",\"source\":%s,\"backup\":%s,\"recoveryPoint\":\"%s\",\"chain\":%s}\\n'"
    <> " \"$EXPECTED\" \"$BACKUP_RUN_ID\" \"$DEST\" \"$(cat /dump/source.json)\" \"$BACKUP_RECEIPT_METADATA\" \"$(cat /dump/recovery-point)\" \"$(cat /dump/chain.json)\""
    <> " > /dump/backup.payload.json; "
    <> signPayloadShell
    <> "; printf '{\"version\":6,\"payload\":%s,\"hmacSha256\":\"%s\"}\\n' \"$(cat /dump/backup.payload.json)\" \"$RECEIPT_SIGNATURE\""
    <> " > /dump/backup.receipt.json; "
    <> receiptStoreShell backend
    <> "; if [ ! -s /dump/base/link.json ]; then "
    <> "printf '{\"receiptSha256\":\"%s\",\"run\":\"%s\"}\\n' \"$RECEIPT_ACTUAL\" \"$BACKUP_RUN_ID\" > \"$CHAIN/head.json.next\"; "
    <> "mv \"$CHAIN/head.json.next\" \"$CHAIN/head.json\"; "
    <> "for entry in \"$CHAIN\"/*; do [ -e \"$entry\" ] || continue; name=${entry##*/}; "
    <> "if [ \"$name\" = head.json ] || [ \"$name\" = \"$BACKUP_RUN_ID\" ]; then continue; fi; rm -rf -- \"$entry\"; done; fi; "
    <> "rm -f /dump/backup."
    <> chChainFormat
    <> " /dump/backup.payload.json /dump/backup.receipt.json /dump/backup.receipt.readback.json /dump/chain.json"
