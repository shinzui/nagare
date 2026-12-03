-- | EP-291 M3: a restore from a ClickHouse chain point. The compiler takes
-- the selected run and its full, each an accepted ingestion of the model
-- ClickHouse server, and pins both links; the Job downloads them, and its
-- loader extracts them beside the server and restores the point with the
-- full named as its base.
module Nagare.Test.Backup.ClickHouseChainRestore
  ( clickHouseChainRestoreTests
  )
where

import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Foldable (forM_, toList)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (storeObjectUrl)
import Nagare.Database.AppDatabase.Backup (appDatabaseBackupKeyPrefix)
import Nagare.Database.ChainRestore (ChainRestoreLink (..), renderRebuildClickHouseChainRestoreJob)
import Nagare.Database.Restore (RestoreJobInputs (..), VerifiedRestoreSource (..))
import Nagare.Dsl.AppDatabase (AppDatabase (..), Ownership (NagareManaged), mkAppDatabaseName, mkLogicalDatabaseName, noAppDatabaseAccess)
import Nagare.Dsl.Database (Engine (ClickHouse), mkDatabaseName)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude hiding (at, (<.>))
import Nagare.Dsl.Types qualified as Dsl
import Nagare.Inventory.AppDatabase (compileStandaloneAppDatabase)
import Nagare.Inventory.AppDatabaseRestore (AppDatabaseRestoreRequest (..), RestoreRun (IngestedRun), RestoreTarget (..), compileAppDatabaseRestoreScope)
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..), ScheduledReceiptExpectation (..), scheduledReceiptExpectationFromCronJob)
import Nagare.Inventory.BackupChain (ChainLink (..))
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (HourlyRecoveryPoint))
import Nagare.Inventory.BackupReceipt (scheduledAppDatabaseReceiptExpectationFromCronJob)
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget))
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Restore (ManualRestoreRequest (..), compileManualRestoreScope)
import Nagare.Inventory.ScheduledIngest
import Nagare.Inventory.ScheduledReceipt (ScheduledReceiptEvidence (..))
import Nagare.Inventory.Store (ScopeRevision (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Test.Model.Fixtures (appCluster, clickHouseMember, clickHouseNative, clickHouseScope, databaseBackend, ok)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

clickHouseChainRestoreTests :: [TestTree]
clickHouseChainRestoreTests =
  [ testCase "EP-291: a ClickHouse chain point's restore pins the full and the point and restores the point on the full" compileChain
  , testCase "EP-291: a ClickHouse chain restore refuses a missing full or a full of another incarnation" refuseChain
  , testCase "EP-291: a rebuilt ClickHouse server loads a chain point into an empty server only" rebuildChain
  , testCase "EP-291: an app database's chain point restores into scratch names on its full, and not without it" appDatabaseChain
  ]

fullRun, pointRun :: Text
fullRun = "11111111-1111-1111-1111-111111111111"
pointRun = "22222222-2222-2222-2222-222222222222"

statefulMember, pvcMember, cronMember, signingMember :: ResourceId
statefulMember = clickHouseMember "statefulset" "ch"
pvcMember = clickHouseMember "persistentvolumeclaim" (dbPvcName "ch")
cronMember = clickHouseMember "cronjob" "nagare-dbbackup-ch"
signingMember = clickHouseMember "secret" "nagare-dbbackup-ch-signing"

-- | The full and an increment on it, accepted from the model server and
-- stored at the ClickHouse chain address, with their ingestion Jobs.
chainScopes :: IO (ScopeDeclaration, ScopeDeclaration, Map.Map ResourceId (ManagedResource, BS.ByteString))
chainScopes = do
  let pvc = ok (mkPhysicalIdentity "pvc-uid")
      cron = ok (mkPhysicalIdentity "cron-uid")
      signing = ok (mkPhysicalIdentity "signing-uid")
      digestOf run = contentDigest (TE.encodeUtf8 run)
      link run
        | run == fullRun = ChainLink fullRun Nothing Nothing Nothing
        | otherwise = ChainLink fullRun (Just fullRun) (Just (digestOf fullRun)) Nothing
      request run =
        let stateful = ok (mkPhysicalIdentity "stateful-uid")
            expectation = ok (scheduledReceiptExpectationFromCronJob databaseBackend "personal" "ch" stateful pvc (snd (clickHouseNative Map.! cronMember)))
         in ScheduledIngestRequest
              { ingestSourceKind = IngestDatabase "ch" stateful
              , ingestNamespace = "personal"
              , ingestBackupId = run
              , ingestSourceRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "database")
              , ingestPvcUid = pvc
              , ingestScheduleUid = cron
              , ingestSigningUid = signing
              , ingestEvidence =
                  ScheduledReceiptEvidence
                    { scheduledReceipt =
                        ScheduledBackupReceipt
                          (ok (mkPhysicalIdentity run))
                          (scheduledObjectPrefix expectation <> run <> "." <> scheduledFormat expectation)
                          (T.replicate 64 "0")
                          (scheduledPolicyRevision expectation)
                          Nothing
                          (Just (link run))
                    , scheduledObjectVersion = "1"
                    , scheduledReceiptVersion = "2"
                    , scheduledObjectLength = 1
                    , scheduledReceiptLength = 1
                    , scheduledReceiptDigest = digestOf run
                    }
              , ingestBackend = databaseBackend
              , ingestSource = SourceLocation "chain" run
              , ingestAcceptedIncarnations = Map.fromList [(statefulMember, stateful), (pvcMember, pvc), (cronMember, cron), (signingMember, signing)]
              }
  compiled <- either (assertFailure . show) pure (compileScheduledIngestBatchWithChain [] Map.empty (request fullRun :| [request pointRun]) clickHouseScope clickHouseNative)
  let byRun = Map.fromList [(Map.findWithDefault "" "scheduled.backup.id" (scopeOverrides scope), (scope, native)) | (scope, native) <- toList compiled]
      asChain (scope, _) =
        let fields = scopeOverrides scope
            run = fields Map.! "scheduled.backup.id"
            object = "gs://bucket/databases/ch/" <> run <> ".chchain.tar.gz"
         in withScopeOverrides (Map.insert "scheduled.backup.object" object (Map.insert "scheduled.backup.receipt" (object <> ".receipt.json") fields)) scope
  case (Map.lookup fullRun byRun, Map.lookup pointRun byRun) of
    (Just full, Just point) -> pure (asChain full, asChain point, Map.unions (map snd (Map.elems byRun)))
    _ -> assertFailure "the chain has two runs"

restoreOf :: [ScopeDeclaration] -> ScopeDeclaration -> ManualRestoreRequest
restoreOf bases selected =
  ManualRestoreRequest
    { restoreDatabaseName = "ch"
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

-- | The init containers' plain env and the loader's script.
jobParts :: BS.ByteString -> IO ([Text], [Text], Map.Map Text Text, Text, [Aeson.Value])
jobParts bytes = do
  value <- either (assertFailure . show) pure (Yaml.decodeEither' bytes :: Either Yaml.ParseException Aeson.Value)
  let pod = at ["spec", "template", "spec"] value
      names key = [n | c <- list (pod >>= at [key]), Just (Aeson.String n) <- [at ["name"] c]]
      env = Map.fromList [(n, v) | c <- list (pod >>= at ["initContainers"]), e <- list (at ["env"] c), Just (Aeson.String n) <- [at ["name"] e], Just (Aeson.String v) <- [at ["value"] e]]
      script = T.concat [s | c <- list (pod >>= at ["containers"]), Aeson.String s <- list (at ["args"] c)]
  pure (names "initContainers", names "containers", env, script, list (pod >>= at ["volumes"]))

compileChain :: Assertion
compileChain = do
  (full, point, natives) <- chainScopes
  let native = Map.union natives clickHouseNative
  (restored, restoredNative) <- either (assertFailure . show) pure (compileManualRestoreScope (restoreOf [full] point) clickHouseScope native)
  Map.lookup "restore.backup.chain" (scopeOverrides restored) @?= Just (fullRun <> "," <> pointRun)
  (job, bytes) <- case Map.elems restoredNative of
    [entry] -> pure entry
    _ -> assertFailure "a chain restore binds one Job"
  forM_ [full, point] $ \scope ->
    assertBool "the restore is not ordered after a link's ingestion" (OrderedAfter (jobOf scope ^. #identity) `elem` (job ^. #dependencies))
  (inits, mains, env, script, volumes) <- jobParts bytes
  inits @?= ["download"]
  mains @?= ["restore"]
  [Map.lookup ("LINK_" <> T.pack (show i) <> "_OBJECT") env | i <- [0, 1 :: Int]]
    @?= [Just ("gs://bucket/databases/ch/" <> run <> ".chchain.tar.gz") | run <- [fullRun, pointRun]]
  Map.lookup "LINK_1_RECEIPT_SHA256" env @?= Just (digestText (contentDigest (TE.encodeUtf8 pointRun)))
  let archive = "nagare-restore-ch_restore_chain1"
  assertBool "the loader does not restore the point on the full" ((" FROM File('" <> archive <> "/" <> pointRun <> "/') SETTINGS base_backup = File('" <> archive <> "/" <> fullRun <> "/')") `T.isInfixOf` script)
  assertBool "the loader does not extract the links beside the server" ("for link in /dump/chain/*.chchain.tar.gz; do tar -xzf" `T.isInfixOf` script)
  assertBool "the loader does not remove the extracted links" ("rm -rf -- \"$ARCHIVE\"; break" `T.isInfixOf` script)
  [at ["persistentVolumeClaim", "claimName"] v | v <- volumes, at ["name"] v == Just (Aeson.String "source-data")] @?= [Just (Aeson.String "nagare-db-ch-data")]
  assertBool "a ClickHouse chain restore needs no scratch volume" (all ((/= Just (Aeson.String "scratch")) . at ["name"]) volumes)
  -- The full alone restores as a chain of one, with no base.
  (single, singleNative) <- either (assertFailure . show) pure (compileManualRestoreScope (restoreOf [] full) clickHouseScope native)
  Map.lookup "restore.backup.chain" (scopeOverrides single) @?= Just fullRun
  (_, singleBytes) <- maybe (assertFailure "a Job") pure (listToMaybe (Map.elems singleNative))
  (_, _, _, singleScript, _) <- jobParts singleBytes
  assertBool "the full restores from its own directory" ((" FROM File('" <> archive <> "/" <> fullRun <> "/')\"") `T.isInfixOf` singleScript)

refuseChain :: Assertion
refuseChain = do
  (full, point, natives) <- chainScopes
  let native = Map.union natives clickHouseNative
  assertBool "a point without its full compiled" (isLeft (compileManualRestoreScope (restoreOf [] point) clickHouseScope native))
  let foreignFull = withScopeOverrides (Map.insert "scheduled.backup.source.statefulset.uid" "other-uid" (scopeOverrides full)) full
  assertBool "a full of another incarnation compiled" (isLeft (compileManualRestoreScope (restoreOf [foreignFull] point) clickHouseScope native))
  assertBool "a point named as the full's base compiled" (isLeft (compileManualRestoreScope (restoreOf [point] full) clickHouseScope native))

rebuildChain :: Assertion
rebuildChain = do
  let link run = ChainRestoreLink run ("gs://bucket/databases/ch/" <> run <> ".chchain.tar.gz") "1" (T.replicate 64 "a") ("gs://bucket/databases/ch/" <> run <> ".chchain.tar.gz.receipt.json") "2" (T.replicate 64 "b")
      inputs =
        RestoreJobInputs
          { namespace = "personal"
          , jobName = "nagare-dbrebuild-ch-r1"
          , engine = ClickHouse
          , clientImage = "clickhouse/clickhouse-server:26.8"
          , serviceHost = "ch"
          , secretName = "nagare-db-ch"
          , name = "ch"
          , sourceUrl = "gs://bucket/databases/ch/" <> pointRun <> ".chchain.tar.gz"
          , liveTarget = False
          , verifiedSource = Just (VerifiedRestoreSource "receipt" (T.replicate 64 "b") (T.replicate 64 "a") "nagare_rebuild_r1" 0 (Just "1") (Just "2"))
          , backend = databaseBackend
          }
  (inits, _, _, script, _) <- jobParts (renderRebuildClickHouseChainRestoreJob inputs [link fullRun, link pointRun])
  inits @?= ["download"]
  assertBool "the rebuild does not refuse a server that holds data" ("refusing to restore over data" `T.isInfixOf` script)
  assertBool "the rebuild does not restore the point on the full" (("FROM File('nagare-restore-nagare_rebuild_r1/" <> pointRun <> "/') SETTINGS base_backup = File('nagare-restore-nagare_rebuild_r1/" <> fullRun <> "/')") `T.isInfixOf` script)

-- | A ClickHouse app database on the model server, ingested as a full and an
-- increment on it, restored from the increment.
appDatabaseChain :: Assertion
appDatabaseChain = do
  let db = AppDatabase (ok (mkAppDatabaseName "alpha-ch")) Nothing (ok (mkDatabaseName "ch")) ClickHouse (ok (Dsl.mkNamespace "personal")) (ok (mkLogicalDatabaseName "alpha") :| []) noAppDatabaseAccess NagareManaged
      accepted = ok (mkScopeSnapshot (ContextBinding (ok (mkContextId "test")) (ok (mkName "project"))) (Map.singleton (scopeId clickHouseScope) (ok (mkScopeGeneration 1), clickHouseScope)) Map.empty)
      recovery = RecoveryIntent (ok (mkName "backup")) (mkSecretRef (ok (mkName "db-password")) (ok (mkName "v1")) :| [])
  (appScope, appNative) <- either (assertFailure . show) pure (compileStandaloneAppDatabase accepted clickHouseNative (DatabaseBackupTarget databaseBackend HourlyRecoveryPoint) db appCluster Nothing recovery (SourceLocation "test" "app-database"))
  let native = Map.union appNative clickHouseNative
      uid = ok . mkPhysicalIdentity
      appMember kind name = case [m ^. #identity | bundle <- scopeBundles appScope, Managed m <- declarations bundle, Kubernetes _ _ k _ n <- [m ^. #address], nameText k == kind, nameText n == name] of
        [identity] -> identity
        _ -> error "the app database has one schedule member of each kind"
      cron = appMember "cronjob" "nagare-appdb-alpha-ch"
      signing = appMember "secret" "nagare-appdb-alpha-ch-signing"
      expectation = ok (scheduledAppDatabaseReceiptExpectationFromCronJob databaseBackend "personal" "alpha-ch" (uid "stateful-uid") (uid "pvc-uid") (snd (native Map.! cron)))
      digestOf run = contentDigest (TE.encodeUtf8 run)
      link run = if run == fullRun then ChainLink fullRun Nothing Nothing Nothing else ChainLink fullRun (Just fullRun) (Just (digestOf fullRun)) Nothing
      request run =
        ScheduledIngestRequest
          { ingestSourceKind = IngestAppDatabase "alpha-ch" "ch" clickHouseScope (uid "stateful-uid")
          , ingestNamespace = "personal"
          , ingestBackupId = run
          , ingestSourceRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "appdb")
          , ingestPvcUid = uid "pvc-uid"
          , ingestScheduleUid = uid "cron-uid"
          , ingestSigningUid = uid "signing-uid"
          , ingestEvidence = ScheduledReceiptEvidence (ScheduledBackupReceipt (uid run) (scheduledObjectPrefix expectation <> run <> "." <> scheduledFormat expectation) (T.replicate 64 "0") (scheduledPolicyRevision expectation) Nothing (Just (link run))) "1" "2" 1 1 (digestOf run)
          , ingestBackend = databaseBackend
          , ingestSource = SourceLocation "chain" run
          , ingestAcceptedIncarnations = Map.fromList [(statefulMember, uid "stateful-uid"), (pvcMember, uid "pvc-uid"), (cron, uid "cron-uid"), (signing, uid "signing-uid")]
          }
  compiled <- either (assertFailure . show) pure (compileScheduledIngestBatchWithChain [] Map.empty (request fullRun :| [request pointRun]) appScope native)
  let asChain scope =
        let fields = scopeOverrides scope
            object = storeObjectUrl databaseBackend (appDatabaseBackupKeyPrefix "personal" "alpha-ch" <> fields Map.! "scheduled.backup.id" <> ".chchain.tar.gz")
         in withScopeOverrides (Map.insert "scheduled.backup.object" object (Map.insert "scheduled.backup.receipt" (object <> ".receipt.json") fields)) scope
      byRun = Map.fromList [(scopeOverrides scope Map.! "scheduled.backup.id", asChain scope) | (scope, _) <- toList compiled]
  (full, point) <- maybe (assertFailure "the chain has two runs") pure ((,) <$> Map.lookup fullRun byRun <*> Map.lookup pointRun byRun)
  let restoreRequest target bases = AppDatabaseRestoreRequest "alpha-ch" "personal" "r1" appScope clickHouseScope (IngestedRun point) (uid "stateful-uid") (uid "pvc-uid") databaseBackend (SourceLocation "test" "restore") target (ScopeRevision (ok (mkScopeGeneration 2)) (contentDigest "server")) bases False
  (restored, restoredNative) <- either (assertFailure . show) pure (compileAppDatabaseRestoreScope (restoreRequest ScratchTarget [IngestedRun full]) native)
  Map.lookup "restore.backup.chain" (scopeOverrides restored) @?= Just (fullRun <> "," <> pointRun)
  (job, bytes) <- maybe (assertFailure "a Job") pure (listToMaybe (Map.elems restoredNative))
  assertBool "the restore is not ordered after the full's ingestion" (OrderedAfter (jobOf full ^. #identity) `elem` (job ^. #dependencies))
  (inits, _, env, script, _) <- jobParts bytes
  inits @?= ["download"]
  Map.lookup "LINK_0_OBJECT" env @?= Just (storeObjectUrl databaseBackend (appDatabaseBackupKeyPrefix "personal" "alpha-ch" <> fullRun <> ".chchain.tar.gz"))
  assertBool "the scratch restore does not load the point on the full" (("FROM File('nagare-restore-alpha_restore_r1/" <> pointRun <> "/') SETTINGS base_backup = File('nagare-restore-alpha_restore_r1/" <> fullRun <> "/')") `T.isInfixOf` script)
  (_, rebuiltNative) <- either (assertFailure . show) pure (compileAppDatabaseRestoreScope (restoreRequest RebuiltTarget [IngestedRun full]) native)
  (_, _, _, rebuiltScript, _) <- maybe (assertFailure "a Job") (jobParts . snd) (listToMaybe (Map.elems rebuiltNative))
  assertBool "the rebuilt restore does not load the point on the full" (("FROM File('nagare-rebuild-r1/" <> pointRun <> "/') SETTINGS base_backup = File('nagare-rebuild-r1/" <> fullRun <> "/')") `T.isInfixOf` rebuiltScript)
  assertBool "a chain point compiled without its full" (isLeft (compileAppDatabaseRestoreScope (restoreRequest ScratchTarget []) native))

at :: [Text] -> Aeson.Value -> Maybe Aeson.Value
at path v = foldl (\acc key -> acc >>= \case Aeson.Object o -> KeyMap.lookup (Key.fromText key) o; _ -> Nothing) (Just v) path

list :: Maybe Aeson.Value -> [Aeson.Value]
list = \case Just (Aeson.Array items) -> V.toList items; _ -> []
