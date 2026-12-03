-- | The first stage of a restore from a PostgreSQL chain point (EP-289 M4).
-- Every link of the chain is downloaded at its accepted version and checked
-- against its accepted digests; the server's own image then unpacks each
-- link, combines them oldest first with @pg_combinebackup@, starts the
-- combined copy as a private server on a Unix socket, and dumps the
-- database into @/dump/backup.sql@. The load that follows is the one a
-- logical point uses.
--
-- The unpacked links and the combined copy live on a generic ephemeral
-- volume of the @local-path@ class, three times the server's declared
-- size, so they sit on the node's data disk and go with the Pod.
module Nagare.Database.ChainRestore
  ( ChainRestoreLink (..)
  , renderChainRestoreJob
  , renderRebuildChainRestoreJob
  , renderClickHouseChainRestoreJob
  , renderRebuildClickHouseChainRestoreJob
  , renderAppDatabaseClickHouseChainRestoreJob
  , renderAppDatabaseChainRestoreJob
  , appDatabaseChainDump
  , chainDownloadShell
  , chainDownloadShellFor
  , chainCombineShell
  , chainScratchSize
  )
where

import Data.Aeson (Value, object, toJSON, (.=))
import Data.ByteString (ByteString)
import Data.Char (isDigit)
import Data.Generics.Labels ()
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Nagare.Cluster.GcsJob
  ( MinioRef (..)
  , StoreBackend (..)
  , storeEnv
  , storeImage
  , storeShellPreamble
  )
import Nagare.Database.AppDatabase.Sql (renderRoleFile)
import Nagare.Database.Backup.ClickHouseChain (chChainFormat)
import Nagare.Database.Backup.PostgresChain (pgChainFormat)
import Nagare.Database.Restore
  ( ClickHouseSource (..)
  , RestoreJobInputs (..)
  , appDatabaseRestoreContainer
  , dumpMount
  , rebuildRestoreContainer
  , rebuildRestoreContainerFrom
  , renderJobWithStages
  , restoreContainer
  , restoreContainerFrom
  , restoreEnv
  )
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Types (mkQuantity, quantityText)

-- | One accepted run of the chain, as the Job pins it.
data ChainRestoreLink = ChainRestoreLink
  { run :: !Text
  , objectUrl :: !Text
  , objectVersion :: !Text
  , objectSha256 :: !Text
  , receiptUrl :: !Text
  , receiptVersion :: !Text
  , receiptSha256 :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | The restore Job of a chain point: download, combine, then the verified
-- load into the scratch database. @links@ run oldest first.
renderChainRestoreJob :: RestoreJobInputs -> Text -> [ChainRestoreLink] -> ByteString
renderChainRestoreJob i = chainJobWith serverDump (restoreContainer i) i

-- | The rebuild restore Job of a chain point (EP-183 M4's load, into the
-- empty rebuilt database), with the same download and combine stages.
renderRebuildChainRestoreJob :: RestoreJobInputs -> Text -> [ChainRestoreLink] -> ByteString
renderRebuildChainRestoreJob i = chainJobWith serverDump (rebuildRestoreContainer i) i

-- | An app database's restore Job from its server's PostgreSQL chain point
-- (EP-290): the server's download and combine stages with @dump@ (from
-- 'appDatabaseChainDump') in place of the server's own, then the app
-- database's unchanged loader @shell@.
renderAppDatabaseChainRestoreJob :: RestoreJobInputs -> Text -> Text -> Text -> [ChainRestoreLink] -> ByteString
renderAppDatabaseChainRestoreJob i shell dump = chainJobWith dump (appDatabaseRestoreContainer i shell) i

