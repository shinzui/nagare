-- | EP-289 M4: a restore from a PostgreSQL chain point. The compiler takes
-- the selected run and every base, each an accepted ingestion of the model
-- database, and pins every link; the Job's download and combine scripts run
-- here against a directory store and fake server tools. EP-290: an app
-- database on that server restores from the same points, dumping only its
-- own database.
module Nagare.Test.Backup.ChainRestore
  ( chainRestoreTests
  )
where

import Control.Monad (forM, forM_)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Foldable (toList)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Database.ChainRestore (ChainRestoreLink (..), appDatabaseChainDump, chainCombineShell, chainDownloadShell, chainScratchSize)
import Nagare.Dsl.AppDatabase (AppDatabase (..), Ownership (..), mkAppDatabaseName, mkLogicalDatabaseName, noAppDatabaseAccess)
import Nagare.Dsl.Database (Engine (Postgres), mkDatabaseName)
import Nagare.Dsl.Prelude hiding (at, (<.>))
import Nagare.Dsl.Types qualified as Dsl
import Nagare.Inventory.AppDatabase (compileStandaloneAppDatabase)
import Nagare.Inventory.AppDatabaseRestore (AppDatabaseRestoreRequest (..), EscrowedRun (EscrowedRun), RestoreRun (..), RestoreTarget (..), compileAppDatabaseRestoreScope)
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..), ScheduledReceiptExpectation (..), scheduledReceiptExpectationFromCronJob)
import Nagare.Inventory.BackupChain (ChainLink (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (HourlyRecoveryPoint))
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget))
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Lineage (RebuildProof (RebuildProof), RebuildSource (Fresh))
import Nagare.Inventory.LineageHistory (RebuildLineage (RebuildLineage))
import Nagare.Inventory.Restore (ManualRestoreRequest (..), compileManualRestoreScope)
import Nagare.Inventory.ScheduledIngest
import Nagare.Inventory.ScheduledReceipt (ScheduledReceiptEvidence (..))
import Nagare.Inventory.Store (ScopeRevision (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Test.Model.Fixtures (appCluster, cronId, databaseBackend, databaseNative, databaseScope, ok, pvcId, signingId, statefulId)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (setFileMode)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

chainRestoreTests :: [TestTree]
chainRestoreTests =
  [ testCase "EP-289: a chain point's restore pins every link, oldest first, and is ordered after each ingestion" compileChain
  , testCase "EP-289: a chain restore refuses a missing, reordered or foreign base" refuseChain
  , testCase "EP-289: the restore downloads every link at its version and refuses an altered one" downloadChain
  , testCase "EP-289: the restore combines the links oldest first and dumps the database; a chain of one is the full" combineChain
  , testCase "EP-289: the scratch volume is three times the server's size" $ do
      chainScratchSize "10Gi" @?= Right "30Gi"
      chainScratchSize "512Mi" @?= Right "1536Mi"
      assertBool "a fractional size was tripled" (isLeft (chainScratchSize "1.5Gi"))
  , testCase "EP-290: an app database restores from its server's chain point, dumping only its own database" appDatabaseChain
  , testCase "EP-290: a server chain restore refuses a missing link, a run of another server or incarnation, and a logical run" refuseAppDatabaseChain
  , testCase "EP-290: a rebuilt server's app database loads a server point its server's escrow verified, into its declared database only" appDatabaseRebuiltChain
  , testCase "EP-290: the dump step leaves what the app database's own run holds and refuses a point without its database" appDatabaseDump
  ]

fullRun :: Text
fullRun = "11111111-1111-1111-1111-111111111111"

runIds :: [Text]
runIds = [fullRun, "22222222-2222-2222-2222-222222222222", "33333333-3333-3333-3333-333333333333"]

-- | The model database's three accepted runs as one chain, stored as
-- @pgchain.tar@, with their ingestion Jobs' native bytes.
chainScopes :: IO (ScopeDeclaration, ScopeDeclaration, ScopeDeclaration, Map.Map ResourceId (ManagedResource, BS.ByteString))
chainScopes = do
  let stateful = ok (mkPhysicalIdentity "stateful-uid")
      pvc = ok (mkPhysicalIdentity "pvc-uid")
      cron = ok (mkPhysicalIdentity "cron-uid")
      signing = ok (mkPhysicalIdentity "signing-uid")
      request run =
        ScheduledIngestRequest
          { ingestSourceKind = IngestDatabase "pg" stateful
          , ingestNamespace = "personal"
          , ingestBackupId = run
          , ingestSourceRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "database")
          , ingestPvcUid = pvc
          , ingestScheduleUid = cron
          , ingestSigningUid = signing
          , ingestEvidence = chainEvidence run
          , ingestBackend = databaseBackend
          , ingestSource = SourceLocation "chain" run
          , ingestAcceptedIncarnations = Map.fromList [(statefulId, stateful), (pvcId, pvc), (cronId, cron), (signingId, signing)]
          }
  compiled <- either (assertFailure . show) pure (compileScheduledIngestBatchWithChain [] Map.empty (fmap request (fullRun :| drop 1 runIds)) databaseScope databaseNative)
  let byRun = Map.fromList [(Map.findWithDefault "" "scheduled.backup.id" (scopeOverrides scope), (scope, native)) | (scope, native) <- toList compiled]
      asChain (scope, _) =
        let fields = scopeOverrides scope
            run = fields Map.! "scheduled.backup.id"
            object = "gs://bucket/databases/pg/" <> run <> ".pgchain.tar"
         in withScopeOverrides (Map.insert "scheduled.backup.object" object (Map.insert "scheduled.backup.receipt" (object <> ".receipt.json") fields)) scope
  case [asChain (byRun Map.! run) | run <- runIds] of
    [full, middle, latest] -> pure (full, middle, latest, Map.unions (map snd (Map.elems byRun)))
    _ -> assertFailure "the chain has three runs"

-- | The verified receipt of one of the model database's chain runs.
chainEvidence :: Text -> ScheduledReceiptEvidence
chainEvidence run =
  ScheduledReceiptEvidence
    { scheduledReceipt =
        ScheduledBackupReceipt
          (ok (mkPhysicalIdentity run))
          (scheduledObjectPrefix expectation <> run <> "." <> scheduledFormat expectation)
          (T.replicate 64 "0")
          (scheduledPolicyRevision expectation)
          Nothing
          (Just link)
    , scheduledObjectVersion = "1"
    , scheduledReceiptVersion = "2"
    , scheduledObjectLength = 1
    , scheduledReceiptLength = 1
    , scheduledReceiptDigest = digestOf run
    }
  where
    expectation = ok (scheduledReceiptExpectationFromCronJob databaseBackend "personal" "pg" (ok (mkPhysicalIdentity "stateful-uid")) (ok (mkPhysicalIdentity "pvc-uid")) (snd (databaseNative Map.! cronId)))
    digestOf = contentDigest . TE.encodeUtf8
    link = case reverse (fst (break (== run) runIds)) of
      [] -> ChainLink run Nothing Nothing Nothing
      previous : _ -> ChainLink fullRun (Just previous) (Just (digestOf previous)) Nothing

restoreOf :: [ScopeDeclaration] -> ScopeDeclaration -> ManualRestoreRequest
restoreOf bases selected =
  ManualRestoreRequest
    { restoreDatabaseName = "pg"
    , restoreNamespaceName = "personal"
    , restoreId = "chain1"
    , restoreBackupScope = selected
    , restoreBackupRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "run")
    , restoreReceiptBytes = "{}"
    , restoreTargetRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "database")
    , restoreTargetStatefulUid = ok (mkPhysicalIdentity "stateful-uid")
    , restoreTargetPvcUid = ok (mkPhysicalIdentity "pvc-uid")
    , restoreStorageBackend = databaseBackend
    , restoreSource = SourceLocation "db restore" "chain1"
    , restoreChainBases = bases
    }

