-- | EP-279 M3: backup schedule history over real converged reviews. Three
-- standalone PostgreSQL scopes are deployed through review, the journal and
-- the production Kubernetes adapter over the model world's fake API server,
-- three times with a changed CronJob and once more in a review that does not
-- converge. The lifecycle worker resolves every schedule's converged
-- revisions at start-up; these tests pin what it accepts and what it reads.
module EventsScheduleHistorySpec
  ( eventsScheduleHistoryTests
  , AppDatabaseHistory (..)
  , coveredAppDatabase
  )
where

import AppDatabaseSpec (alpha, snapshotWith, testCluster)
import AppDatabaseWorldSpec (adapterFor, setup)
import Data.ByteString (ByteString)
import Data.Foldable (for_)
import Data.Generics.Labels ()
import Data.IORef
import Data.List (nub)
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Cluster.GcsJob (StoreBackend (GcsBackend))
import Nagare.Dsl.Database (Database (Database), Engine (Postgres), defaultClickHouseServer, mkDatabaseName, mkEngineVersion)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Types qualified as Dsl
import Nagare.Events.Backup (BackupSchedule)
import Nagare.Events.BackupSources (loadBackupSchedules)
import Nagare.Events.Store (memoryObjectOps)
import Nagare.Inventory.Adapter (Adapter (..), AdapterExecution (..), mkAdapterRegistry, observeWithRegistry)
import Nagare.Inventory.AppDatabase (compileStandaloneAppDatabase)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.DataService (compileStandaloneDatabase)
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget))
import Nagare.Inventory.Execute (TransactionResult (..), applyReviewed)
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect), decodeJournalEvent)
import Nagare.Inventory.Lifecycle (decideScopeRetirements)
import Nagare.Inventory.Plan
import Nagare.Inventory.ScheduleHistory (convergedDesiredRevisions, convergedScheduleRevisions, convergedScheduleRevisionsFromReviews)
import Nagare.Inventory.Status (kubernetesMembersForReview)
import Nagare.Inventory.Store
import Nagare.Inventory.Store.ObjectOps
import Nagare.Resource.Database (DatabaseDirectInput (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Reference (Dependency (..), SomeRef (..), refProducer)
import Nagare.Resource.Types
import Nagare.Test.World.Adversary (Adversary, newAdversary)
import Nagare.Test.World.Kubernetes (KubeWorld, newKubeWorld, worldKubernetesAdapter)
import Test.Tasty
import Test.Tasty.HUnit

eventsScheduleHistoryTests :: TestTree
eventsScheduleHistoryTests =
  testGroup
    "Events.ScheduleHistory (EP-279)"
    [ testCase "each schedule's converged revisions are the same through shared reviews as through its own reads, and exclude an unconverged review" sharedEqualsOwn
    , testCase "resolving three schedules over their history reads the journal once and each review and scope revision at most once" resolutionReadsOnce
    ]

-- | One schedule revision: the recovery objective sets the CronJob's
-- schedule and the engine version its client image. The backup bucket stays.
type Revision = (RecoveryPointObjective, Text)

converging :: [Revision]
converging = [(HourlyRecoveryPoint, "18.1"), (DailyRecoveryPoint, "18.1"), (DailyRecoveryPoint, "18.2")]

-- | Accepted, so it is each schedule's current revision, but never converged.
unconverged :: Revision
unconverged = (HourlyRecoveryPoint, "18.3")

databases :: [Text]
databases = ["pg-a", "pg-b", "pg-c"]

sharedEqualsOwn :: Assertion
sharedEqualsOwn = do
  run <- historyRun
  headValue <- readHead (store run) >>= expectRight >>= maybe (assertFailure "no head" >> error "unreachable") pure
  raw <- readJournalPrefix (store run) (headSequence headValue) >>= expectRight
  events <- expectRight (traverse decodeJournalEvent raw)
  shared <- convergedDesiredRevisions (store run) events >>= expectRight
  for_ databases $ \name -> do
    let cron = cronOf name (last converging)
    own <- convergedScheduleRevisions (store run) headValue cron >>= expectRight
    viaShared <- convergedScheduleRevisionsFromReviews (store run) shared cron >>= expectRight
    viaShared @?= own
    -- Every converged revision, oldest first, and not the unconverged one.
    own @?= map (cronBytes name) converging
    assertBool "an unconverged revision authorizes a schedule" (cronBytes name unconverged `notElem` own)

resolutionReadsOnce :: Assertion
resolutionReadsOnce = do
  run <- historyRun
  writeIORef (storeReads run) []
  resolved <- loadBackupSchedules (store run) backend >>= expectRight
  let (schedules, problems) = resolved
  problems @?= []
  length schedules @?= length databases
  -- The accepted revision and every converged one.
  for_ schedules $ \schedule -> length (schedule ^. #expectations) @?= length converging + 1
  recorded <- readIORef (storeReads run)
  length [() | BatchRead "journal" <- recorded] @?= 1
  let named prefix = [name | ObjectRead name <- recorded, prefix `T.isPrefixOf` name]
      once prefix = do
        let names = named prefix
        assertBool ("no " <> T.unpack prefix <> " object was read") (not (null names))
        assertBool ("a " <> T.unpack prefix <> " object was read twice: " <> show names) (names == nub names)
  once "reviews/"
  once "scopes/"
  -- Three converged revisions of three scopes, each read once.
  assertBool "fewer scope revisions than the schedules' history" (length (named "scopes/") >= length databases * length converging)

-- * The run

data Run = Run
  { store :: !InventoryStore
  , world :: !(IORef KubeWorld)
  , adversary :: !(IORef Adversary)
  , seen :: !(IORef (Map ResourceId (ManagedResource, ByteString)))
  , storeReads :: !(IORef [InventoryRead])
  , others :: ![Adapter]
  -- ^ Adapters beside the Kubernetes one; a member no adapter has is left out.
  }

-- | One inventory read, as the store's transport makes it.
data InventoryRead = ObjectRead !Text | BatchRead !Text | Listing !Text
  deriving stock (Eq, Show)

-- | The three databases deployed at each converging revision, then once at
-- an unconverged one.
historyRun :: IO Run
historyRun = do
  run <- emptyRun
  for_ converging $ \revision -> deploy run False revision >>= converged
  failed <- deploy run True unconverged
  case failed of
    Converged _ -> assertFailure "the refused review converged"
    _ -> pure ()
  pure run

emptyRun :: IO Run
emptyRun = do
  base <- memoryObjectOps
  reads' <- newIORef []
  let seenRead entry = modifyIORef' reads' (entry :)
      counted =
        base
          { getObject = \n@(ObjectName name) -> seenRead (ObjectRead name) >> getObject base n
          , getImmutableObject = \n@(ObjectName name) -> seenRead (ObjectRead name) >> getImmutableObject base n
          , getObjects = \n@(ObjectName name) -> seenRead (BatchRead name) >> getObjects base n
          , listObjects = \n@(ObjectName name) -> seenRead (Listing name) >> listObjects base n
          }
  store' <- newObjectStore counted fixtureBinding "schedule-history" Nothing >>= expectRight
  _ <- initializeStore store' fixtureBinding "schedule-history" >>= expectRight
  Run store' <$> newKubeWorld Set.empty <*> newAdversary [] <*> newIORef Map.empty <*> pure reads' <*> pure []

-- | Plan, review and apply the three databases at one revision, as `db
-- deploy --save-plan` then `inventory apply` do; with @refuse@, the
-- executor refuses every effect, so the review does not converge.
deploy :: Run -> Bool -> Revision -> IO TransactionResult
deploy run refuse revision = deployScopes run refuse (map (`compiled` revision) databases)

deployScopes :: Run -> Bool -> [(ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))] -> IO TransactionResult
deployScopes run refuse compiledScopes = do
  (reviewBundle, members) <- reviewScopes run compiledScopes
  snapshot <- readStoreSnapshot (store run) >>= expectRight
  reviewed <- either (assertFailure . show . NE.toList) pure (verifyReview snapshot reviewBundle)
  reviewMembers <- kubernetesMembersForReview (store run) reviewBundle Map.empty >>= expectRight
  executor <- worldKubernetesAdapter (fixtureBinding ^. #identity) (Map.union reviewMembers members) (world run) (adversary run)
  let refusing = if refuse then executor {adapterExecute = \_ _ -> pure (AdapterEffectFailed (KnownNoEffect "refused by the test"))} else executor
  applyReviewed (store run) (ok (mkAdapterRegistry (refusing : others run))) reviewed >>= expectRight

-- | Plan and publish a review of the scopes, applying nothing.
reviewScopes :: Run -> [(ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))] -> IO (ReviewBundle, Map ResourceId (ManagedResource, ByteString))
reviewScopes run compiledScopes = do
  let scopes = map (rebuild . fst) compiledScopes
      native = Map.map (first keepEdges) (Map.unions (map snd compiledScopes))
  members <- atomicModifyIORef' (seen run) (\earlier -> let every = Map.union native earlier in (every, every))
  history <- loadInventoryHistory (store run) >>= expectRight
  let base = Map.map (\(revision', declared) -> (revisionGeneration revision', declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding base (historyReservations history))) (NE.fromList (map ReplaceScope scopes)))
  planning <- loadInventoryPlanningHistory (store run) candidate >>= expectRight
  adapter <- worldKubernetesAdapter (fixtureBinding ^. #identity) members (world run) (adversary run)
  let registry' = ok (mkAdapterRegistry (adapter : others run))
  observations <- observeWithRegistry registry' (requirementsByExecutor (observationRequirements candidate planning)) >>= expectRight
  before <- readStoreSnapshot (store run) >>= expectRight
  let proposal' = ok (planChanges candidate (ok (decideScopeRetirements candidate planning observations)) planning observations)
  reviewBundle <- prepareReview registry' before proposal' >>= expectRight
  _ <- publishReview (store run) reviewBundle >>= expectRight
  pure (reviewBundle, members)
  where
    -- Edges to objects outside these scopes (the cluster's own) are dropped,
    -- as this world holds only the databases.
    kept identity = Map.member identity (Map.unions (map snd compiledScopes))
    keepEdges resource = resource & #dependencies %~ filter (kept . producer)
    producer = \case
      OrderedAfter identity -> identity
      Consumes (SomeRef ref) -> refProducer ref
      ReadyAfter (SomeRef ref) -> refProducer ref
    rebuild scope =
      ok $
        mkScopeDeclaration
          (scopeId scope)
          [ ResourceBundle
              [Managed (keepEdges resource) | bundle <- scopeBundles scope, Managed resource <- declarations bundle, resource ^. #executor `elem` (KubernetesExecutor : map adapterExecutor (others run))]
              []
              []
              []
              (concatMap operations (scopeBundles scope))
              []
          ]

converged :: TransactionResult -> Assertion
converged = \case
  Converged _ -> pure ()
  other -> assertFailure ("the review did not converge: " <> show other)

-- * An app database whose server becomes a chain producer

data AppDatabaseHistory = AppDatabaseHistory
  { resolved :: ![BackupSchedule]
  , convergedNative :: ![ByteString]
  , reviewedOnly :: !ByteString
  }
  deriving stock (Generic)

-- | One app database deployed twice with its own schedule firing, once more
-- after its server's schedule took its backups over, so that its own is
-- suspended, and once in a review nobody applied.
coveredAppDatabase :: StoreBackend -> IO AppDatabaseHistory
coveredAppDatabase store' = do
  (_, appOps, members) <- setup Postgres id []
  run <- (\empty -> empty {others = [adapterFor appOps members]}) <$> emptyRun
  let revisions = [("16", HourlyRecoveryPoint), ("16", DailyRecoveryPoint), ("18", DailyRecoveryPoint)]
      reviewed = ("18", HourlyRecoveryPoint)
  for_ revisions $ \revision -> deployScopes run False (scopesAt revision) >>= converged
  _ <- reviewScopes run (scopesAt reviewed)
  (found, problems) <- loadBackupSchedules (store run) store' >>= expectRight
  problems @?= []
  pure (AppDatabaseHistory found (map cronAt revisions) (cronAt reviewed))
  where
    scopesAt (version, objective) = [server, app]
      where
        server = compiledOn store' "smoke-pg" (objective, version)
        app = ok (compileStandaloneAppDatabase (snapshotWith [server] []) (snd server) (DatabaseBackupTarget store' objective) (alpha Postgres) testCluster Nothing recovery (SourceLocation "test" "app-database"))
    recovery = RecoveryIntent (ok (mkName "backup")) (mkSecretRef (ok (mkName "alpha")) (ok (mkName "v1")) NE.:| [])
    cronAt revision = case [bytes | (resource, bytes) <- Map.elems (snd (scopesAt revision !! 1)), Kubernetes _ _ kind _ _ <- [resource ^. #address], nameText kind == "cronjob"] of
      [bytes] -> bytes
      found -> error ("the app database has " <> show (length found) <> " CronJobs")

-- * The databases

compiled :: Text -> Revision -> (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compiled = compiledOn backend

compiledOn :: StoreBackend -> Text -> Revision -> (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compiledOn target name (objective, version) =
  ok
    ( compileStandaloneDatabase
        (DatabaseDirectInput database (ok (mkScopeId Standalone ("database-" <> name))) testCluster Nothing recovery (SourceLocation "test" name))
        (DatabaseBackupTarget target objective)
    )
  where
    database =
      Database
        (ok (mkDatabaseName name))
        Nothing
        Postgres
        (ok (mkEngineVersion Postgres version))
        (ok (Dsl.mkNamespace "personal"))
        (ok (Dsl.mkQuantity "1Gi"))
        Nothing
        Dsl.Retain
        defaultClickHouseServer
    recovery = RecoveryIntent (ok (mkName "backup")) (mkSecretRef (ok (mkName ("nagare-db-" <> name))) (ok (mkName "v1")) NE.:| [])

backend :: StoreBackend
backend = GcsBackend "project" "bucket"

cronMember :: Text -> Revision -> (ManagedResource, ByteString)
cronMember name revision =
  case [member | member@(resource, _) <- Map.elems (snd (compiled name revision)), Kubernetes _ _ kind _ _ <- [resource ^. #address], nameText kind == "cronjob"] of
    [member] -> member
    found -> error ("database " <> T.unpack name <> " has " <> show (length found) <> " CronJobs")

cronOf :: Text -> Revision -> ManagedResource
cronOf name = fst . cronMember name

cronBytes :: Text -> Revision -> ByteString
cronBytes name = snd . cronMember name

ok :: (Show e) => Either e a -> a
ok = either (error . show) id

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (\err -> assertFailure (show err) >> error "unreachable") pure