-- | What an app database's chain restore dumps from the private copy of its
-- server: what the app database's own run holds, in @/dump/backup.sql@ where
-- its loader reads it. That is the database's custom-format dump, keeping
-- owners and grants, or for an app-owned database (@owner@) the tar of that
-- dump and its role file, read here as the administrator, where the app's
-- roles and their verifiers are. A point taken before the database existed
-- refuses with both names.
appDatabaseChainDump :: Text -> Text -> Maybe Text -> Text
appDatabaseChainDump point database owner =
  "test \"$(gosu postgres psql -X -tA -h /scratch/run -U \"$POSTGRES_USER\" -d postgres -c \"SELECT count(*) FROM pg_database WHERE datname = '"
    <> database
    <> "'\")\" = 1 || { echo \"the recovery point "
    <> point
    <> " does not hold database "
    <> database
    <> "; it was taken before the app database was created\" >&2; exit 5; }; "
    <> case owner of
      Nothing -> dumpTo "/dump/backup.sql"
      Just owner' ->
        "rm -rf /scratch/app; mkdir -p /scratch/app; "
          <> dumpTo "/scratch/app/backup.dump"
          <> "gosu postgres psql -X -q -A -t -v ON_ERROR_STOP=1 -h /scratch/run -U \"$POSTGRES_USER\" -d postgres > /scratch/app/roles.json <<'SQL'\n"
          <> renderRoleFile owner' database
          <> "SQL\ntest -s /scratch/app/roles.json; tar -C /scratch/app -cf /dump/backup.sql backup.dump roles.json; rm -rf /scratch/app; "
  where
    dumpTo target = "gosu postgres pg_dump -Fc -h /scratch/run -U \"$POSTGRES_USER\" -d " <> database <> " > " <> target <> "; "

-- | The server's own dump of its initial database, which a logical point's
-- load restores.
serverDump :: Text
serverDump = "gosu postgres pg_dump --no-owner --no-privileges -h /scratch/run -U \"$POSTGRES_USER\" -d \"$POSTGRES_DB\" > /dump/backup.sql; "

-- | The restore Job of a ClickHouse chain point (EP-291): download the full
-- and the point, then the scratch load extracts both beside the server and
-- restores the point with the full as its base.
renderClickHouseChainRestoreJob :: RestoreJobInputs -> [ChainRestoreLink] -> ByteString
renderClickHouseChainRestoreJob i links = clickHouseChainJob (restoreContainerFrom (clickHouseChainSource links) i) i links

-- | The rebuild restore Job of a ClickHouse chain point, with the rebuilt
-- server's own refusals.
renderRebuildClickHouseChainRestoreJob :: RestoreJobInputs -> [ChainRestoreLink] -> ByteString
renderRebuildClickHouseChainRestoreJob i links = clickHouseChainJob (rebuildRestoreContainerFrom (clickHouseChainSource links) i) i links

-- | An app database's restore Job from a ClickHouse chain point, with a
-- loader shell built for 'clickHouseChainSource'.
renderAppDatabaseClickHouseChainRestoreJob :: RestoreJobInputs -> Text -> [ChainRestoreLink] -> ByteString
renderAppDatabaseClickHouseChainRestoreJob i shell = clickHouseChainJob (appDatabaseRestoreContainer i shell) i

