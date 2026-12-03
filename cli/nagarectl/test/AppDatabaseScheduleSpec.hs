-- | An app database's own schedule over its life: retirement suspends it
-- (F131), and on a server whose schedule is the PostgreSQL chain producer
-- (EP-290) it is rendered suspended, kept as the template of an on-demand
-- backup, and its status row takes the server's grade.
module AppDatabaseScheduleSpec
  ( appDatabaseScheduleTests
  )
where

import AppDatabaseSpec (alpha, chServer, ingestRequest, ingestedOn, known, pgLogicalServer, pgServer, scopeAndNative, scopeOf, snapshotWith)
import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Yaml qualified as Yaml
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Dsl.Database (Engine (..))
import Nagare.Dsl.Prelude
import Nagare.Inventory.AppDatabase
import Nagare.Inventory.AppDatabaseRestore (AppDatabaseRestoreRequest (..), RestoreRun (..), RestoreTarget (..), compileAppDatabaseRestoreScope)
import Nagare.Inventory.BackupFreshness (RecoveryPointGrade (..), RecoveryPointObjective (HourlyRecoveryPoint))
import Nagare.Inventory.BackupFreshness qualified as Freshness
import Nagare.Inventory.BackupReceipt (ScheduledReceiptExpectation (..), scheduledAppDatabaseReceiptExpectationFromCronJob)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.ScheduledIngest (compileScheduledIngestScope)
import Nagare.Inventory.Store (ScopeRevision (..))
import Nagare.Ops.Probe (Probe (..), ProbeStatus (StatusFail, StatusOk), serverRecoveryPointProbe)
import Nagare.Resource.Inventory
import Nagare.Resource.Types
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit

