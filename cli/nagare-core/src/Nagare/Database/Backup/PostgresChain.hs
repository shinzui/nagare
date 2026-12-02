-- | A PostgreSQL 17+ server's scheduled recovery points as a chain of base
-- backups (EP-289, ADR 43): a full a day and, every run in between, an
-- incremental base backup of the blocks changed since the previous run.
--
-- The Job has the shape of every reviewed producer: a @source@ init container
-- records the recovery-point time and the source's UIDs, a @dump@ init
-- container in the server's image takes the backup, and the @upload@
-- container stores it create-only, reads it back and signs a version 6
-- receipt. Two things are new:
--
-- * The previous run's backup manifest travels in a small state object,
--   'chainStateKey', outside the schedule's key prefix. Its SHA-256 is signed
--   in the receipt (@chain.state@), so the next run builds on it only after
--   checking it against that run's authenticated receipt, the same source
--   UIDs and the full's age ('fullInterval'). Any failed check, and any
--   increment the server refuses, makes the run a full.
-- * The archive @databases/NAME/RUN.pgchain.tar@ is an uncompressed tar of
--   @pg_basebackup -Ft -X stream --gzip@'s @base.tar.gz@, @pg_wal.tar.gz@
--   and @backup_manifest@.
--
-- The state object is overwritten only after the receipt is stored and read
-- back, so it always names a fully signed run.
module Nagare.Database.Backup.PostgresChain
  ( pgChainFormat
  , chainStateKey
  , renderInventoryPostgresChainCronJob
  , chainSourceShell
  , chainDumpShell
  , chainUploadShell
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
  , storeCpFromStdin
  , storeCpToStdout
  , storeEnv
  , storeHostAliases
  , storeObjectUrl
  , storePrefixUrl
  , storeShellPreamble
  )
import Nagare.Database.Backup (dbBackupKeyPrefix)
import Nagare.Database.Backup.Shared
import Nagare.Dsl.Database (Engine (Postgres), dbSecretName, engineImage)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.BackupChain (fullInterval)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective)

-- | The archive extension and receipt @format@ of a chain run.
pgChainFormat :: Text
pgChainFormat = "pgchain.tar"

-- | The key, within the bucket, of a server's continuation state.
chainStateKey :: Text -> Text -> Text
chainStateKey namespaceName database = "database-chains/" <> namespaceName <> "/" <> database <> "/head"

