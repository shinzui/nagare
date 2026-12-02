-- | EP-291 M2: the ClickHouse chain producer. The rendered CronJob's own
-- container scripts run in order against a directory standing in for the
-- bucket, one standing in for the server's data volume, and a fake
-- @clickhouse-client@ that writes directory backups there; each receipt is
-- parsed against the expectation derived from the same CronJob bytes.
module Nagare.Test.Backup.ClickHouseChain
  ( clickHouseChainTests
  )
where

import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Generics.Labels ()
import Data.List (sort)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Database.AppDatabase.Backup (AppDatabaseBackup (..))
import Nagare.Database.Backup.ClickHouseChain (chChainFormat, renderInventoryAppDatabaseClickHouseChainCronJob, renderInventoryClickHouseChainCronJob)
import Nagare.Database.Backup.Shared (BackupSource (DatabaseSource), sourceProbeShell)
import Nagare.Dsl.Database (Engine (ClickHouse))
import Nagare.Dsl.Prelude hiding ((<.>))
import Nagare.Inventory.BackupChain (ChainLink (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.BackupReceipt
  ( ScheduledBackupReceipt (..)
  , ScheduledReceiptExpectation (..)
  , parseScheduledBackupReceipt
  , scheduledAppDatabaseReceiptExpectationFromCronJob
  , scheduledReceiptExpectationFromCronJob
  )
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Canonical (canonicalValue)
import Nagare.Resource.Types (digestText)
import Nagare.Resource.Types qualified as Resource
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, removeDirectoryRecursive)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

clickHouseChainTests :: [TestTree]
clickHouseChainTests =
  [ testCase "EP-291: the ClickHouse chain schedules yield receipt expectations for chchain.tar.gz" $ do
      server <- either (assertFailure . T.unpack) pure (serverExpectation statefulUid)
      scheduledFormat server @?= chChainFormat
      scheduledObjectPrefix server @?= "gs://bucket/databases/ch-main/"
      app <- either (assertFailure . T.unpack) pure (appExpectation statefulUid)
      scheduledFormat app @?= chChainFormat
      scheduledObjectPrefix app @?= "gs://bucket/app-databases/personal/events/"
  , testCase "EP-291: a full, then increments on that full, signed as version 6; a replaced source, altered head, old full, lost index or refused increment makes a full" $
      withSystemTempDirectory "nagare-chchain" $ \directory -> do
        world <- newWorld directory
        original <- either (assertFailure . T.unpack) pure (serverExpectation statefulUid)
        replacement <- either (assertFailure . T.unpack) pure (serverExpectation replacedUid)
        let receiptOf expectation run = do
              bytes <- BS.readFile (world ^. #bucket </> "databases/ch-main" </> T.unpack run <> ".chchain.tar.gz.receipt.json")
              receipt <- either (assertFailure . T.unpack) pure (parseScheduledBackupReceipt expectation ("gs://bucket/databases/ch-main/" <> run <> ".chchain.tar.gz.receipt.json") signingKey bytes)
              pure (receipt, contentDigest bytes)
            linkIs expectation run expected = do
              (receipt, _) <- receiptOf expectation run
              scheduledChain receipt @?= Just expected
            full run = ChainLink run Nothing Nothing Nothing
            replaced = [("NAGARE_TEST_SOURCE", sourceJson replacedUid)]
            chain = world ^. #volume </> "backups/chain/nagare-dbbackup-ch-main"
            onVolume = sort <$> listDirectory chain
        -- The first run is a full; the volume keeps only its index.
        produce world serverJob run1 []
        linkIs original run1 (full run1)
        onVolume >>= (@?= sort ["head.json", T.unpack run1])
        listDirectory (chain </> T.unpack run1) >>= (@?= [".backup"])
        archiveOf world run1 >>= (@?= [T.unpack run1 <> "/", T.unpack run1 <> "/.backup", T.unpack run1 <> "/part-" <> T.unpack run1])
        -- Each later run is an increment on that full and signs its receipt digest.
        (_, receipt1) <- receiptOf original run1
        produce world serverJob run2 []
        linkIs original run2 (ChainLink run1 (Just run1) (Just receipt1) Nothing)
        produce world serverJob run3 []
        linkIs original run3 (ChainLink run1 (Just run1) (Just receipt1) Nothing)
        onVolume >>= (@?= sort ["head.json", T.unpack run1])
        -- A replaced StatefulSet takes a full and drops the old index.
        produce world serverJob run4 replaced
        linkIs replacement run4 (full run4)
        onVolume >>= (@?= sort ["head.json", T.unpack run4])
        -- A head naming another receipt digest, a full past its interval, a
        -- lost index and a refused increment each take a full.
        BS.writeFile (chain </> "head.json") (TE.encodeUtf8 ("{\"receiptSha256\":\"" <> T.replicate 64 "0" <> "\",\"run\":\"" <> run4 <> "\"}"))
        produce world serverJob run5 replaced
        linkIs replacement run5 (full run5)
        produce world serverJob run6 (replaced <> [("CHAIN_FULL_INTERVAL", "0")])
        linkIs replacement run6 (full run6)
        removeDirectoryRecursive (chain </> T.unpack run6)
        produce world serverJob run7 replaced
        linkIs replacement run7 (full run7)
        produce world serverJob run8 (replaced <> [("NAGARE_TEST_REFUSE", "1")])
        linkIs replacement run8 (full run8)
        takenAs world
          >>= ( @?=
                  [ "DATABASE default full"
                  , "DATABASE default incremental on " <> run1
                  , "DATABASE default incremental on " <> run1
                  , "DATABASE default full"
                  , "DATABASE default full"
                  , "DATABASE default full"
                  , "DATABASE default full"
                  , "DATABASE default refused on " <> run7
                  , "DATABASE default full"
                  ]
              )
        onVolume >>= (@?= sort ["head.json", T.unpack run8])
  , testCase "EP-291: an app database's runs are fulls of all its databases, signed as app-database receipts" $
      withSystemTempDirectory "nagare-chchain-app" $ \directory -> do
        world <- newWorld directory
        expectation <- either (assertFailure . T.unpack) pure (appExpectation statefulUid)
        produce world appJob run1 []
        produce world appJob run2 []
        bytes <- BS.readFile (world ^. #bucket </> "app-databases/personal/events" </> T.unpack run1 <> ".chchain.tar.gz.receipt.json")
        _ <- either (assertFailure . T.unpack) pure (parseScheduledBackupReceipt expectation ("gs://bucket/app-databases/personal/events/" <> run1 <> ".chchain.tar.gz.receipt.json") signingKey bytes)
        second <- BS.readFile (world ^. #bucket </> "app-databases/personal/events" </> T.unpack run2 <> ".chchain.tar.gz.receipt.json")
        receipt <- either (assertFailure . T.unpack) pure (parseScheduledBackupReceipt expectation ("gs://bucket/app-databases/personal/events/" <> run2 <> ".chchain.tar.gz.receipt.json") signingKey second)
        -- Its migration user cannot read a base (ADR 30), so it never tries an increment.
        scheduledChain receipt @?= Just (ChainLink run2 Nothing Nothing Nothing)
        takenAs world >>= (@?= ["DATABASE events, DATABASE events_raw full", "DATABASE events, DATABASE events_raw full"])
        sort <$> listDirectory (world ^. #volume </> "backups/chain/nagare-appdb-events") >>= (@?= sort ["head.json", T.unpack run2])
  , testCase "EP-291: an archive that does not read back stores no receipt and keeps the head" $
      withSystemTempDirectory "nagare-chchain-corrupt" $ \directory -> do
        world <- newWorld directory
        produce world serverJob run1 []
        let headPath = world ^. #volume </> "backups/chain/nagare-dbbackup-ch-main/head.json"
        before <- BS.readFile headPath
        code <- produceWith world serverJob run2 [("NAGARE_TEST_CORRUPT", "1")]
        assertBool "a corrupted read-back completed the run" (code /= ExitSuccess)
        stored <- doesFileExist (world ^. #bucket </> "databases/ch-main" </> T.unpack run2 <> ".chchain.tar.gz.receipt.json")
        assertBool "a receipt was stored" (not stored)
        after <- BS.readFile headPath
        after @?= before
        assertBool "the full's index was removed" =<< doesDirectoryExist (world ^. #volume </> "backups/chain/nagare-dbbackup-ch-main" </> T.unpack run1)
  ]

-- | The members of a run's archive, as the upload step stored it.
archiveOf :: World -> Text -> IO [String]
archiveOf world run = do
  (_, out, _) <- readCreateProcessWithExitCode (proc "tar" ["-tzf", world ^. #root </> T.unpack run]) ""
  pure (sort (lines out))

sourceJson :: Text -> Text
sourceJson stateful = "{\"pvcUid\":\"" <> pvcUid <> "\",\"statefulSetUid\":\"" <> stateful <> "\"}"

serverJob :: BS.ByteString
serverJob = renderInventoryClickHouseChainCronJob HourlyRecoveryPoint "personal" "ch-main" "26.8" (GcsBackend "project" "bucket") 7

appJob :: BS.ByteString
appJob =
  renderInventoryAppDatabaseClickHouseChainCronJob
    HourlyRecoveryPoint
    AppDatabaseBackup
      { namespace = "personal"
      , appDatabase = "events"
      , server = "ch-main"
      , engine = ClickHouse
      , clientImage = "clickhouse/clickhouse-server:26.8"
      , databases = ["events", "events_raw"]
      , declaration = digestText (contentDigest "declaration")
      , appOwner = Nothing
      }
    (GcsBackend "project" "bucket")
    7

canonicalOf :: BS.ByteString -> Either Text BS.ByteString
canonicalOf bytes = do
  value <- first (T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
  canonicalValue value

serverExpectation :: Text -> Either Text ScheduledReceiptExpectation
serverExpectation statefulText = do
  canonical <- canonicalOf serverJob
  stateful <- Resource.mkPhysicalIdentity statefulText
  pvc <- Resource.mkPhysicalIdentity pvcUid
  scheduledReceiptExpectationFromCronJob (GcsBackend "project" "bucket") "personal" "ch-main" stateful pvc canonical

appExpectation :: Text -> Either Text ScheduledReceiptExpectation
appExpectation statefulText = do
  canonical <- canonicalOf appJob
  stateful <- Resource.mkPhysicalIdentity statefulText
  pvc <- Resource.mkPhysicalIdentity pvcUid
  scheduledAppDatabaseReceiptExpectationFromCronJob (GcsBackend "project" "bucket") "personal" "events" stateful pvc canonical

run1, run2, run3, run4, run5, run6, run7, run8 :: Text
run1 = "11111111-1111-1111-1111-111111111111"
run2 = "22222222-2222-2222-2222-222222222222"
run3 = "33333333-3333-3333-3333-333333333333"
run4 = "44444444-4444-4444-4444-444444444444"
run5 = "55555555-5555-5555-5555-555555555555"
run6 = "66666666-6666-6666-6666-666666666666"
run7 = "77777777-7777-7777-7777-777777777777"
run8 = "88888888-8888-8888-8888-888888888888"

statefulUid, pvcUid, replacedUid :: Text
statefulUid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
pvcUid = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
replacedUid = "cccccccc-cccc-cccc-cccc-cccccccccccc"

signingKey :: Text
signingKey = T.replicate 64 "a"

data World = World
  { root :: !FilePath
  , bucket :: !FilePath
  , volume :: !FilePath
  , bin :: !FilePath
  }
  deriving stock (Generic)

newWorld :: FilePath -> IO World
newWorld directory = do
  let world = World directory (directory </> "bucket") (directory </> "volume") (directory </> "bin")
  mapM_ (createDirectoryIfMissing True) [world ^. #bucket, world ^. #volume, world ^. #bin, directory </> "dump"]
  let tool name body = do
        writeFile (world ^. #bin </> name) (unlines ("#!/bin/sh" : "set -eu" : body))
        setFileMode (world ^. #bin </> name) 0o755
      object = "obj=\"$NAGARE_TEST_BUCKET/${url#gs://bucket/}\"; mkdir -p \"$(dirname \"$obj\")\""
  tool "gsutil" ["if [ \"$1\" = -o ]; then shift 2; fi", "[ \"$1\" = cp ] || exit 2", "if [ \"$2\" = - ]; then url=$3; " <> object <> "; cat > \"$obj\"; exit 0; fi", "url=$2; " <> object, "[ -f \"$obj\" ] || exit 1", "if [ \"${NAGARE_TEST_CORRUPT:-0}\" = 1 ] && [ \"${url%.chchain.tar.gz}\" != \"$url\" ]; then printf corrupt; else cat \"$obj\"; fi"]
  tool "gcloud" ["[ \"$1\" = storage ] && [ \"$2\" = cp ] && [ \"$5\" = --if-generation-match=0 ] || exit 2", "url=$4; " <> object, "[ ! -e \"$obj\" ] || exit 1", "cp \"$3\" \"$obj\""]
  -- A directory backup: the target's .backup and one data part. An
  -- increment needs its base's index and is refused on request.
  tool
    "clickhouse-client"
    [ "query=''; while [ $# -gt 0 ]; do case \"$1\" in --query) query=$2; shift;; esac; shift; done"
    , "case \"$query\" in 'SELECT 1') exit 0;; esac"
    , "targets=${query#BACKUP }; targets=${targets%% TO File*}"
    , "target=${query#*TO File(\\'}; target=${target%%\\')*}"
    , "base=''; case \"$query\" in *base_backup*) base=${query#*base_backup = File(\\'}; base=${base%%\\')*};; esac"
    , "backups=\"$NAGARE_TEST_VOLUME/backups\""
    , "if [ -n \"$base\" ]; then test -s \"$backups/$base/.backup\"; name=$(basename \"$base\"); if [ \"${NAGARE_TEST_REFUSE:-0}\" = 1 ]; then echo \"$targets refused on $name\" >> \"$NAGARE_TEST_LOG\"; exit 1; fi; echo \"$targets incremental on $name\" >> \"$NAGARE_TEST_LOG\"; else echo \"$targets full\" >> \"$NAGARE_TEST_LOG\"; fi"
    , "test ! -e \"$backups/$target\"; mkdir -p \"$backups/$target\"; printf 'index-%s' \"$NAGARE_TEST_RUN\" > \"$backups/$target/.backup\"; printf data > \"$backups/$target/part-$NAGARE_TEST_RUN\""
    ]
  pure world

-- | How each run took its backup, in order.
takenAs :: World -> IO [Text]
takenAs world = T.lines . TE.decodeUtf8 <$> BS.readFile (world ^. #root </> "backup.log")

produce :: World -> BS.ByteString -> Text -> [(String, Text)] -> IO ()
produce world job run overrides = do
  code <- produceWith world job run overrides
  when (code /= ExitSuccess) $ do
    err <- readFile (world ^. #root </> "last-error")
    assertFailure ("run " <> T.unpack run <> " failed: " <> err)

-- | Run the CronJob's source, dump and upload containers in order, as one
-- Job of this run id; stop at the first that fails. The archive of each run
-- is kept beside the bucket, named by its run id, for inspection.
produceWith :: World -> BS.ByteString -> Text -> [(String, Text)] -> IO ExitCode
produceWith world job run overrides = do
  parent <- getEnvironment
  let containers = either (error . T.unpack) id (jobContainers job)
      fixed =
        [ ("BACKUP_RUN_ID", run)
        , ("BACKUP_SIGNING_KEY", signingKey)
        , ("CLICKHOUSE_USER", "default")
        , ("CLICKHOUSE_PASSWORD", "secret")
        , ("BACKUP_TERMINATION_LOG_PATH", T.pack (world ^. #root </> "termination"))
        , ("NAGARE_TEST_BUCKET", T.pack (world ^. #bucket))
        , ("NAGARE_TEST_VOLUME", T.pack (world ^. #volume))
        , ("NAGARE_TEST_LOG", T.pack (world ^. #root </> "backup.log"))
        , ("NAGARE_TEST_RUN", run)
        , ("NAGARE_TEST_SOURCE", sourceJson statefulUid)
        , ("PATH", T.pack (world ^. #bin) <> ":" <> maybe "" T.pack (lookup "PATH" parent))
        ]
      keepArchive = "cp " <> T.pack (world ^. #root </> "dump/backup.chchain.tar.gz") <> " " <> T.pack (world ^. #root) <> "/" <> run <> "; "
      step [] = pure ExitSuccess
      step ((name, script, plain) : rest) = do
        let chosen = [(T.unpack k, v) | (k, v) <- plain] <> fixed
            env = [(k, T.unpack v) | (k, v) <- chosen, k `notElem` map fst overrides] <> [(k, T.unpack v) | (k, v) <- overrides]
            localised =
              T.replace (sourceProbeShell (DatabaseSource ClickHouse)) "printf '%s' \"$NAGARE_TEST_SOURCE\"" $
                T.replace "/source-data" (T.pack (world ^. #volume)) $
                  T.replace "/dump" (T.pack (world ^. #root </> "dump")) script
            local = if name == "upload" then keepArchive <> localised else localised
        (code, _, err) <- readCreateProcessWithExitCode ((proc "/bin/sh" ["-c", T.unpack local]) {env = Just (env <> [(k, v) | (k, v) <- parent, k `notElem` map fst env])}) ""
        case code of
          ExitSuccess -> step rest
          failure -> failure <$ writeFile (world ^. #root </> "last-error") err
  step containers

-- | Each container's name, script and plain env, in the order the Job runs them.
jobContainers :: BS.ByteString -> Either Text [(Text, Text, [(Text, Text)])]
jobContainers bytes = do
  value <- first (T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
  let at path v = foldl (\acc key -> acc >>= \case Aeson.Object o -> KeyMap.lookup (Key.fromText key) o; _ -> Nothing) (Just v) path
      list = \case Just (Aeson.Array items) -> V.toList items; _ -> []
      pod = at ["spec", "jobTemplate", "spec", "template", "spec"] value
      container c = case (at ["name"] c, list (at ["args"] c), list (at ["env"] c)) of
        (Just (Aeson.String name), [Aeson.String script], env) -> Right (name, script, [(n, v) | e <- env, Just (Aeson.String n) <- [at ["name"] e], Just (Aeson.String v) <- [at ["value"] e]])
        _ -> Left "container without one script"
  traverse container (maybe [] (list . at ["initContainers"]) pod <> maybe [] (list . at ["containers"]) pod)
