-- | EP-289 M3: the PostgreSQL chain producer. The rendered CronJob's own
-- container scripts run in order against a directory standing in for the
-- bucket and a fake @pg_basebackup@, and each receipt is parsed against the
-- expectation derived from the same CronJob bytes.
module Nagare.Test.Backup.PostgresChain
  ( postgresChainTests
  )
where

import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Database.Backup (renderInventoryDbBackupCronJob)
import Nagare.Database.Backup.ClickHouseChain (chChainFormat, renderInventoryClickHouseChainCronJob)
import Nagare.Database.Backup.PostgresChain (chainStateKey, pgChainFormat, renderInventoryPostgresChainCronJob)
import Nagare.Database.Backup.Shared (BackupSource (DatabaseSource), sourceProbeShell)
import Nagare.Dsl.Database (Engine (..), defaultEngineVersion, engineVersionText)
import Nagare.Dsl.Prelude hiding ((<.>))
import Nagare.Inventory.BackupChain (ChainLink (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.BackupReceipt
  ( ScheduledBackupReceipt (..)
  , ScheduledReceiptExpectation (..)
  , parseScheduledBackupReceipt
  , scheduledReceiptExpectationFromCronJob
  )
import Nagare.Inventory.DataService (compileBackupPruneRemovalScope)
import Nagare.Inventory.Database (DatabaseBackupTarget (..), ScheduledProducer (..), renderScheduledProducer, scheduledProducer)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Resource.Canonical (canonicalValue)
import Nagare.Resource.Inventory (Declaration (Managed), ManagedResource, ScopeDeclaration, mkScopeDeclaration, scopeBundles, scopeId)
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Types (ProviderAddress (Kubernetes))
import Nagare.Resource.Types qualified as Resource
import Nagare.Test.Model.Fixtures (clickHouseMember, clickHouseNative, clickHouseScope, cronId, databaseBackend, databaseNative, databaseScope)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

postgresChainTests :: [TestTree]
postgresChainTests =
  [ testCase "EP-289, EP-291: PostgreSQL 17 and later and ClickHouse get chain producers; every other server keeps logical dumps" $ do
      map (scheduledProducer Postgres) ["16", "17", "18", "18-alpine"] @?= [LogicalProducer, PostgresChainProducer, PostgresChainProducer, PostgresChainProducer]
      map (uncurry scheduledProducer) [(Redis, "8"), (ClickHouse, "26.8")] @?= [LogicalProducer, ClickHouseChainProducer]
      renderScheduledProducer HourlyRecoveryPoint "personal" "ch" ClickHouse "26.8" backend 7
        @?= renderInventoryClickHouseChainCronJob HourlyRecoveryPoint "personal" "ch" "26.8" backend 7
      renderScheduledProducer HourlyRecoveryPoint "personal" "pg-main" Postgres "18" backend 7
        @?= renderInventoryPostgresChainCronJob HourlyRecoveryPoint "personal" "pg-main" "18" backend 7
      renderScheduledProducer HourlyRecoveryPoint "personal" "pg-main" Postgres "16" backend 7
        @?= renderInventoryDbBackupCronJob HourlyRecoveryPoint "personal" "pg-main" Postgres "16" backend 7
  , testCase "EP-289: a PostgreSQL 17+ server's accepted logical schedule is replaced by its chain schedule alone" $
      replacesLogical "pg" Postgres "18" pgChainFormat databaseScope databaseNative cronId
  , testCase "EP-291: a ClickHouse server's accepted logical schedule is replaced by its chain schedule alone" $
      replacesLogical "ch" ClickHouse (engineVersionText (defaultEngineVersion ClickHouse)) chChainFormat clickHouseScope clickHouseNative (clickHouseMember "cronjob" "nagare-dbbackup-ch")
  , testCase "EP-289: the chain schedule yields a receipt expectation for pgchain.tar" $ do
      expectation <- either (assertFailure . T.unpack) pure (expectationFor statefulUid)
      scheduledFormat expectation @?= pgChainFormat
      scheduledObjectPrefix expectation @?= "gs://bucket/databases/pg-main/"
      scheduledKeep expectation @?= 7
  , testCase "EP-289: a full, then increments on it, signed as version 6; a replaced source, altered state, old full or refused increment makes a full" $
      withSystemTempDirectory "nagare-pgchain" $ \directory -> do
        world <- newWorld directory
        original <- either (assertFailure . T.unpack) pure (expectationFor statefulUid)
        replacement <- either (assertFailure . T.unpack) pure (expectationFor replacedUid)
        let receiptOf expectation run = do
              bytes <- BS.readFile (world ^. #bucket </> "databases/pg-main" </> T.unpack run <> ".pgchain.tar.receipt.json")
              receipt <- either (assertFailure . T.unpack) pure (parseScheduledBackupReceipt expectation ("gs://bucket/databases/pg-main/" <> run <> ".pgchain.tar.receipt.json") signingKey bytes)
              pure (receipt, contentDigest bytes)
            linkIs expectation run expected = do
              (receipt, _) <- receiptOf expectation run
              fmap (#state .~ Nothing) (scheduledChain receipt) @?= Just expected
            full run = ChainLink run Nothing Nothing Nothing
            replaced = [("NAGARE_TEST_SOURCE", sourceJson replacedUid)]
            statePath = world ^. #bucket </> T.unpack (chainStateKey "personal" "pg-main")
        -- The first run has no state: a full that names itself.
        produce world run1 []
        linkIs original run1 (full run1)
        assertBool "the state object was written" =<< doesFileExist statePath
        -- The next builds on the first's manifest and signs its receipt digest.
        produce world run2 []
        (_, receipt1) <- receiptOf original run1
        linkIs original run2 (ChainLink run1 (Just run1) (Just receipt1) Nothing)
        (_, receipt2) <- receiptOf original run2
        produce world run3 []
        linkIs original run3 (ChainLink run1 (Just run2) (Just receipt2) Nothing)
        -- A replaced StatefulSet takes a full; from then on the same source
        -- builds on it unless the state object is altered, the full is past
        -- its interval, or the server refuses the increment.
        produce world run4 replaced
        linkIs replacement run4 (full run4)
        BS.appendFile statePath "x"
        produce world run5 replaced
        linkIs replacement run5 (full run5)
        produce world run6 (replaced <> [("CHAIN_FULL_INTERVAL", "0")])
        linkIs replacement run6 (full run6)
        produce world run7 (replaced <> [("NAGARE_TEST_REFUSE", "1")])
        linkIs replacement run7 (full run7)
        takenAs world
          >>= ( @?=
                  [ "full"
                  , "incremental on manifest-" <> run1
                  , "incremental on manifest-" <> run2
                  , "full"
                  , "full"
                  , "full"
                  , "refused on manifest-" <> run6
                  , "full"
                  ]
              )
        -- The last receipt signs the digest of the state that follows it.
        (latest, _) <- receiptOf replacement run7
        stateBytes <- BS.readFile statePath
        (scheduledChain latest >>= (^. #state)) @?= Just (contentDigest stateBytes)
  , testCase "EP-289: an archive that does not read back stores no receipt and keeps the state" $
      withSystemTempDirectory "nagare-pgchain-corrupt" $ \directory -> do
        world <- newWorld directory
        produce world run1 []
        let statePath = world ^. #bucket </> T.unpack (chainStateKey "personal" "pg-main")
        before <- BS.readFile statePath
        code <- produceWith world run2 [("NAGARE_TEST_CORRUPT", "1")]
        assertBool "a corrupted read-back completed the run" (code /= ExitSuccess)
        stored <- doesFileExist (world ^. #bucket </> "databases/pg-main" </> T.unpack run2 <> ".pgchain.tar.receipt.json")
        assertBool "a receipt was stored" (not stored)
        after <- BS.readFile statePath
        after @?= before
  ]

sourceJson :: Text -> Text
sourceJson stateful = "{\"pvcUid\":\"" <> pvcUid <> "\",\"statefulSetUid\":\"" <> stateful <> "\"}"

backend :: StoreBackend
backend = GcsBackend "project" "bucket"

cronJob :: BS.ByteString
cronJob = renderInventoryPostgresChainCronJob HourlyRecoveryPoint "personal" "pg-main" "18" (GcsBackend "project" "bucket") 7

-- | A server whose accepted schedule is the logical dump: the prune-removal
-- review replaces it with the chain schedule and changes nothing else.
replacesLogical :: Text -> Engine -> Text -> Text -> ScopeDeclaration -> Map.Map Resource.ResourceId (ManagedResource, BS.ByteString) -> Resource.ResourceId -> Assertion
replacesLogical name engine version chainFormat scope native schedule = do
  let target = DatabaseBackupTarget databaseBackend HourlyRecoveryPoint
      (cron, chainBytes) = native Map.! schedule
      logicalValue = either (error . show) id (Yaml.decodeEither' (renderInventoryDbBackupCronJob HourlyRecoveryPoint "personal" name engine version databaseBackend 7) :: Either Yaml.ParseException Aeson.Value)
      cluster = case cron ^. #address of
        Kubernetes clusterId _ _ _ _ -> clusterId
        _ -> error "the schedule has a Kubernetes address"
      (bound, logicalBytes) =
        either (error . show) id $
          bindKubernetesObject
            KubernetesInput
              { resourceId = cron ^. #identity
              , ownerScope = cron ^. #owner
              , clusterId = cluster
              , inputObject = logicalValue
              , objectDigest = contentDigest (either (error . T.unpack) id (canonicalValue logicalValue))
              , lifecyclePolicy = cron ^. #lifecycle
              , inputDataPolicy = cron ^. #dataPolicy
              , inputSensitivity = cron ^. #sensitivity
              , sourceLocation = cron ^. #source
              }
      logical = bound & #dependencies .~ (cron ^. #dependencies)
      swap bundle = bundle & #declarations %~ map (\case Managed member | member ^. #identity == cron ^. #identity -> Managed logical; other -> other)
      acceptedScope = either (error . show) id (mkScopeDeclaration (scopeId scope) (map swap (scopeBundles scope)))
      acceptedNative = Map.insert schedule (logical, logicalBytes) native
  assertBool "the fixture's server is not on the chain producer" (chainFormat `T.isInfixOf` TE.decodeUtf8 chainBytes)
  (updated, updatedNative) <- either (assertFailure . show) pure (compileBackupPruneRemovalScope name "personal" target acceptedScope acceptedNative)
  fmap snd (Map.lookup schedule updatedNative) @?= Just chainBytes
  Map.delete schedule updatedNative @?= Map.delete schedule native
  scopeBundles updated @?= scopeBundles scope

expectationFor :: Text -> Either Text ScheduledReceiptExpectation
expectationFor statefulText = do
  value <- first (T.pack . show) (Yaml.decodeEither' cronJob :: Either Yaml.ParseException Aeson.Value)
  canonical <- canonicalValue value
  stateful <- Resource.mkPhysicalIdentity statefulText
  pvc <- Resource.mkPhysicalIdentity pvcUid
  scheduledReceiptExpectationFromCronJob (GcsBackend "project" "bucket") "personal" "pg-main" stateful pvc canonical

run1, run2, run3, run4, run5, run6, run7 :: Text
run1 = "11111111-1111-1111-1111-111111111111"
run2 = "22222222-2222-2222-2222-222222222222"
run3 = "33333333-3333-3333-3333-333333333333"
run4 = "44444444-4444-4444-4444-444444444444"
run5 = "55555555-5555-5555-5555-555555555555"
run6 = "66666666-6666-6666-6666-666666666666"
run7 = "77777777-7777-7777-7777-777777777777"

statefulUid, pvcUid, replacedUid :: Text
statefulUid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
pvcUid = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
replacedUid = "cccccccc-cccc-cccc-cccc-cccccccccccc"

signingKey :: Text
signingKey = T.replicate 64 "a"

data World = World
  { root :: !FilePath
  , bucket :: !FilePath
  , bin :: !FilePath
  }
  deriving stock (Generic)

newWorld :: FilePath -> IO World
newWorld directory = do
  let world = World directory (directory </> "bucket") (directory </> "bin")
  mapM_ (createDirectoryIfMissing True) [world ^. #bucket, world ^. #bin, directory </> "dump"]
  let tool name body = do
        writeFile (world ^. #bin </> name) (unlines ("#!/bin/sh" : "set -eu" : body))
        setFileMode (world ^. #bin </> name) 0o755
      object = "obj=\"$NAGARE_TEST_BUCKET/${url#gs://bucket/}\"; mkdir -p \"$(dirname \"$obj\")\""
  tool "gsutil" ["if [ \"$1\" = -o ]; then shift 2; fi", "[ \"$1\" = cp ] || exit 2", "if [ \"$2\" = - ]; then url=$3; " <> object <> "; cat > \"$obj\"; exit 0; fi", "url=$2; " <> object, "[ -f \"$obj\" ] || exit 1", "if [ \"${NAGARE_TEST_CORRUPT:-0}\" = 1 ]; then printf corrupt; else cat \"$obj\"; fi"]
  tool "gcloud" ["[ \"$1\" = storage ] && [ \"$2\" = cp ] && [ \"$5\" = --if-generation-match=0 ] || exit 2", "url=$4; " <> object, "[ ! -e \"$obj\" ] || exit 1", "cp \"$3\" \"$obj\""]
  tool "pg_isready" ["exit 0"]
  tool
    "pg_basebackup"
    [ "dir=''; base=''"
    , "while [ $# -gt 0 ]; do case \"$1\" in -D) dir=$2; shift;; --incremental=*) base=${1#--incremental=};; esac; shift; done"
    , "if [ -n \"$base\" ] && [ \"${NAGARE_TEST_REFUSE:-0}\" = 1 ]; then echo \"refused on $(cat \"$base\")\" >> \"$NAGARE_TEST_LOG\"; exit 1; fi"
    , "if [ -n \"$base\" ]; then echo \"incremental on $(cat \"$base\")\" >> \"$NAGARE_TEST_LOG\"; else echo full >> \"$NAGARE_TEST_LOG\"; fi"
    , "mkdir -p \"$dir\"; printf base > \"$dir/base.tar.gz\"; printf wal > \"$dir/pg_wal.tar.gz\"; printf \"manifest-%s\" \"$NAGARE_TEST_RUN\" > \"$dir/backup_manifest\""
    ]
  pure world

-- | How each run took its backup, in order.
takenAs :: World -> IO [Text]
takenAs world = T.lines . TE.decodeUtf8 <$> BS.readFile (world ^. #root </> "basebackup.log")

produce :: World -> Text -> [(String, Text)] -> IO ()
produce world run overrides = do
  code <- produceWith world run overrides
  code @?= ExitSuccess

-- | Run the CronJob's source, dump and upload containers in order, as one
-- Job of this run id; stop at the first that fails.
produceWith :: World -> Text -> [(String, Text)] -> IO ExitCode
produceWith world run overrides = do
  parent <- getEnvironment
  let containers = either (error . T.unpack) id (jobContainers cronJob)
      fixed =
        [ ("BACKUP_RUN_ID", run)
        , ("BACKUP_SIGNING_KEY", signingKey)
        , ("POSTGRES_USER", "postgres")
        , ("PGPASSWORD", "secret")
        , ("POSTGRES_DB", "app")
        , ("BACKUP_TERMINATION_LOG_PATH", T.pack (world ^. #root </> "termination"))
        , ("NAGARE_TEST_BUCKET", T.pack (world ^. #bucket))
        , ("NAGARE_TEST_LOG", T.pack (world ^. #root </> "basebackup.log"))
        , ("NAGARE_TEST_RUN", run)
        , ("NAGARE_TEST_SOURCE", sourceJson statefulUid)
        , ("PATH", T.pack (world ^. #bin) <> ":" <> maybe "" T.pack (lookup "PATH" parent))
        ]
      step [] = pure ExitSuccess
      step ((script, plain) : rest) = do
        let chosen = [(T.unpack k, v) | (k, v) <- plain] <> fixed
            env = [(k, T.unpack v) | (k, v) <- chosen, k `notElem` map fst overrides] <> [(k, T.unpack v) | (k, v) <- overrides]
            local = T.replace (sourceProbeShell (DatabaseSource Postgres)) "printf '%s' \"$NAGARE_TEST_SOURCE\"" (T.replace "/dump" (T.pack (world ^. #root </> "dump")) script)
        (code, _, err) <- readCreateProcessWithExitCode ((proc "/bin/sh" ["-c", T.unpack local]) {env = Just (env <> [(k, v) | (k, v) <- parent, k `notElem` map fst env])}) ""
        case code of
          ExitSuccess -> step rest
          failure -> failure <$ writeFile (world ^. #root </> "last-error") err
  step containers

-- | Each container's script and plain env, in the order the Job runs them.
jobContainers :: BS.ByteString -> Either Text [(Text, [(Text, Text)])]
jobContainers bytes = do
  value <- first (T.pack . show) (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
  let at path v = foldl (\acc key -> acc >>= \case Aeson.Object o -> KeyMap.lookup (Key.fromText key) o; _ -> Nothing) (Just v) path
      list = \case Just (Aeson.Array items) -> V.toList items; _ -> []
      pod = at ["spec", "jobTemplate", "spec", "template", "spec"] value
      container c = case (list (at ["args"] c), list (at ["env"] c)) of
        ([Aeson.String script], env) -> Right (script, [(name, v) | e <- env, Just (Aeson.String name) <- [at ["name"] e], Just (Aeson.String v) <- [at ["value"] e]])
        _ -> Left "container without one script"
  traverse container (maybe [] (list . at ["initContainers"]) pod <> maybe [] (list . at ["containers"]) pod)