-- | What a ClickHouse loader restores a chain point from: its full and the
-- point, the oldest and the newest link.
clickHouseChainSource :: [ChainRestoreLink] -> ClickHouseSource
clickHouseChainSource links = case (listToMaybe links, listToMaybe (reverse links)) of
  (Just full, Just point) -> ClickHouseChain (full ^. #run) (point ^. #run)
  _ -> ClickHouseChain "" ""

clickHouseChainJob :: Value -> RestoreJobInputs -> [ChainRestoreLink] -> ByteString
clickHouseChainJob loader i links =
  renderJobWithStages True [downloadStage chChainFormat i links] [] loader i

-- | Download every link at its pinned version into @/dump/chain@.
downloadStage :: Text -> RestoreJobInputs -> [ChainRestoreLink] -> Value
downloadStage format i links =
  object
    [ "name" .= ("download" :: Text)
    , "image" .= storeImage backend
    , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
    , "args" .= toJSON [chainDownloadShellFor format backend (length links)]
    , "env" .= toJSON (concat (zipWith (linkEnv backend) [0 ..] links) <> storeEnv backend)
    , "volumeMounts" .= toJSON [dumpMount]
    ]
  where
    backend = i ^. #backend

chainJobWith :: Text -> Value -> RestoreJobInputs -> Text -> [ChainRestoreLink] -> ByteString
chainJobWith dump loader i scratchSize links =
  renderJobWithStages
    False
    [downloadContainer, combineContainer]
    [ object
        [ "name" .= ("scratch" :: Text)
        , "ephemeral"
            .= object
              [ "volumeClaimTemplate"
                  .= object
                    [ "spec"
                        .= object
                          [ "accessModes" .= toJSON ["ReadWriteOnce" :: Text]
                          , "storageClassName" .= ("local-path" :: Text)
                          , "resources" .= object ["requests" .= object ["storage" .= scratchSize]]
                          ]
                    ]
              ]
        ]
    ]
    loader
    i
  where
    downloadContainer = downloadStage pgChainFormat i links
    combineContainer =
      object
        [ "name" .= ("combine" :: Text)
        , "image" .= (i ^. #clientImage)
        , "command" .= toJSON ["/bin/sh" :: Text, "-c"]
        , "args" .= toJSON [chainCombineShellWith dump (length links)]
        , "env" .= toJSON (restoreEnv (i ^. #engine) (i ^. #secretName))
        , "volumeMounts"
            .= toJSON
              [ dumpMount
              , object ["name" .= ("scratch" :: Text), "mountPath" .= ("/scratch" :: Text)]
              ]
        ]

-- | The env one link's download reads, named by its position.
linkEnv :: StoreBackend -> Int -> ChainRestoreLink -> [Value]
linkEnv backend index link =
  [ env "OBJECT_VERSION" (link ^. #objectVersion)
  , env "RECEIPT_VERSION" (link ^. #receiptVersion)
  , env "OBJECT_SHA256" (link ^. #objectSha256)
  , env "RECEIPT_SHA256" (link ^. #receiptSha256)
  ]
    <> case backend of
      GcsBackend {} ->
        [env "OBJECT" (link ^. #objectUrl), env "RECEIPT" (link ^. #receiptUrl)]
      MinioBackend ref ->
        let prefix = "s3://" <> ref ^. #bucket <> "/"
            key url = fromMaybe "" (T.stripPrefix prefix url)
         in [env "OBJECT_KEY" (key (link ^. #objectUrl)), env "RECEIPT_KEY" (key (link ^. #receiptUrl))]
  where
    env field value = object ["name" .= ("LINK_" <> T.pack (show index) <> "_" <> field), "value" .= value]

-- | Download every link's receipt and archive at its pinned version into
-- @/dump/chain@ and compare both digests.
chainDownloadShell :: StoreBackend -> Int -> Text
chainDownloadShell = chainDownloadShellFor pgChainFormat

-- | 'chainDownloadShell' for the archives of a chain format.
chainDownloadShellFor :: Text -> StoreBackend -> Int -> Text
chainDownloadShellFor format backend count =
  "set -e; "
    <> storeShellPreamble backend
    <> hashTools
    <> "mkdir -p /dump/chain; "
    <> T.concat (map fetch [0 .. count - 1])
    <> "echo \"downloaded "
    <> T.pack (show count)
    <> " links\""
  where
    fetch index =
      let n = T.pack (show index)
          var field = "\"$LINK_" <> n <> "_" <> field <> "\""
          receipt = "/dump/chain/" <> n <> ".receipt.json"
          archive = "/dump/chain/" <> n <> "." <> format
       in ( case backend of
              GcsBackend {} ->
                "gcloud storage cp --do-not-decompress \"$LINK_"
                  <> n
                  <> "_RECEIPT#$LINK_"
                  <> n
                  <> "_RECEIPT_VERSION\" "
                  <> receipt
                  <> "; gcloud storage cp --do-not-decompress \"$LINK_"
                  <> n
                  <> "_OBJECT#$LINK_"
                  <> n
                  <> "_OBJECT_VERSION\" "
                  <> archive
                  <> "; "
              MinioBackend ref ->
                let get key version target response =
                      "aws s3api get-object --bucket "
                        <> ref ^. #bucket
                        <> " --key "
                        <> var key
                        <> " --version-id "
                        <> var version
                        <> " --endpoint-url "
                        <> ref ^. #endpoint
                        <> " "
                        <> target
                        <> " > "
                        <> response
                        <> "; "
                 in get "RECEIPT_KEY" "RECEIPT_VERSION" receipt "/dump/chain/receipt-response.json"
                      <> "test \"$(python3 -c 'import json; print(json.load(open(\"/dump/chain/receipt-response.json\")).get(\"VersionId\"))')\" = "
                      <> var "RECEIPT_VERSION"
                      <> "; "
                      <> get "OBJECT_KEY" "OBJECT_VERSION" archive "/dump/chain/object-response.json"
                      <> "test \"$(python3 -c 'import json; print(json.load(open(\"/dump/chain/object-response.json\")).get(\"VersionId\"))')\" = "
                      <> var "OBJECT_VERSION"
                      <> "; rm -f /dump/chain/receipt-response.json /dump/chain/object-response.json; "
          )
            <> "test \"$(sha256sum "
            <> receipt
            <> " | cut -d' ' -f1)\" = "
            <> var "RECEIPT_SHA256"
            <> "; test \"$(sha256sum "
            <> archive
            <> " | cut -d' ' -f1)\" = "
            <> var "OBJECT_SHA256"
            <> "; "
    hashTools = case backend of
      GcsBackend {} -> "command -v sha256sum >/dev/null 2>&1; "
      MinioBackend {} ->
        "command -v sha256sum >/dev/null 2>&1 || dnf install -y -q coreutils >/dev/null 2>&1; "
          <> "command -v sha256sum >/dev/null 2>&1; "

-- | Unpack each link into a backup directory, combine them, start the
-- result privately and dump the database. A chain of one is the full
-- itself. The server starts with no WAL archive: recovery replays the WAL
-- the last backup streamed, then the server accepts socket connections.
chainCombineShell :: Int -> Text
chainCombineShell = chainCombineShellWith serverDump

-- | 'chainCombineShell' with another dump step, run while the private server
-- is up.
chainCombineShellWith :: Text -> Int -> Text
chainCombineShellWith dump count =
  "set -e; rm -rf /scratch/links /scratch/combined /scratch/run; mkdir -p /scratch/links /scratch/run; "
    <> T.concat (map unpack [0 .. count - 1])
    <> ( if count == 1
           then "mv /scratch/links/0 /scratch/combined; "
           else "pg_combinebackup -o /scratch/combined " <> T.unwords ["/scratch/links/" <> T.pack (show index) | index <- [0 .. count - 1]] <> "; "
       )
    <> "rm -rf /scratch/links; rm -f /scratch/combined/postmaster.pid; "
    <> "printf 'local all all trust\\n' > /scratch/hba.conf; "
    <> "chown -R postgres:postgres /scratch/combined /scratch/run /scratch/hba.conf; chmod 700 /scratch/combined; "
    <> "gosu postgres pg_ctl -D /scratch/combined -w -t 86400 -l /scratch/run/server.log "
    <> "-o \"-c listen_addresses='' -c unix_socket_directories=/scratch/run -c hba_file=/scratch/hba.conf -c archive_mode=off -c summarize_wal=off\" start "
    <> "|| { cat /scratch/run/server.log >&2; exit 1; }; "
    <> dump
    <> "gosu postgres pg_ctl -D /scratch/combined -m fast -w stop; "
    <> "rm -rf /scratch/combined /scratch/run /scratch/hba.conf; echo \"combined "
    <> T.pack (show count)
    <> " links\""
  where
    unpack index =
      let n = T.pack (show index)
          target = "/scratch/links/" <> n
       in "mkdir -p "
            <> target
            <> "/pg_wal; tar -C /scratch/links -xf /dump/chain/"
            <> n
            <> ".pgchain.tar base.tar.gz pg_wal.tar.gz backup_manifest; "
            <> "tar -C "
            <> target
            <> " -xzf /scratch/links/base.tar.gz; tar -C "
            <> target
            <> "/pg_wal -xzf /scratch/links/pg_wal.tar.gz; mv /scratch/links/backup_manifest "
            <> target
            <> "/backup_manifest; rm -f /scratch/links/base.tar.gz /scratch/links/pg_wal.tar.gz /dump/chain/"
            <> n
            <> ".pgchain.tar; "

-- | Three times the server's declared volume size, for the unpacked links
-- and the combined copy. Only a whole number with a suffix is accepted.
chainScratchSize :: Text -> Either Text Text
chainScratchSize size =
  let (digits, suffix) = T.span isDigit size
   in case reads (T.unpack digits) :: [(Integer, String)] of
        [(number, "")]
          | number > 0
          , suffix `elem` ["", "k", "M", "G", "T", "Ki", "Mi", "Gi", "Ti"] ->
              quantityText <$> mkQuantity (T.pack (show (3 * number)) <> suffix)
        _ -> Left ("the server's declared size " <> size <> " is not a whole quantity")