-- | The reviewed schedule of a PostgreSQL server whose recovery points form
-- a chain. Its receipt metadata has the seven fields of every database
-- schedule, with @format@ 'pgChainFormat'.
renderInventoryPostgresChainCronJob :: RecoveryPointObjective -> Text -> Text -> Text -> StoreBackend -> Int -> ByteString
renderInventoryPostgresChainCronJob objective ns name version backend keep =
  renderScheduledCronJobWith (chainJobSpec objective) True objective True True baseInputs $ \revision ->
    [ "database" .= name
    , "namespace" .= ns
    , "engine" .= ("postgres" :: Text)
    , "format" .= pgChainFormat
    , "schedule" .= ("nagare-dbbackup-" <> name)
    , "scheduleRevision" .= revision
    , "keep" .= keep
    ]
  where
    baseInputs =
      BackupJobInputs
        { namespace = ns
        , jobName = "nagare-dbbackup-" <> name
        , source = DatabaseSource Postgres
        , clientImage = engineImage Postgres <> ":" <> version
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

chainJobSpec :: RecoveryPointObjective -> BackupJobInputs -> Value
chainJobSpec objective i =
  dataMovementJobSpec
    DataMovementJob
      { templateLabels = Just (podLabelsValue i)
      , serviceAccountName = Just (i ^. #jobName)
      , backoffLimit = 2
      , hostAliases = storeHostAliases backend
      , affinity = Nothing
      , initContainers = [sourceContainer, dumpContainer]
      , containers = [uploadContainer]
      , volumes = [object ["name" .= ("dump" :: Text), "emptyDir" .= object []]]
      }
  where
    backend = i ^. #backend
    stateEnv = plainEnv "CHAIN_STATE" (storeObjectUrl backend (chainStateKey (i ^. #namespace) (i ^. #name)))
    signingEnv = secretEnv "BACKUP_SIGNING_KEY" (i ^. #jobName <> "-signing") "HMAC_KEY"
    sourceContainer =
      object
        [ "name" .= ("source" :: Text)
        , "image" .= uploadImage i
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [chainSourceShell backend]
        , "env"
            .= toJSON
              ( [ plainEnv "BACKUP_SOURCE_NAME" (i ^. #name)
                , plainEnv "PREFIX" (i ^. #prefix)
                , stateEnv
                , plainEnv "CHAIN_FULL_INTERVAL" (T.pack (show (round (fullInterval objective) :: Int)))
                , signingEnv
                ]
                  <> storeEnv backend
              )
        , "volumeMounts" .= toJSON [dumpMount]
        ]
    dumpContainer =
      object
        [ "name" .= ("dump" :: Text)
        , "image" .= (i ^. #clientImage)
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [chainDumpShell (i ^. #serviceHost)]
        , "env" .= toJSON (dumpEnv Postgres (i ^. #secretName))
        , "volumeMounts" .= toJSON [dumpMount]
        ]
    uploadContainer =
      object
        [ "name" .= ("upload" :: Text)
        , "image" .= uploadImage i
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [chainUploadShell backend]
        , "env"
            .= toJSON
              ( [ plainEnv "PREFIX" (i ^. #prefix)
                , plainEnv "KEEP" (T.pack (show (i ^. #keep)))
                , runIdEnv
                , plainEnv "BACKUP_SOURCE_NAME" (i ^. #name)
                , signingEnv
                , stateEnv
                ]
                  <> [plainEnv "BACKUP_RECEIPT_METADATA" (r ^. #metadataJson) | Just r <- [i ^. #receipt]]
                  <> storeEnv backend
              )
        , "volumeMounts" .= toJSON [dumpMount]
        ]

-- | Record the recovery point and the source, then keep the previous run's
-- manifest in @/dump/base@ only if every check on the state object passes.
chainSourceShell :: StoreBackend -> Text
chainSourceShell backend =
  "set -eu; python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime(\"%Y-%m-%dT%H:%M:%SZ\"))' > /dump/recovery-point; "
    <> sourceProbeShell (DatabaseSource Postgres)
    <> " > /dump/source.json; "
    <> storeShellPreamble backend
    <> "rm -rf /dump/base; mkdir -p /dump/base; "
    <> "if "
    <> storeCpToStdout backend "\"$CHAIN_STATE\""
    <> " > /dump/state.tgz 2>/dev/null; then "
    <> "BASE_RUN=$(python3 -c 'import json,tarfile; print(json.load(tarfile.open(\"/dump/state.tgz\").extractfile(\"head.json\"))[\"run\"])' 2>/dev/null || true); "
    <> "case \"$BASE_RUN\" in ''|*[!a-f0-9-]*) BASE_RUN='';; esac; "
    <> "if [ -n \"$BASE_RUN\" ] && "
    <> storeCpToStdout backend ("\"${PREFIX}${BASE_RUN}." <> pgChainFormat <> ".receipt.json\"")
    <> " > /dump/base-receipt.json 2>/dev/null; then "
    <> "BASE_RUN=\"$BASE_RUN\" python3 -c '"
    <> verifyStateProgram
    <> "' || { echo \"continuation state of $BASE_RUN does not verify; taking a full\" >&2; rm -f /dump/base/backup_manifest /dump/base/link.json; }; "
    <> "fi; fi; rm -f /dump/state.tgz /dump/base-receipt.json"

-- | Check the state object against the previous run's receipt: its HMAC, run
-- id, state digest and source, and the age of the chain's full. On success,
-- write the manifest to build on and the link this run will sign.
verifyStateProgram :: Text
verifyStateProgram =
  T.intercalate
    "\n"
    [ "import datetime,hashlib,hmac,io,json,os,tarfile"
    , "state=open(\"/dump/state.tgz\",\"rb\").read()"
    , "raw=open(\"/dump/base-receipt.json\",\"rb\").read()"
    , "receipt=json.loads(raw)"
    , "payload=receipt[\"payload\"]"
    , "chain=payload[\"chain\"]"
    , "run=os.environ[\"BASE_RUN\"]"
    , "body=json.dumps(payload,sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False).encode(\"utf-8\")"
    , "signature=hmac.new(bytes.fromhex(os.environ[\"BACKUP_SIGNING_KEY\"]),body,hashlib.sha256).hexdigest()"
    , "assert receipt[\"version\"]==6 and hmac.compare_digest(signature,receipt[\"hmacSha256\"])"
    , "assert payload[\"jobUid\"]==run and chain[\"state\"]==hashlib.sha256(state).hexdigest()"
    , "assert payload[\"source\"]==json.load(open(\"/dump/source.json\"))"
    , "archive=tarfile.open(fileobj=io.BytesIO(state))"
    , "head=json.load(archive.extractfile(\"head.json\"))"
    , "assert head[\"run\"]==run and head[\"full\"]==chain[\"full\"]"
    , "stamp=lambda text: datetime.datetime.strptime(text,\"%Y-%m-%dT%H:%M:%SZ\")"
    , "age=(stamp(open(\"/dump/recovery-point\").read().strip())-stamp(head[\"fullRecoveryPoint\"])).total_seconds()"
    , "assert 0<=age<int(os.environ[\"CHAIN_FULL_INTERVAL\"])"
    , "manifest=archive.extractfile(\"backup_manifest\").read()"
    , "assert manifest"
    , "open(\"/dump/base/backup_manifest\",\"wb\").write(manifest)"
    , "link={\"full\":chain[\"full\"],\"base\":run,\"baseReceipt\":hashlib.sha256(raw).hexdigest(),\"fullRecoveryPoint\":head[\"fullRecoveryPoint\"]}"
    , "open(\"/dump/base/link.json\",\"w\").write(json.dumps(link))"
    ]

-- | Take an incremental base backup on the verified manifest, or a full when
-- there is none or the server refuses the increment, and pack the archive.
-- A server with a tablespace would add a tar the restore does not read, so
-- any other output fails the run.
chainDumpShell :: Text -> Text
chainDumpShell svc =
  "set -e; "
    <> waitForServer Postgres svc
    <> "rm -rf /dump/pg; "
    <> "if [ -s /dump/base/backup_manifest ] && [ -s /dump/base/link.json ]; then "
    <> basebackup " --incremental=/dump/base/backup_manifest"
    <> " || { echo 'incremental base backup refused; taking a full' >&2; rm -rf /dump/pg /dump/base/backup_manifest /dump/base/link.json; }; "
    <> "else rm -f /dump/base/backup_manifest /dump/base/link.json; fi; "
    <> "if [ ! -s /dump/base/link.json ]; then rm -rf /dump/pg; "
    <> basebackup ""
    <> "; fi; "
    <> "test \"$(ls /dump/pg | tr '\\n' ' ')\" = 'backup_manifest base.tar.gz pg_wal.tar.gz '; "
    <> "tar -C /dump/pg -cf /dump/backup."
    <> pgChainFormat
    <> " base.tar.gz pg_wal.tar.gz backup_manifest; "
    <> "cp /dump/pg/backup_manifest /dump/next_manifest; rm -rf /dump/pg"
  where
    basebackup extra =
      "pg_basebackup -h "
        <> svc
        <> " -U \"$POSTGRES_USER\" --no-password -D /dump/pg -Ft -X stream --gzip --checkpoint=fast"
        <> extra

-- | Store the archive create-only and read it back, check the source again,
-- sign a version 6 receipt with this run's chain link, store and read it
-- back, and only then replace the continuation state.
chainUploadShell :: StoreBackend -> Text
chainUploadShell backend =
  "set -e; test -n \"$BACKUP_RUN_ID\"; "
    <> "case \"$BACKUP_RUN_ID\" in *[!a-f0-9-]* ) exit 1;; esac; "
    <> "DEST=\"${PREFIX}${BACKUP_RUN_ID}."
    <> pgChainFormat
    <> "\"; "
    <> storeShellPreamble backend
    <> verifyToolsShell backend
    <> "EXPECTED=$(sha256sum /dump/backup."
    <> pgChainFormat
    <> " | cut -d' ' -f1); test ${#EXPECTED} -eq 64; "
    <> versionedBucketShell backend
    <> storeCpCreateOnlyFromFile backend ("/dump/backup." <> pgChainFormat) "\"$DEST\""
    <> "; ACTUAL=$("
    <> storeCpToStdout backend "\"$DEST\""
    <> " | sha256sum | cut -d' ' -f1); test ${#ACTUAL} -eq 64; "
    <> "test \"$EXPECTED\" = \"$ACTUAL\"; "
    <> sourceProbeShell (DatabaseSource Postgres)
    <> " > /dump/source-after.json; "
    <> "test \"$(sha256sum < /dump/source.json)\" = \"$(sha256sum < /dump/source-after.json)\"; "
    <> "rm -f /dump/source-after.json; "
    <> "python3 -c '"
    <> nextStateProgram
    <> "'; "
    <> "BACKUP_RECEIPT_DEST=\"${DEST}.receipt.json\"; "
    <> "printf '{\"sha256\":\"%s\",\"jobUid\":\"%s\",\"object\":\"%s\",\"source\":%s,\"backup\":%s,\"recoveryPoint\":\"%s\",\"chain\":%s}\\n'"
    <> " \"$EXPECTED\" \"$BACKUP_RUN_ID\" \"$DEST\" \"$(cat /dump/source.json)\" \"$BACKUP_RECEIPT_METADATA\" \"$(cat /dump/recovery-point)\" \"$(cat /dump/chain.json)\""
    <> " > /dump/backup.payload.json; "
    <> signPayloadShell
    <> "; printf '{\"version\":6,\"payload\":%s,\"hmacSha256\":\"%s\"}\\n' \"$(cat /dump/backup.payload.json)\" \"$RECEIPT_SIGNATURE\""
    <> " > /dump/backup.receipt.json; "
    <> receiptStoreShell backend
    <> "; "
    <> storeCpFromStdin backend "\"$CHAIN_STATE\""
    <> " < /dump/state.tgz"
    <> "; rm -f /dump/backup."
    <> pgChainFormat
    <> " /dump/backup.payload.json /dump/backup.receipt.json /dump/backup.receipt.readback.json /dump/chain.json /dump/state.tgz /dump/next_manifest"

-- | This run's chain link and the state the next run builds on: the link of
-- a verified base, or this run as a full, and its manifest.
nextStateProgram :: Text
nextStateProgram =
  T.intercalate
    "\n"
    [ "import hashlib,io,json,os,tarfile"
    , "run=os.environ[\"BACKUP_RUN_ID\"]"
    , "linked=os.path.exists(\"/dump/base/link.json\")"
    , "link=json.load(open(\"/dump/base/link.json\")) if linked else {\"full\":run,\"base\":None,\"baseReceipt\":None,\"fullRecoveryPoint\":open(\"/dump/recovery-point\").read().strip()}"
    , "head=json.dumps({\"run\":run,\"full\":link[\"full\"],\"fullRecoveryPoint\":link[\"fullRecoveryPoint\"]},sort_keys=True,separators=(\",\",\":\")).encode(\"utf-8\")"
    , "manifest=open(\"/dump/next_manifest\",\"rb\").read()"
    , "buffer=io.BytesIO()"
    , "archive=tarfile.open(fileobj=buffer,mode=\"w:gz\")"
    , "for name,data in ((\"head.json\",head),(\"backup_manifest\",manifest)):"
    , "    info=tarfile.TarInfo(name)"
    , "    info.size=len(data)"
    , "    archive.addfile(info,io.BytesIO(data))"
    , "archive.close()"
    , "state=buffer.getvalue()"
    , "open(\"/dump/state.tgz\",\"wb\").write(state)"
    , "chain={\"full\":link[\"full\"],\"base\":link[\"base\"],\"baseReceipt\":link[\"baseReceipt\"],\"state\":hashlib.sha256(state).hexdigest()}"
    , "open(\"/dump/chain.json\",\"w\").write(json.dumps(chain,sort_keys=True,separators=(\",\",\":\")))"
    ]
