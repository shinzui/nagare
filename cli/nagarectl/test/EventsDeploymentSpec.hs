-- | EP-232 M1: a converged application release yields one @app.deployed@
-- event through the real planner, executor, journal and feed; a stopped,
-- repeated or provenance-only transaction yields none.
module EventsDeploymentSpec
  ( eventsDeploymentTests
  , World (..)
  , withWorld
  , deploy
  , deployWith
  , retire
  , resume
  , closeStopped
  , feedEntries
  , notes
  , notesBase
  , docs
  , releaseLog
  , notesScope
  , docsScope
  , binding
  , scopeWith
  , workload
  , history
  , assertConverged
  , checked
  , orFail
  )
where

import Data.Aeson qualified as Aeson
import Data.ByteString (ByteString)
import Data.Foldable (toList)
import Data.Generics.Labels ()
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Static.Types (StaticBuild (NoBuild), mkFilePathText)
import Nagare.Events.Deployment (deploymentKey, deploymentProducer)
import Nagare.Events.Envelope (encodeEnvelope, eventIdFor)
import Nagare.Events.Materialize (defaultBudget, enableFeed, materializeOnce)
import Nagare.Events.Read (FeedEntry, readPage, readRequest)
import Nagare.Events.Source (AppDeployment (..), DeploymentAction (..), DeploymentSubject (..), EventKind (AppDeployed), EventPayload (..), Evidence (..), MemberView (..), SourceInput (..), SourceItem (PublicCandidate), initialCheckpoint, payloadKind)
import Nagare.Events.Store (FeedStore, memoryObjectOps, newFeedStore)
import Nagare.Inventory.Actor (anonymousOperator)
import Nagare.Inventory.Adapter (Adapter (..), AdapterExecution (..), AdapterRegistry, PlannedOperation (..), RecoveryDecision (RecoveryLandedUnready), Settlement (SettledLanded), lookupAdapter, mkAdapterRegistry, observationMap, observeWithRegistry)
import Nagare.Inventory.Adapters.Kubernetes (KubernetesAdapterOps (..), KubernetesMutation (..), KubernetesState (..), mkKubernetesAdapter, unstamped)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute (CloseInput (..), TransactionResult (..), applyReviewed, closeTransaction, resumeTransaction)
import Nagare.Inventory.Journal (JournalEvent (..), OperationState (Completed), TransactionId, decodeJournalEvent, mkOperationId, mkTransactionId, operationIdText, reviewDigestOf)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.KubernetesReview (kubernetesSpecsFromReview)
import Nagare.Inventory.Plan
import Nagare.Inventory.Site (compileStaticSiteRollbackScope, compileStaticSiteScope)
import Nagare.Inventory.Store
import Nagare.Resource.Inventory (Declaration (..), Executor (KubernetesExecutor), ManagedResource, ResourceBundle (..), ScopeChange (ReplaceScope, RetireScope), ScopeDeclaration, ScopeSnapshot, composeInventory, declarationId, mkScopeDeclaration, mkScopeSnapshot, scopeBundles, scopeId)
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy (DataPolicy (Stateless), LifecyclePolicy (DeleteWhenUnreferenced), RetirementIntent (RetainResources), Sensitivity (Private))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Static.Deploy (DeployInputs (..), staticUrl)
import Nagare.Static.Release (StaticRelease (..), StaticReleaseLog (..), addRelease, emptyReleaseLog, extractReleaseLog, renderReleaseConfigMapWith)
import Nagare.Test.Support.Profiles (initProfile)
import Nagare.Test.Support.Site (baseSite)
import Test.Tasty
import Test.Tasty.HUnit