jobOf :: ScopeDeclaration -> ManagedResource
jobOf scope = case [member | bundle <- scopeBundles scope, Managed member <- declarations bundle] of
  [member] -> member
  _ -> error "a scope with one Job"

compileChain :: Assertion
compileChain = do
  (full, middle, latest, natives) <- chainScopes
  let native = Map.union natives databaseNative
  (restored, restoredNative) <- either (assertFailure . show) pure (compileManualRestoreScope (restoreOf [full, middle] latest) databaseScope native)
  Map.lookup "restore.backup.chain" (scopeOverrides restored) @?= Just (T.intercalate "," runIds)
  (job, bytes) <- case Map.elems restoredNative of
    [entry] -> pure entry
    _ -> assertFailure "a chain restore binds one Job"
  forM_ [full, middle, latest] $ \scope ->
    assertBool "the restore is not ordered after a link's ingestion" (OrderedAfter (jobOf scope ^. #identity) `elem` (job ^. #dependencies))
  value <- either (assertFailure . show) pure (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
  let pod = at ["spec", "template", "spec"] value
      names key = [n | c <- list (pod >>= at [key]), Just (Aeson.String n) <- [at ["name"] c]]
      env = Map.fromList [(n, v) | c <- list (pod >>= at ["initContainers"]), e <- list (at ["env"] c), Just (Aeson.String n) <- [at ["name"] e], Just (Aeson.String v) <- [at ["value"] e]]
  names "initContainers" @?= ["download", "combine"]
  names "containers" @?= ["restore"]
  [Map.lookup ("LINK_" <> T.pack (show i) <> "_OBJECT") env | i <- [0 .. 2 :: Int]]
    @?= [Just ("gs://bucket/databases/pg/" <> run <> ".pgchain.tar") | run <- runIds]
  Map.lookup "LINK_0_RECEIPT_VERSION" env @?= Just "2"
  Map.lookup "LINK_1_RECEIPT_SHA256" env @?= Just (digestText (contentDigest (TE.encodeUtf8 (runIds !! 1))))
  let scratch = [c | c <- list (pod >>= at ["volumes"]), at ["name"] c == Just (Aeson.String "scratch")]
  map (at ["ephemeral", "volumeClaimTemplate", "spec", "storageClassName"]) scratch @?= [Just (Aeson.String "local-path")]
  -- A full alone restores as a chain of one.
  (single, _) <- either (assertFailure . show) pure (compileManualRestoreScope (restoreOf [] full) databaseScope native)
  Map.lookup "restore.backup.chain" (scopeOverrides single) @?= Just fullRun

refuseChain :: Assertion
refuseChain = do
  (full, middle, latest, natives) <- chainScopes
  let native = Map.union natives databaseNative
      refused bases selected = isLeft (compileManualRestoreScope (restoreOf bases selected) databaseScope native)
      otherIncarnation = withScopeOverrides (Map.insert "scheduled.backup.source.pvc.uid" "other-pvc" (scopeOverrides full)) full
      logical = withScopeOverrides (Map.delete "scheduled.backup.chain.full" (scopeOverrides full)) full
  assertBool "a restore without the full was compiled" (refused [middle] (latest))
  assertBool "a restore with no bases was compiled" (refused [] (latest))
  assertBool "reordered bases were compiled" (refused [middle, full] (latest))
  assertBool "a base from another incarnation was compiled" (refused [otherIncarnation, middle] (latest))
  assertBool "a run that is not a chain point restored with bases" (refused [full] logical)

-- | alpha-pg on the model server, Nagare-managed or app-owned.
appDatabaseOn :: Ownership -> IO (ScopeDeclaration, Map.Map ResourceId (ManagedResource, BS.ByteString))
appDatabaseOn ownership =
  either (assertFailure . show) pure (compileStandaloneAppDatabase accepted databaseNative (DatabaseBackupTarget databaseBackend HourlyRecoveryPoint) db appCluster Nothing recovery (SourceLocation "test" "app-database"))
  where
    db = AppDatabase (ok (mkAppDatabaseName "alpha-pg")) Nothing (ok (mkDatabaseName "pg")) Postgres (ok (Dsl.mkNamespace "personal")) (ok (mkLogicalDatabaseName "alpha") :| []) noAppDatabaseAccess ownership
    accepted = ok (mkScopeSnapshot (ContextBinding (ok (mkContextId "test")) (ok (mkName "project"))) (Map.singleton (scopeId databaseScope) (ok (mkScopeGeneration 1), databaseScope)) Map.empty)
    recovery = RecoveryIntent (ok (mkName "backup")) (mkSecretRef (ok (mkName "db-password")) (ok (mkName "v1")) :| [])

serverPointRestore :: ScopeDeclaration -> [ScopeDeclaration] -> ScopeDeclaration -> RestoreTarget -> Text -> Bool -> AppDatabaseRestoreRequest
serverPointRestore appScope bases selected target statefulUid fromServer =
  AppDatabaseRestoreRequest "alpha-pg" "personal" "r1" appScope databaseScope (IngestedRun selected) (ok (mkPhysicalIdentity statefulUid)) (ok (mkPhysicalIdentity "pvc-uid")) databaseBackend (SourceLocation "test" "restore") target (ScopeRevision (ok (mkScopeGeneration 2)) (contentDigest "server")) (map IngestedRun bases) fromServer

appDatabaseChain :: Assertion
appDatabaseChain = do
  (full, middle, latest, natives) <- chainScopes
  forM_ [NagareManaged, AppOwned Nothing] $ \ownership -> do
    (appScope, appNative) <- appDatabaseOn ownership
    let native = Map.unions [natives, appNative, databaseNative]
    (restored, restoredNative) <- either (assertFailure . show) pure (compileAppDatabaseRestoreScope (serverPointRestore appScope [full, middle] latest ScratchTarget "stateful-uid" True) native)
    Map.lookup "restore.backup.chain" (scopeOverrides restored) @?= Just (T.intercalate "," runIds)
    Map.lookup "restore.target.databases" (scopeOverrides restored) @?= Just "alpha_restore_r1"
    (job, bytes) <- case Map.elems restoredNative of
      [entry] -> pure entry
      _ -> assertFailure "a restore binds one Job"
    forM_ [full, middle, latest] $ \scope ->
      assertBool "the restore is not ordered after a server run's ingestion" (OrderedAfter (jobOf scope ^. #identity) `elem` (job ^. #dependencies))
    value <- either (assertFailure . show) pure (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
    let pod = at ["spec", "template", "spec"] value
        named key name = [c | c <- list (pod >>= at [key]), at ["name"] c == Just (Aeson.String name)]
        script key name = T.concat [a | c <- named key name, Aeson.String a <- list (at ["args"] c)]
        combine = script "initContainers" "combine"
        loader = script "containers" "restore"
    [at ["name"] c | c <- list (pod >>= at ["initContainers"])] @?= map (Just . Aeson.String) ["download", "combine"]
    [v | c <- named "initContainers" "download", e <- list (at ["env"] c), at ["name"] e == Just (Aeson.String "LINK_0_OBJECT"), Just (Aeson.String v) <- [at ["value"] e]]
      @?= ["gs://bucket/databases/pg/" <> fullRun <> ".pgchain.tar"]
    assertBool "the dump is not this app's database" ("pg_dump -Fc -h /scratch/run -U \"$POSTGRES_USER\" -d alpha > " `T.isInfixOf` combine)
    assertBool "the dump drops owners or grants" (not ("--no-owner" `T.isInfixOf` combine))
    assertBool "a point without the database is not refused" ("does not hold database alpha" `T.isInfixOf` combine)
    assertBool "the loader does not load the scratch database" ("-d alpha_restore_r1 " `T.isInfixOf` loader)
    case ownership of
      NagareManaged -> assertBool "a declared-access dump carries a role file" (not ("roles.json" `T.isInfixOf` combine))
      AppOwned _ -> do
        assertBool "the app-owned dump lacks its role file" ("tar -C /scratch/app -cf /dump/backup.sql backup.dump roles.json" `T.isInfixOf` combine)
        assertBool "the app-owned loader does not read the role file" ("tar -C /dump/app -xf /dump/backup.sql" `T.isInfixOf` loader)
    [at ["ephemeral", "volumeClaimTemplate", "spec", "resources", "requests", "storage"] c | c <- list (pod >>= at ["volumes"]), at ["name"] c == Just (Aeson.String "scratch")]
      @?= [Just (Aeson.String "3Gi")]

refuseAppDatabaseChain :: Assertion
refuseAppDatabaseChain = do
  (full, middle, latest, natives) <- chainScopes
  (appScope, appNative) <- appDatabaseOn NagareManaged
  let native = Map.unions [natives, appNative, databaseNative]
      compiled bases selected target statefulUid fromServer = compileAppDatabaseRestoreScope (serverPointRestore appScope bases selected target statefulUid fromServer) native
      otherServer = withScopeOverrides (Map.insert "scheduled.backup.source.scope" "standalone:database-other" (scopeOverrides latest)) latest
      logical = withScopeOverrides (Map.delete "scheduled.backup.chain.full" (scopeOverrides full)) full
  assertBool "a point without its full compiled" (isLeft (compiled [middle] latest ScratchTarget "stateful-uid" True))
  assertBool "a server point compiled as the app database's own run" (isLeft (compiled [full, middle] latest ScratchTarget "stateful-uid" False))
  assertBool "another server's point compiled" (isLeft (compiled [full, middle] otherServer ScratchTarget "stateful-uid" True))
  assertBool "a point of another incarnation compiled into scratch" (isLeft (compiled [full, middle] latest ScratchTarget "replaced-uid" True))
  assertBool "a point of the previous incarnation did not compile into the rebuilt databases" (not (isLeft (compiled [full, middle] latest RebuiltTarget "replaced-uid" True)))
  assertBool "a logical server run compiled" (isLeft (compiled [] logical ScratchTarget "stateful-uid" True))

appDatabaseRebuiltChain :: Assertion
appDatabaseRebuiltChain = do
  (appScope, appNative) <- appDatabaseOn NagareManaged
  let native = Map.union appNative databaseNative
      oldVolume = ok (mkPhysicalIdentity "pvc-uid")
      newVolume = ok (mkPhysicalIdentity "pvc2")
      lineage' = RebuildLineage pvcId newVolume (RebuildProof (Just oldVolume) Fresh) (contentDigest "review")
      escrowed run = FromEscrow (EscrowedRun run [] lineage' oldVolume (chainEvidence run))
      compiled bases target =
        compileAppDatabaseRestoreScope
          (AppDatabaseRestoreRequest "alpha-pg" "personal" "r1" appScope databaseScope (escrowed (runIds !! 2)) (ok (mkPhysicalIdentity "stateful2")) newVolume databaseBackend (SourceLocation "test" "rebuilt") target (ScopeRevision (ok (mkScopeGeneration 2)) (contentDigest "server")) (map escrowed bases) True)
          native
  (restored, restoredNative) <- either (assertFailure . show) pure (compiled (take 2 runIds) RebuiltTarget)
  Map.lookup "restore.backup.chain" (scopeOverrides restored) @?= Just (T.intercalate "," runIds)
  Map.lookup "restore.target.databases" (scopeOverrides restored) @?= Just "alpha"
  Map.lookup "restore.rebuild.predecessor" (scopeOverrides restored) @?= Just "pvc-uid"
  bytes <- case Map.elems restoredNative of
    [(_, one)] -> pure (TE.decodeUtf8 one)
    _ -> assertFailure "a restore binds one Job"
  assertBool "the rebuilt load does not refuse a database that holds data" ("refusing to restore over data" `T.isInfixOf` bytes)
  assertBool "the rebuilt load does not load the declared database" ("-d alpha /dump/backup.sql" `T.isInfixOf` bytes)
  assertBool "the dump is not this app's database" ("-d alpha > /dump/backup.sql" `T.isInfixOf` bytes)
  assertBool "an escrowed server point restored beside a live server" (isLeft (compiled (take 2 runIds) ScratchTarget))
  assertBool "an escrowed server point compiled without its full" (isLeft (compiled (drop 1 (take 2 runIds)) RebuiltTarget))

appDatabaseDump :: Assertion
appDatabaseDump = forM_ [(Nothing, "1"), (Nothing, "0"), (Just "alpha_pg_owner", "1")] $ \(owner, held) -> withWorld $ \root -> do
  tool root "gosu" ["shift", "exec \"$@\""]
  tool root "psql" ["case \"$*\" in *' -c '*) echo \"$NAGARE_TEST_HELD\";; *) cat > /dev/null; echo '{\"roles\": []}';; esac"]
  tool root "pg_dump" ["echo \"pg_dump $*\" >> \"$NAGARE_TEST_ROOT/server.log\"; echo 'custom dump'"]
  (code, err) <- runShell root (appDatabaseChainDump fullRun "alpha" owner) [("POSTGRES_USER", "postgres"), ("NAGARE_TEST_HELD", held)]
  if held == "0"
    then do
      code @?= ExitFailure 5
      assertBool err (T.isInfixOf ("the recovery point " <> fullRun <> " does not hold database alpha") (T.pack err))
    else do
      assertEqual err ExitSuccess code
      readFile (root </> "server.log") >>= (@?= "pg_dump -Fc -h " <> root </> "scratch/run -U postgres -d alpha\n")
      case owner of
        Nothing -> readFile (root </> "dump/backup.sql") >>= (@?= "custom dump\n")
        Just _ -> do
          (listed, members, _) <- readCreateProcessWithExitCode (proc "tar" ["-tf", root </> "dump/backup.sql"]) ""
          (listed, lines members) @?= (ExitSuccess, ["backup.dump", "roles.json"])
          leftover <- doesFileExist (root </> "scratch/app/roles.json")
          assertBool "the role file was left on the scratch volume" (not leftover)

-- | One world: a directory standing in for the bucket, a fake bin, and the
-- Job's @/dump@ and @/scratch@.
withWorld :: (FilePath -> IO a) -> IO a
withWorld body = withSystemTempDirectory "nagare-chain-restore" $ \root -> do
  mapM_ (createDirectoryIfMissing True . (root </>)) ["bucket", "bin", "dump", "scratch"]
  body root

tool :: FilePath -> String -> [String] -> IO ()
tool root name body = do
  writeFile (root </> "bin" </> name) (unlines ("#!/bin/sh" : "set -eu" : body))
  setFileMode (root </> "bin" </> name) 0o755

runShell :: FilePath -> Text -> [(String, String)] -> IO (ExitCode, String)
runShell root script extra = do
  parent <- getEnvironment
  let local = T.replace "/scratch" (T.pack (root </> "scratch")) (T.replace "/dump" (T.pack (root </> "dump")) script)
      env = extra <> [("NAGARE_TEST_ROOT", root), ("PATH", root </> "bin" <> ":" <> fromMaybe "" (lookup "PATH" parent))] <> [(k, v) | (k, v) <- parent, k `notElem` ["PATH"]]
  (code, _, err) <- readCreateProcessWithExitCode ((proc "/bin/sh" ["-c", T.unpack local]) {env = Just env}) ""
  pure (code, err)

downloadChain :: Assertion
downloadChain = withWorld $ \root -> do
  -- gcloud storage cp --do-not-decompress URL#VERSION TARGET reads
  -- bucket/KEY.VERSION, so a wrong version is a missing object.
  tool root "gcloud" ["[ \"$1 $2 $3\" = 'storage cp --do-not-decompress' ] || exit 2", "url=${4%%#*}; version=${4##*#}", "cp \"$NAGARE_TEST_ROOT/bucket/${url#gs://bucket/}.$version\" \"$5\""]
  let store key version bytes = do
        createDirectoryIfMissing True (root </> "bucket/databases/pg")
        BS.writeFile (root </> "bucket" </> T.unpack key <> "." <> version) bytes
      links =
        [ (i, run, "archive-" <> TE.encodeUtf8 run, "receipt-" <> TE.encodeUtf8 run)
        | (i, run) <- zip [0 :: Int ..] runIds
        ]
  envs <- fmap concat . forM links $ \(i, run, archive, receipt) -> do
    let key = "databases/pg/" <> run <> ".pgchain.tar"
    store key "7" archive
    store (key <> ".receipt.json") "8" receipt
    let n = "LINK_" <> show i <> "_"
    pure
      [ (n <> "OBJECT", "gs://bucket/" <> T.unpack key)
      , (n <> "RECEIPT", "gs://bucket/" <> T.unpack key <> ".receipt.json")
      , (n <> "OBJECT_VERSION", "7")
      , (n <> "RECEIPT_VERSION", "8")
      , (n <> "OBJECT_SHA256", T.unpack (digestText (contentDigest archive)))
      , (n <> "RECEIPT_SHA256", T.unpack (digestText (contentDigest receipt)))
      ]
  let script = chainDownloadShell (GcsBackend "project" "bucket") 3
  (code, err) <- runShell root script envs
  assertEqual err ExitSuccess code
  forM_ links $ \(i, _, archive, _) -> BS.readFile (root </> "dump/chain" </> show i <> ".pgchain.tar") >>= (@?= archive)
  let altered = [(k, if k == "LINK_1_OBJECT_SHA256" then replicate 64 'f' else v) | (k, v) <- envs]
  (refusedCode, _) <- runShell root script altered
  assertBool "an altered link was accepted" (refusedCode /= ExitSuccess)
  let moved = [(k, if k == "LINK_2_RECEIPT_VERSION" then "9" else v) | (k, v) <- envs]
  (movedCode, _) <- runShell root script moved
  assertBool "another receipt version was read" (movedCode /= ExitSuccess)

combineChain :: Assertion
combineChain = forM_ [1, 3] $ \count -> withWorld $ \root -> do
  -- Each link is a producer archive: base.tar.gz, pg_wal.tar.gz, backup_manifest.
  forM_ [0 .. count - 1] $ \i -> do
    let work = root </> "work" </> show i
    createDirectoryIfMissing True (work </> "base")
    createDirectoryIfMissing True (work </> "wal")
    writeFile (work </> "base/PG_VERSION") "18\n"
    writeFile (work </> "wal/000000010000000000000001") ("wal " <> show i)
    writeFile (work </> "backup_manifest") ("manifest " <> show i)
    createDirectoryIfMissing True (root </> "dump/chain")
    (code, _, err) <-
      readCreateProcessWithExitCode
        ( proc
            "/bin/sh"
            [ "-c"
            , "set -e; cd "
                <> work
                <> "; tar -C base -czf base.tar.gz .; tar -C wal -czf pg_wal.tar.gz .; tar -cf "
                <> (root </> "dump/chain" </> show i <> ".pgchain.tar")
                <> " base.tar.gz pg_wal.tar.gz backup_manifest"
            ]
        )
        ""
    assertEqual err ExitSuccess code
  tool root "chown" ["exit 0"]
  tool root "gosu" ["shift", "exec \"$@\""]
  -- The fake combine checks every input is a backup directory with its
  -- manifest and WAL, and records the order it was given.
  tool
    root
    "pg_combinebackup"
    [ "[ \"$1\" = -o ] || exit 2; out=$2; shift 2"
    , "for d in \"$@\"; do test -f \"$d/backup_manifest\"; test -f \"$d/PG_VERSION\"; test -f \"$d/pg_wal/000000010000000000000001\"; echo \"$(cat \"$d/backup_manifest\")\" >> \"$NAGARE_TEST_ROOT/combined.log\"; done"
    , "mkdir -p \"$out\"; cp \"$d/PG_VERSION\" \"$out/PG_VERSION\""
    ]
  tool root "pg_ctl" ["echo \"pg_ctl $*\" >> \"$NAGARE_TEST_ROOT/server.log\"; for a in \"$@\"; do case \"$a\" in start) test -f \"$2/PG_VERSION\";; esac; done"]
  tool root "pg_dump" ["echo \"pg_dump $*\" >> \"$NAGARE_TEST_ROOT/server.log\"; echo '-- dump of the combined copy'"]
  (code, err) <- runShell root (chainCombineShell count) [("POSTGRES_USER", "postgres"), ("POSTGRES_DB", "app")]
  assertEqual err ExitSuccess code
  BS.readFile (root </> "dump/backup.sql") >>= (@?= "-- dump of the combined copy\n")
  combined <- doesFileExist (root </> "combined.log")
  if count == 1
    then assertBool "a chain of one was combined" (not combined)
    else readFile (root </> "combined.log") >>= (@?= unlines ["manifest " <> show i | i <- [0 .. count - 1 :: Int]])
  server <- lines <$> readFile (root </> "server.log")
  map (take 2 . words) server @?= [["pg_ctl", "-D"], ["pg_dump", "--no-owner"], ["pg_ctl", "-D"]]
  assertBool "the private server listens on TCP" (any ("listen_addresses=''" `isInfix`) server)
  leftovers <- mapM (doesFileExist . (root </>)) ["dump/chain/0.pgchain.tar", "scratch/hba.conf"]
  leftovers @?= [False, False]
  where
    isInfix needle haystack = T.isInfixOf (T.pack needle) (T.pack haystack)

at :: [Text] -> Aeson.Value -> Maybe Aeson.Value
at path value = foldl (\acc key -> acc >>= \case Aeson.Object o -> KeyMap.lookup (Key.fromText key) o; _ -> Nothing) (Just value) path

list :: Maybe Aeson.Value -> [Aeson.Value]
list = \case
  Just (Aeson.Array items) -> V.toList items
  _ -> []