appDatabaseScheduleTests :: TestTree
appDatabaseScheduleTests =
  testGroup
    "schedule"
    [ testCase "EP-290: a covered app database's schedule is rendered suspended with its revision kept, and quiesce and resume leave it so" coveredSchedule
    , testCase "EP-290: a covered app database's status row carries its server's grade and names the server; only retirement reads as retired" coveredStatus
    , testCase "F131: retirement suspends the schedule, re-planning resumes it, and earlier runs still ingest and restore" $ do
        (appScope, serverScope, native, _, _, _) <- ingestedOn pgLogicalServer (alpha Postgres)
        let accepted = snapshotWith [pgLogicalServer] [appScope]
            cronOf scope = head [m | bundle <- scopeBundles scope, Managed m <- declarations bundle, Kubernetes _ _ k _ _ <- [m ^. #address], nameText k == "cronjob"]
            cron = cronOf appScope
        (retired, suspended) <- either (assertFailure . show) pure (retireAppDatabaseScope accepted native appScope)
        Map.keys suspended @?= [cron ^. #identity]
        let (retiredCron, retiredBytes) = suspended Map.! (cron ^. #identity)
        cronOf retired @?= retiredCron
        assertBool "the schedule is an update" (retiredCron ^. #spec /= cron ^. #spec)
        scheduleSuspended retiredBytes @?= True
        scheduleSuspended (snd (native Map.! (cron ^. #identity))) @?= False
        let expectationOf = scheduledAppDatabaseReceiptExpectationFromCronJob (GcsBackend "project" "bucket") "personal" "alpha-pg" (known (mkPhysicalIdentity "sts")) (known (mkPhysicalIdentity "pvc"))
        fmap scheduledPolicyRevision (expectationOf retiredBytes) @?= fmap scheduledPolicyRevision (expectationOf (snd (native Map.! (cron ^. #identity))))
        let retiredNative = Map.union suspended native
        (receiptScope, _) <- either (assertFailure . show) pure (compileScheduledIngestScope (ingestRequest serverScope native retired) retired retiredNative)
        let request = AppDatabaseRestoreRequest "alpha-pg" "personal" "r1" retired serverScope (IngestedRun receiptScope) (known (mkPhysicalIdentity "sts")) (known (mkPhysicalIdentity "pvc")) (GcsBackend "project" "bucket") (SourceLocation "test" "restore") ScratchTarget (ScopeRevision (known (mkScopeGeneration 2)) (contentDigest "server")) [] False
        either (assertFailure . show) (const (pure ())) (compileAppDatabaseRestoreScope request retiredNative)
        (again, _) <- either (assertFailure . show) pure (retireAppDatabaseScope (snapshotWith [pgLogicalServer] [retired]) retiredNative retired)
        again @?= retired
        cronOf (scopeOf pgLogicalServer (alpha Postgres)) @?= cron
    ]

cronBytes :: Map.Map ResourceId (ManagedResource, ByteString) -> [ByteString]
cronBytes native = [bytes | (m, bytes) <- Map.elems native, Kubernetes _ "batch" k _ _ <- [m ^. #address], nameText k == "cronjob"]

coveredSchedule :: Assertion
coveredSchedule = do
  let (covered, coveredNative) = scopeAndNative pgServer (alpha Postgres)
      (_, logicalNative) = scopeAndNative pgLogicalServer (alpha Postgres)
      unsuspended bytes = case Yaml.decodeEither' bytes :: Either Yaml.ParseException Value of
        Right (Object root) | Just (Object spec) <- KM.lookup "spec" root -> Object (KM.insert "spec" (Object (KM.delete "suspend" spec)) root)
        other -> error (show other)
      revisionOf = fmap scheduledPolicyRevision . scheduledAppDatabaseReceiptExpectationFromCronJob (GcsBackend "project" "bucket") "personal" "alpha-pg" (known (mkPhysicalIdentity "sts")) (known (mkPhysicalIdentity "pvc"))
  map scheduleSuspended (cronBytes coveredNative) @?= [True]
  map scheduleSuspended (cronBytes logicalNative) @?= [False]
  -- Without @suspend@, the covered schedule is the logical server's but for
  -- the image, the server's own, and so its revision: suspend is outside it.
  (coveredRevision, logicalRevision) <- case (map revisionOf (cronBytes coveredNative), map revisionOf (cronBytes logicalNative)) of
    ([Right c], [Right l]) -> pure (digestText c, digestText l)
    other -> assertFailure (show other)
  map unsuspended (cronBytes coveredNative) @?= map (unsuspended . TE.encodeUtf8 . T.replace logicalRevision coveredRevision . T.replace "postgres:16" "postgres:18" . TE.decodeUtf8) (cronBytes logicalNative)
  (quiesced, paused) <- either (assertFailure . show) pure (quiesceAppDatabaseScope coveredNative covered ["runtime"] "t1")
  map (scheduleSuspended . snd) (Map.elems paused) @?= [True]
  -- Resume reads the server's schedule among the accepted objects.
  (_, resumed) <- either (assertFailure . show) pure (resumeAppDatabaseScope (Map.unions [paused, coveredNative, snd pgServer]) quiesced "t2")
  map snd (Map.elems resumed) @?= cronBytes coveredNative
  -- ClickHouse app databases are not covered.
  map scheduleSuspended (cronBytes (snd (scopeAndNative chServer (alpha ClickHouse)))) @?= [False]

coveredStatus :: Assertion
coveredStatus = do
  let (scope, native) = scopeAndNative pgServer (alpha Postgres)
      grade freshness' = Right (RecoveryPointGrade HourlyRecoveryPoint freshness' False Nothing)
      probe = serverRecoveryPointProbe "personal/alpha-pg" "smoke-pg"
  probe (grade (Freshness.Fresh 412)) ^. #status @?= StatusOk
  probe (grade (Freshness.Breached 7200)) ^. #status @?= StatusFail
  assertBool "the row does not name the server" ("; from server smoke-pg" `T.isSuffixOf` (probe (grade (Freshness.Fresh 412)) ^. #detail))
  appDatabaseServerName (snapshotWith [pgServer] [scope]) scope @?= Just "smoke-pg"
  retiredAppDatabase scope @?= False
  (retired, _) <- either (assertFailure . show) pure (retireAppDatabaseScope (snapshotWith [pgServer] [scope]) (Map.union native (snd pgServer)) scope)
  retiredAppDatabase retired @?= True