eventsDeploymentTests :: TestTree
eventsDeploymentTests =
  testGroup
    "Events.Deployment"
    [ testCase "a new release of a two-workload application is one event; rerunning it is none" $ withWorld $ \world -> do
        first' <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        assertConverged first'
        events <- published world
        map summary events @?= [(ApplicationSubject, DeployAction, "r1", Nothing, notesScope)]
        rerun <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        assertConverged rerun
        published world >>= (@?= events)
    , testCase "a later release names the previous one; a re-selection of a recorded release is a rollback" $ withWorld $ \world -> do
        _ <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        _ <- deploy world [notes (releaseLog ["r2", "r1"] "r2") "v2"]
        _ <- deploy world [notes (releaseLog ["r2", "r1"] "r1") "v1"]
        events <- published world
        map summary events
          @?= [ (ApplicationSubject, DeployAction, "r1", Nothing, notesScope)
              , (ApplicationSubject, DeployAction, "r2", Just "r1", notesScope)
              , (ApplicationSubject, RollbackAction, "r1", Just "r2", notesScope)
              ]
    , testCase "a workload change that keeps the release is no deployment event" $ withWorld $ \world -> do
        _ <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        changed <- deploy world [notes (releaseLog ["r1"] "r1") "v1-patched"]
        assertConverged changed
        events <- published world
        length events @?= 1
    , testCase "two subjects in one transaction are two events" $ withWorld $ \world -> do
        _ <- deploy world [notes (releaseLog ["r1"] "r1") "v1", docs (releaseLog ["d1"] "d1")]
        events <- published world
        map (\(_, _, release, _, scope) -> (release, scope)) (map summary events) @?= [("d1", docsScope), ("r1", notesScope)]
    , testCase "a stopped rollout announces nothing; its resume announces the release once, under the original identity" $ withWorld $ \world -> do
        writeIORef (world ^. #interruptNext) True
        stopped <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        transaction <- case stopped of
          StoppedAmbiguous token _ _ -> pure token
          other -> assertFailure ("expected the rollout to stop, got " <> show other) >> fail "stop"
        published world >>= (@?= [])
        resumed <- resume world transaction
        resumed @?= Converged transaction
        events <- published world
        map summary events @?= [(ApplicationSubject, DeployAction, "r1", Nothing, notesScope)]
        let expected = eventIdFor (binding ^. #identity) (either (error . T.unpack) id (deploymentKey transaction notesScope))
        map (^. #envelope . #eventId) events @?= [expected]
        -- Materializing again changes nothing.
        published world >>= (@?= events)
    , testCase "pruning recorded releases that keeps the current one is no deployment event" $ withWorld $ \world -> do
        _ <- deploy world [notes (releaseLog ["r2", "r1"] "r2") "v2"]
        pruned <- deploy world [notes (releaseLog ["r2"] "r2") "v2"]
        assertConverged pruned
        events <- published world
        map (\(_, _, release, _, _) -> release) (map summary events) @?= ["r2"]
    , testCase "a static site deploys through its compiler, and its reviewed rollback is a rollback event (M2)" $ withWorld $ \world -> do
        let v1 = siteRelease "v1" 1
            v2 = siteRelease "v2" 2
            logV1 = addRelease v1 emptyReleaseLog
            logV2 = addRelease v2 logV1
        first' <- deploy world [foundation, checked (compileStaticSiteScope (siteInputs "v1") foundationCluster foundationNamespace foundationImage Map.empty emptyReleaseLog v1 siteSource)]
        assertConverged first'
        _ <- deploy world [foundation, checked (compileStaticSiteScope (siteInputs "v2") foundationCluster foundationNamespace foundationImage Map.empty logV1 v2 siteSource)]
        rolled <- deploy world [foundation, checked (compileStaticSiteRollbackScope (siteInputs "v1") foundationCluster foundationNamespace foundationImage Map.empty logV2 v1 siteSource)]
        assertConverged rolled
        events <- published world
        map summary events
          @?= [ (SiteSubject, DeployAction, "v1", Nothing, siteScope)
              , (SiteSubject, DeployAction, "v2", Just "v1", siteScope)
              , (SiteSubject, RollbackAction, "v1", Just "v2", siteScope)
              ]
    , testCase "a standalone service's release is a service event (M2)" $ withWorld $ \world -> do
        let service = checked (mkScopeId Standalone "service-api")
        _ <- deploy world [scopeWith service [workload service "api" "s1", history service "api" (releaseLog ["s1"] "s1")]]
        events <- published world
        map summary events @?= [(ServiceSubject, DeployAction, "s1", Nothing, service)]
    , testCase "a site preview's scope announces nothing" $ withWorld $ \world -> do
        let preview = checked (mkScopeId Standalone "site-preview-demo-pr-1")
        _ <- deploy world [scopeWith preview [workload preview "web" "p1", history preview "release-history" (releaseLog ["p1"] "p1")]]
        published world >>= (@?= [])
    , testCase "an event carries no secret, environment or native payload" $ withWorld $ \world -> do
        _ <- deploy world [notes (releaseLog ["r1"] "r1") "v1"]
        events <- published world
        let encoded = mconcat [encodeEnvelope (entry ^. #envelope) | entry <- events]
        assertBool "the native workload leaked into the event" (not ("example.test/notes" `isInfix` encoded))
        assertBool "the release log leaked into the event" (not ("releases.json" `isInfix` encoded))
    , -- IR-70: the application owns members whose IDs name the standalone
      -- service that created them.
      testGroup
        "transferred members"
        [ testCase "each release of an application with transferred members is one event, proved by its own operations" $ withWorld $ \world -> do
            first' <- deploy world [handed application "r1" ["r1"], docs (releaseLog ["d1"] "d1")]
            transaction <- convergedTransaction first'
            events <- published world
            let (held, _) = unzip (snd' (handedMembers application "r1" ["r1"]))
            event <- case filter ((== application) . scopeOfEntry) events of
              [only] -> pure only
              other -> assertFailure ("expected one event, got " <> show (map summary other)) >> fail "event"
            summary event @?= (ApplicationSubject, DeployAction, "r1", Nothing, application)
            event ^. #envelope . #resource . #member @?= Just (fst (history former "hanmoto-ui" (releaseLog ["r1"] "r1")))
            expected <- completionDigest world transaction held
            readinessOf event @?= (expected, [expected])
            _ <- deploy world [handed application "r2" ["r2", "r1"]] >>= convergedTransaction
            later <- published world
            map summary (filter ((== application) . scopeOfEntry) later) @?= [(ApplicationSubject, DeployAction, "r1", Nothing, application), (ApplicationSubject, DeployAction, "r2", Just "r1", application)]
            _ <- deploy world [handed application "r2" ["r2", "r1"]] >>= convergedTransaction
            published world >>= (@?= later)
        , testCase "a transfer that keeps the release announces nothing; the next release names the previous one" $ withWorld $ \world -> do
            _ <- deploy world [handed former "r1" ["r1"]] >>= convergedTransaction
            _ <- transfer world (handed application "r1" ["r1"]) >>= convergedTransaction
            before <- published world
            map summary before @?= [(ServiceSubject, DeployAction, "r1", Nothing, former)]
            _ <- deploy world [handed application "r2" ["r2", "r1"]] >>= convergedTransaction
            after' <- published world
            map summary after' @?= [(ServiceSubject, DeployAction, "r1", Nothing, former), (ApplicationSubject, DeployAction, "r2", Just "r1", application)]
        , testCase "a transfer stopped and closed still gives the next release its previous one" $ withWorld $ \world -> do
            let kept = workload former "kept" "k1"
            _ <- deploy world [scopeWith former (kept : snd (handedMembers former "r1" ["r1"]))] >>= convergedTransaction
            writeIORef (world ^. #interruptNext) True
            let (_, members) = handedMembers application "r1" ["r1"]
                (formerScope, formerNative) = scopeWith former [kept]
                (applicationScope, applicationNative) = scopeWith application (members <> [workload application "extra" "x1"])
            stopped <- applyChanges world id (ReplaceScope applicationScope :| [ReplaceScope formerScope]) (applicationNative <> formerNative)
            token <- case stopped of
              StoppedAmbiguous token _ _ -> pure token
              other -> assertFailure ("expected the transfer to stop, got " <> show other) >> fail "stop"
            closeStopped world token
            _ <- deploy world [scopeWith application (snd (handedMembers application "r2" ["r2", "r1"]) <> [workload application "extra" "x1"])] >>= convergedTransaction
            events <- published world
            map summary events @?= [(ServiceSubject, DeployAction, "r1", Nothing, former), (ApplicationSubject, DeployAction, "r2", Just "r1", application)]
        , testCase "a stopped release announces nothing until it resumes" $ withWorld $ \world -> do
            writeIORef (world ^. #interruptNext) True
            stopped <- deploy world [handed application "r1" ["r1"]]
            token <- case stopped of
              StoppedAmbiguous token _ _ -> pure token
              other -> assertFailure ("expected the rollout to stop, got " <> show other) >> fail "stop"
            published world >>= (@?= [])
            resume world token >>= (@?= Converged token)
            events <- published world
            map summary events @?= [(ApplicationSubject, DeployAction, "r1", Nothing, application)]
        , testCase "the readiness proof covers each of the scope's operations once and no other's" readinessCoverage
        ]
    ]
  where
    isInfix needle haystack = T.isInfixOf needle (T.pack (show haystack))
    snd' (_, members) = members

-- | The proof of an application whose operations are its release log, a
-- workload, and one operation over two members it shares with another scope.
readinessCoverage :: Assertion
readinessCoverage = do
  readinessFor ["log", "web", "shared"] [] @?= [expected ["log", "web", "shared"]]
  assertBool "another scope's operation changed the proof" (readinessFor ["log", "web", "shared", "other"] [] == readinessFor ["log", "web", "shared", "other"] ["other"])
  assertBool "the workload's proof is not covered" (readinessFor ["log", "web", "shared"] [] /= readinessFor ["log", "web", "shared"] ["web"])
  assertBool "the shared operation's proof is not covered" (readinessFor ["log", "web", "shared"] [] /= readinessFor ["log", "web", "shared"] ["shared"])
  where
    transaction = checked (mkTransactionId "tx-readiness")
    operationNamed name = checked (mkOperationId ("op-" <> name))
    (logMember, (_, logBytes)) = historyFrom former application "hanmoto-ui" (releaseLog ["r1"] "r1")
    resourceNamed name = fst (workloadFrom former application name "t")
    proofOf changed name = contentDigest (if name `elem` changed then "changed" else "proof-of-" <> TE.encodeUtf8 name)
    expected names = contentDigest (checked (canonicalValue (Aeson.toJSON (Map.toAscList (Map.fromList [(operationIdText (operationNamed name), digestText (proofOf [] name)) | name <- names])))))
    readinessFor :: [Text] -> [Text] -> [ContentDigest]
    readinessFor completed changed =
      [ deployment ^. #readiness
      | PublicCandidate candidate <- (deploymentProducer ^. #produce) (input completed changed)
      , AppDeployedPayload deployment <- [candidate ^. #payload]
      ]
    input completed changed =
      SourceInput
        { context = binding ^. #identity
        , transaction
        , review = contentDigest "review"
        , payloadIdentity = "test"
        , baseRevisions = Map.empty
        , desiredRevisions = Map.singleton application (ScopeRevision (checked (mkScopeGeneration 1)) (contentDigest "revision"))
        , convergedBefore = Map.empty
        , operations =
            Map.fromList
              [ (operationNamed "log", logMember :| [])
              , (operationNamed "web", resourceNamed "web" :| [])
              , (operationNamed "shared", resourceNamed "worker" :| [resourceNamed "job"])
              , (operationNamed "other", resourceNamed "unrelated" :| [])
              ]
        , owners =
            Map.fromList
              [ (operationNamed "log", Set.singleton application)
              , (operationNamed "web", Set.singleton application)
              , (operationNamed "shared", Set.fromList [application, former])
              , (operationNamed "other", Set.singleton former)
              ]
        , steps = []
        , actor = anonymousOperator
        , source = Nothing
        , retained = Map.empty
        , collected = Map.empty
        , journal = [JournalEvent 1 index Nothing transaction (Just (operationNamed name)) (Completed (proofOf changed name)) "2027-01-01T00:00:00Z" "" Nothing Nothing | (index, name) <- zip [1 ..] completed]
        , members = Map.singleton logMember (MemberView application (operationNamed "log") (Just logBytes) Nothing)
        , scopes = Map.empty
        }

-- * Transferred members

-- | The application, and the standalone service that created its members.
application, former :: ScopeId
application = checked (mkScopeId Application "hanmoto-ui")
former = checked (mkScopeId Standalone "service-hanmoto-ui")

-- | The members under the former scope's IDs, held by @owner@.
handedMembers :: ScopeId -> Text -> [Text] -> (ScopeId, [(ResourceId, (ManagedResource, ByteString))])
handedMembers owner current' ids =
  ( owner
  ,
    [ workloadFrom former owner "web" current'
    , workloadFrom former owner "worker" "stable"
    , historyFrom former owner "hanmoto-ui" (releaseLog ids current')
    ]
  )

handed :: ScopeId -> Text -> [Text] -> (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
handed owner current' ids = uncurry scopeWith (handedMembers owner current' ids)

-- | Move the former scope's members into this one, in one reviewed transfer.
transfer :: World -> (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString)) -> IO TransactionResult
transfer world (scope, native) = applyChanges world id (ReplaceScope scope :| [RetireScope former RetainResources]) native

convergedTransaction :: TransactionResult -> IO TransactionId
convergedTransaction = \case
  Converged token -> pure token
  other -> assertFailure ("expected convergence, got " <> show other) >> fail "unreachable"

scopeOfEntry :: FeedEntry -> ScopeId
scopeOfEntry entry = entry ^. #envelope . #resource . #scope

-- | The event's own readiness, and the readiness its evidence names.
readinessOf :: FeedEntry -> (ContentDigest, [ContentDigest])
readinessOf entry = case entry ^. #envelope . #payload of
  AppDeployedPayload deployment -> (deployment ^. #readiness, [digest | Evidence "readiness" digest <- entry ^. #envelope . #evidence])
  other -> error ("not a deployment: " <> show other)

-- | The readiness digest of exactly these resources' operations, built here
-- from the review and the committed journal.
completionDigest :: World -> TransactionId -> [ResourceId] -> IO ContentDigest
completionDigest world transaction held = do
  review <- maybe (assertFailure "the transaction names no review" >> fail "review") pure (reviewDigestOf transaction)
  document <- reviewBundleDocument <$> (loadPublishedReview (world ^. #store) review >>= orFail)
  headValue <- readHead (world ^. #store) >>= orFail >>= maybe (assertFailure "no head" >> fail "head") pure
  events <- readJournalPrefix (world ^. #store) (headSequence headValue) >>= orFail >>= orFail . traverse decodeJournalEvent
  let operated = [plannedOperationId planned | entry <- reviewOperations document, let planned = reviewPlannedOperation entry, any (`elem` held) (toList (plannedResources planned))]
      proofs = Map.fromList [(operationIdText operation, digestText proof) | event <- events, eventTransaction event == transaction, Just operation <- [eventOperation event], operation `elem` operated, Completed proof <- [eventState event]]
  length operated @?= length held
  Map.size proofs @?= length held
  pure (contentDigest (checked (canonicalValue (Aeson.toJSON (Map.toAscList proofs)))))

-- * The world

data World = World
  { store :: !InventoryStore
  , feed :: !FeedStore
  , observed :: !(IORef (Map.Map ResourceId KubernetesState))
  , interruptNext :: !(IORef Bool)
  , natives :: !(IORef (Map.Map ResourceId (ManagedResource, ByteString)))
  }
  deriving stock (Generic)

withWorld :: (World -> Assertion) -> Assertion
withWorld action = do
  inventory <- newMemoryStore
  _ <- initializeStore inventory binding "client-events" >>= orFail
  _ <- seedInventoryHistory inventory (checked (composeInventory (snapshot Map.empty) (ReplaceScope (notesBase "v0") :| []))) >>= orFail
  feedStore <- memoryObjectOps >>= newFeedStore
  _ <- enableFeed feedStore binding "deployment-epoch" initialCheckpoint >>= orFail
  world <- World inventory feedStore <$> newIORef Map.empty <*> newIORef False <*> newIORef Map.empty
  action world

-- | Review the scopes against the accepted history and apply the review.
deploy :: World -> [(ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))] -> IO TransactionResult
deploy world = deployWith world id

-- | 'deploy', with the prepared review changed before it is published.
deployWith :: World -> (ReviewBundle -> ReviewBundle) -> [(ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))] -> IO TransactionResult
deployWith world amend scopes = applyChanges world amend (ReplaceScope (fst (headOf scopes)) :| map (ReplaceScope . fst) (drop 1 scopes)) (Map.unions (map snd scopes))
  where
    headOf = \case
      value : _ -> value
      [] -> error "no scope to deploy"

-- | Retire a scope, retaining its members.
retire :: World -> ScopeId -> IO TransactionResult
retire world scope = applyChanges world id (RetireScope scope RetainResources :| []) Map.empty

-- | Review these changes against the accepted history and apply the review.
applyChanges :: World -> (ReviewBundle -> ReviewBundle) -> NonEmpty ScopeChange -> Map.Map ResourceId (ManagedResource, ByteString) -> IO TransactionResult
applyChanges world amend changes native = do
  history <- loadInventoryHistory (world ^. #store) >>= orFail
  let candidate = checked (composeInventory (snapshot (historyAccepted history)) changes)
      selected = registry world native
  facts <- observeWithRegistry selected (requirementsByExecutor (observationRequirements candidate history)) >>= orFail
  -- Every accepted member a retirement leaves out is approved for retirement,
  -- and every one another scope now declares for transfer.
  let retiring = [owner | RetireScope owner _ <- toList changes]
      declaredBy = Map.fromList [(declarationId declared, scopeId scope) | ReplaceScope scope <- toList changes, bundle <- scopeBundles scope, declared <- bundle ^. #declarations]
      proposals =
        [ LifecycleProposal resource decision (lifecycleObservationDigest binding resource fact)
        | (owner, (_, scope)) <- Map.toAscList (historyAccepted history)
        , bundle <- scopeBundles scope
        , resource <- map declarationId (bundle ^. #declarations)
        , Just decision <-
            [ case Map.lookup resource declaredBy of
                Just holder -> if holder == owner then Nothing else Just ApproveTransfer
                Nothing -> if owner `elem` retiring then Just ApproveRetirement else Nothing
            ]
        , Just fact <- [Map.lookup resource (observationMap facts)]
        ]
  decisions <- if null proposals then pure noLifecycleDecisions else orFail (validateLifecycleDecisions candidate history facts proposals)
  proposal <- orFail (planChanges candidate decisions history facts)
  state <- readStoreSnapshot (world ^. #store) >>= orFail
  bundle <- amend <$> (prepareReview selected state proposal >>= orFail)
  _ <- publishReview (world ^. #store) bundle >>= orFail
  published' <- readStoreSnapshot (world ^. #store) >>= orFail
  reviewed <- orFail (verifyReview published' bundle)
  let bound = checked (kubernetesSpecsFromReview bundle)
  writeIORef (world ^. #natives) bound
  applyReviewed (world ^. #store) (registry world bound) reviewed >>= orFail

resume :: World -> TransactionId -> IO TransactionResult
resume world transaction = do
  bound <- readIORef (world ^. #natives)
  resumeTransaction (world ^. #store) (registry world bound) transaction >>= orFail

-- | Close a stopped transaction by per-operation proof, the interrupted
-- update having landed but never become ready, so resume cannot progress.
closeStopped :: World -> TransactionId -> Assertion
closeStopped world transaction = do
  bound <- readIORef (world ^. #natives)
  review <- maybe (assertFailure "the transaction names no review" >> fail "review") pure (reviewDigestOf transaction)
  let kubernetes = checked (lookupAdapter (registry world bound) KubernetesExecutor)
      landed = checked (mkAdapterRegistry [kubernetes {adapterRecover = \_ _ -> pure (RecoveryLandedUnready (checked (mkPhysicalIdentity "uid-landed"))), adapterSettle = Just (\_ _ -> pure (SettledLanded (checked (mkPhysicalIdentity "uid-landed"))))}])
  closed <- closeTransaction (world ^. #store) landed (CloseInput transaction review False Nothing)
  either (\errors -> assertFailure ("close refused: " <> show errors)) (const (pure ())) closed

-- | A fake Kubernetes API: every write lands; the next one, when armed, loses
-- its acknowledgement.
registry :: World -> Map.Map ResourceId (ManagedResource, ByteString) -> AdapterRegistry
registry world native = checked (mkAdapterRegistry [mkKubernetesAdapter native operations])
  where
    operations =
      KubernetesAdapterOps
        { kubernetesContext = binding ^. #identity
        , kubernetesObserveStamped = unstamped $ \identity -> Map.findWithDefault (KubernetesAbsent (contentDigest "absent")) identity <$> readIORef (world ^. #observed)
        , kubernetesMutateConditional = \mutation -> do
            modifyIORef'
              (world ^. #observed)
              (Map.insert (mutationResource mutation) (KubernetesPresent (checked (mkPhysicalIdentity ("uid-" <> resourceIdText (mutationResource mutation)))) "1" (Just (mutationResource mutation)) (mutationNativeDigest mutation)))
            interrupted <- readIORef (world ^. #interruptNext)
            if interrupted
              then writeIORef (world ^. #interruptNext) False >> pure (AdapterEffectAmbiguous "lost rollout acknowledgement")
              else pure AdapterEffectCompleted
        }

-- | Materialize everything committed so far and read the deployment events
-- back.
published :: World -> IO [FeedEntry]
published world = filter (\entry -> payloadKind (entry ^. #envelope . #payload) == AppDeployed) <$> feedEntries world

-- | Materialize everything committed so far and read the whole feed back.
feedEntries :: World -> IO [FeedEntry]
feedEntries world = do
  _ <- materializeOnce (world ^. #store) (world ^. #feed) binding defaultBudget (pure "2026-11-17T00:00:00Z") >>= orFail
  page <- readPage (world ^. #feed) binding readRequest >>= orFail
  pure (page ^. #entries)

summary :: FeedEntry -> (DeploymentSubject, DeploymentAction, Text, Maybe Text, ScopeId)
summary entry = case entry ^. #envelope . #payload of
  AppDeployedPayload deployment -> (deployment ^. #subject, deployment ^. #action, deployment ^. #release, deployment ^. #previousRelease, entry ^. #envelope . #resource . #scope)
  other -> error ("not a deployment: " <> show other)

assertConverged :: TransactionResult -> Assertion
assertConverged = \case
  Converged _ -> pure ()
  other -> assertFailure ("expected convergence, got " <> show other)

-- * Sites

siteScope :: ScopeId
siteScope = checked (mkScopeId Standalone "site-demo")

foundationScope :: ScopeId
foundationScope = checked (mkScopeId Platform "foundation")

foundationCluster, foundationNamespace, foundationImage :: ResourceId
foundationCluster = mintResourceId foundationScope (checked (mkLogicalKey "cluster")) (checked (mkName "resource"))
foundationNamespace = mintResourceId foundationScope (checked (mkLogicalKey "namespace")) (checked (mkName "resource"))
foundationImage = mintResourceId foundationScope (checked (mkLogicalKey "image")) (checked (mkName "publication"))

-- | The platform members a site depends on.
foundation :: (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
foundation =
  scopeWith
    foundationScope
    [ member foundationScope (checked (mkLogicalKey key)) (checked (mkName role)) (configMap ("foundation-" <> key))
    | (key, role) <- [("cluster", "resource"), ("namespace", "resource"), ("image", "publication")]
    ]
  where
    configMap name = Aeson.object ["apiVersion" Aeson..= ("v1" :: Text), "kind" Aeson..= ("ConfigMap" :: Text), "metadata" Aeson..= Aeson.object ["name" Aeson..= name, "namespace" Aeson..= ("nagare-system" :: Text)], "data" Aeson..= Aeson.object []]

siteInputs :: Text -> DeployInputs
siteInputs tag = DeployInputs (baseSite (NoBuild (checked (mkFilePathText "dist")))) tag "example.com" "." True initProfile

siteRelease :: Text -> Integer -> StaticRelease
siteRelease tag seconds =
  StaticRelease tag "demo" "personal" "us-west1-docker.pkg.dev/tan-nb-exp/nagare/demo" tag (staticUrl (baseSite (NoBuild (checked (mkFilePathText "dist")))) "example.com") Nothing (UTCTime (fromGregorian 2026 11 17) (fromInteger seconds))

siteSource :: SourceLocation
siteSource = SourceLocation "fixture" "static-site"

-- * Scopes

binding :: ContextBinding
binding = ContextBinding (checked (mkContextId "events-deploy")) (checked (mkName "project"))

notesScope, docsScope :: ScopeId
notesScope = checked (mkScopeId Application "notes")
docsScope = checked (mkScopeId Application "docs")

-- | The application before any release: its web workload only.
notesBase :: Text -> ScopeDeclaration
notesBase tag = fst (scopeWith notesScope [workload notesScope "web" tag])

-- | The notes application: a web and a worker workload and its release log.
notes :: StaticReleaseLog -> Text -> (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
notes logv tag = scopeWith notesScope [workload notesScope "web" tag, workload notesScope "worker" tag, history notesScope "notes" logv]

docs :: StaticReleaseLog -> (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
docs logv = scopeWith docsScope [workload docsScope "web" "d", history docsScope "docs" logv]

scopeWith :: ScopeId -> [(ResourceId, (ManagedResource, ByteString))] -> (ScopeDeclaration, Map.Map ResourceId (ManagedResource, ByteString))
scopeWith owner members =
  ( checked (mkScopeDeclaration owner [ResourceBundle [Managed managed | (_, (managed, _)) <- members] [] [] [] [] []])
  , Map.fromList members
  )

workload :: ScopeId -> Text -> Text -> (ResourceId, (ManagedResource, ByteString))
workload owner = workloadFrom owner owner

-- | A workload under the ID @minted@ gave it, held by @owner@.
workloadFrom :: ScopeId -> ScopeId -> Text -> Text -> (ResourceId, (ManagedResource, ByteString))
workloadFrom minted owner name tag =
  memberFrom minted owner (checked (mkLogicalKey name)) (checked (mkName "service")) $
    Aeson.object
      [ "apiVersion" Aeson..= ("serving.knative.dev/v1" :: Text)
      , "kind" Aeson..= ("Service" :: Text)
      , "metadata" Aeson..= Aeson.object ["name" Aeson..= (nameText (scopeName minted) <> "-" <> name), "namespace" Aeson..= ("personal" :: Text)]
      , "spec" Aeson..= Aeson.object ["template" Aeson..= Aeson.object ["spec" Aeson..= Aeson.object ["containers" Aeson..= [Aeson.object ["image" Aeson..= ("example.test/" <> nameText (scopeName minted) <> ":" <> tag)]]]]]
      ]

-- | The release log member, as the application compiler names it.
history :: ScopeId -> Text -> StaticReleaseLog -> (ResourceId, (ManagedResource, ByteString))
history owner = historyFrom owner owner

historyFrom :: ScopeId -> ScopeId -> Text -> StaticReleaseLog -> (ResourceId, (ManagedResource, ByteString))
historyFrom minted owner subject logv =
  memberFrom minted owner (checked (mkLogicalKey subject)) (checked (mkName "release-history")) $
    either error id (Aeson.eitherDecodeStrict (renderReleaseConfigMapWith "nagare-app-deployments-" subject "personal" logv))

member :: ScopeId -> LogicalKey -> Name -> Aeson.Value -> (ResourceId, (ManagedResource, ByteString))
member owner = memberFrom owner owner

memberFrom :: ScopeId -> ScopeId -> LogicalKey -> Name -> Aeson.Value -> (ResourceId, (ManagedResource, ByteString))
memberFrom minted owner key role value =
  let identity = mintResourceId minted key role
      cluster = mintResourceId minted (checked (mkLogicalKey "cluster")) (checked (mkName "cluster"))
      bytes = checked (canonicalValue value)
   in (identity, checked (bindKubernetesObject (KubernetesInput identity owner cluster value (contentDigest bytes) DeleteWhenUnreferenced Stateless Private (SourceLocation "fixture" (resourceIdText identity)))))

-- | A log of these release ids, newest first, with @current@ selected.
releaseLog :: [Text] -> Text -> StaticReleaseLog
releaseLog ids current' =
  (foldr (\(index, releaseId) logv -> addRelease (record index releaseId) logv) emptyReleaseLog (zip [0 :: Integer ..] (reverse ids))) {current = Just current'}
  where
    record index releaseId =
      StaticRelease releaseId "notes" "personal" "example.test/notes" releaseId "https://notes.example.test" Nothing (UTCTime (fromGregorian 2026 11 17) (fromInteger index))

snapshot :: Map.Map ScopeId (ScopeRevision, ScopeDeclaration) -> ScopeSnapshot
snapshot accepted = checked (mkScopeSnapshot binding (Map.map (\(revision, scope) -> (revisionGeneration revision, scope)) accepted) Map.empty)

checked :: (Show e) => Either e a -> a
checked = either (error . show) id

orFail :: (Show e) => Either e a -> IO a
orFail = either (\err -> assertFailure (show err) >> fail "unreachable") pure
