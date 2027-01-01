-- | ADR 26: closing a stopped transaction by per-operation proof. A scope in
-- which something took effect is kept; a scope in which nothing did reverts
-- to the review's base, with its own retained additions removed; a close whose
-- head release fails is completed by running close again.
module InventoryCloseSpec (inventoryCloseTests) where

import Control.Monad (forM_)
import Data.Either (isLeft)
import Data.Generics.Labels ()
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import InventoryObjectOpsSpec (fakeObjectOps)
import InventoryTransactionSpec (fixtureBinding, recordingRegistryWith)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapter
import Nagare.Inventory.Digest
import Nagare.Inventory.Execute
import Nagare.Inventory.Journal (TransactionId, mkTransactionId, transactionIdText)
import Nagare.Inventory.Lifecycle (decideRetirement)
import Nagare.Inventory.Plan
import Nagare.Inventory.Store
import Nagare.Inventory.Store.ObjectOps (GetOutcome (GetUnknown), ImmutableGet (ImmutableUnknown), ObjectName (..), ObjectOps (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (..))
import Nagare.Resource.Types
import Nagare.Test.World.Adversary
import Nagare.Test.World.Store (faultingObjectOps)
import Test.Tasty
import Test.Tasty.HUnit

inventoryCloseTests :: TestTree
inventoryCloseTests =
  testGroup
    "close by per-operation proof (ADR 26)"
    [ testCase "a landed update is kept, and a refused head release is completed by closing again" $ do
        -- A dry run counts the store writes up to the close's head release.
        writes <- landedClose id []
        assertBool "the close wrote to the store" (writes > 0)
        -- The same run refuses the release and its retries.
        _ <- landedClose id [(Boundary StorePutCall n, PutRefused) | n <- [writes .. writes + 3]]
        pure ()
    , testCase "a fixed payload settles a stage another payload planned, though the adapter changed and resume could progress (F139)" (crossPayloadClose (RecoveryLandedUnready (ok (mkPhysicalIdentity "landed-uid"))) (ClassLanded (ok (mkPhysicalIdentity "landed-uid"))))
    , testCase "a fixed payload that proves the effect complete settles it, since resume is refused across payloads (F139)" (crossPayloadClose (RecoveryProvedComplete (contentDigest "proof")) ClassCompleted)
    , testCase "a review in which nothing took effect reverts every changed scope and its retained additions" (revertedClose id)
    , testCase "close refuses while an operation is unproved, naming what would resolve it; an attested close then accepts nothing" unknownBlocks
    , testCase "an attestation file is strict" $ do
        let decode = decodeAttestation . TE.encodeUtf8
        decode "{\"version\":1,\"operator\":\"op\",\"reason\":\"why\",\"evidence\":[{\"note\":\"log\"}]}" @?= Right (Attestation "op" "why" [AttestedEvidence "log" Nothing])
        assertBool "unknown field" (isLeft (decode "{\"version\":1,\"operator\":\"op\",\"reason\":\"why\",\"evidence\":[],\"accept\":true}"))
        assertBool "empty operator" (isLeft (decode "{\"version\":1,\"operator\":\" \",\"reason\":\"why\",\"evidence\":[]}"))
        assertBool "version" (isLeft (decode "{\"version\":2,\"operator\":\"op\",\"reason\":\"why\",\"evidence\":[]}"))
    , testCase "closing a refused update keeps a created member owned and admits no update as never-started (H2)" (keepsCompletedEffects id)
    , testCase "abandoning a refused correction after a stop reverts to the correction's base (H1)" revertsToReviewBase
    , testCase "close refuses, retryably, while a never-started create's absence cannot be confirmed (F79)" unconfirmedAbsence
    , testCase "an abandon whose head release was refused is completed by repeating it (U1)" $ do
        writes <- abandonWithRefusedRelease []
        _ <- abandonWithRefusedRelease [(Boundary StorePutCall n, PutRefused) | n <- [writes .. writes + 3]]
        pure ()
    , -- IR-70: an ownership transfer keeps each resource's ID, so an ID names
      -- the scope that created it, not the one that owns it.
      testGroup
        "transferred members"
        [ testCase "a completed write on a transferred member keeps the application's revision" (keepsCompletedEffects (const former))
        , testCase "a landed update of a transferred member is kept through a refused head release" $ do
            writes <- landedClose (const former) []
            _ <- landedClose (const former) [(Boundary StorePutCall n, PutRefused) | n <- [writes .. writes + 3]]
            pure ()
        , testCase "nothing took effect on transferred members: both scopes revert, with the retirement's retained additions" (revertedClose (const former))
        , testCase "a stopped transfer keeps both scopes when only the new owner had an effect of its own" (stoppedTransfer NewOwnerEffect)
        , testCase "a stopped transfer keeps both scopes when only the former owner had an effect of its own" (stoppedTransfer FormerOwnerEffect)
        , testCase "a stopped transfer out of a retired scope leaves a head every command can read" (stoppedTransfer RetiredFormer)
        , testCase "a stopped transfer in which nothing took effect reverts both scopes" (stoppedTransfer NoOwnEffect)
        , testCase "a completed operation that spans two owners keeps both" spanningOperation
        , testCase "an unreadable owner refuses the close, which succeeds once it can be read" unreadableOwner
        , testCase "an attested close reads no ownership" attestedWithoutOwnership
        , testCase "a never-started create is planned again only for the owner and revision that proved it" neverStartedOwner
        ]
    ]

-- | Admit an update that lands but never becomes ready, stop, and close. With
-- no faults it returns the number of store writes the close made; with the
-- release refused, the first close fails and a repeated close completes it.
landedClose :: (ScopeId -> ScopeId) -> [(Boundary, Fault)] -> IO Int
landedClose minting releaseFaults = do
  adversary <- newAdversary releaseFaults
  base <- fakeObjectOps
  store <- newObjectStore (faultingObjectOps adversary base) fixtureBinding "close-test" Nothing >>= expectRight
  _ <- initializeStore store fixtureBinding "close-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      service digest = memberFrom (minting owner) owner cluster "service" digest
      -- Ordered after the update, so it never starts; close confirms its
      -- absence before admitting it as never-started (F79).
      extra = case memberFrom (minting owner) owner cluster "extra" "e1" of
        Managed value -> Managed (value {dependencies = [OrderedAfter (declarationId (service "v1"))]})
        other -> other
      landed = ok (mkPhysicalIdentity "landed-uid")
      registry =
        recordingRegistryWith
          (\_ _ -> pure (Right ()))
          (\operation _ -> pure (if plannedAction operation == UpdateResource then AdapterEffectAmbiguous "readiness wait timed out" else AdapterEffectCompleted))
          (\_ _ -> pure (RecoveryLandedUnready landed))
  _ <- converge store registry owner [service "v1"] [(declarationId (service "v1"), ConfirmedAbsent (contentDigest "absent"))]
  before <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  reviewed <- reviewFor store registry owner [service "v2", extra] [(declarationId (service "v2"), ObservedPresent landed), (declarationId extra, ConfirmedAbsent (contentDigest "absent"))]
  applied <- applyReviewed store registry reviewed >>= expectRight
  transaction <- case applied of
    StoppedAmbiguous tx _ _ -> pure tx
    other -> assertFailure ("the update did not stop: " <> show other) >> pure (error "unreachable")
  -- A recorded incarnation that close must leave alone.
  stopped <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  let incarnations = Map.singleton (declarationId (service "v1")) landed
  _ <- replaceHeadIfGenerationMatches store (Just (headGeneration stopped)) stopped {headGeneration = headGeneration stopped + 1, headIncarnations = incarnations} >>= expectRight
  let input = CloseInput transaction (reviewedDigest reviewed) False Nothing
      confirming = ok (mkAdapterRegistry [(ok (lookupAdapter registry KubernetesExecutor)) {adapterObserve = \resources -> pure (observationSet [(resource, ConfirmedAbsent (contentDigest "absent")) | resource <- resources])}])
  modifyIORef' adversary (\value -> value {storeArmed = True})
  closed <- closeTransaction store confirming input
  writes <- maybe 0 id . Map.lookup StorePutCall . counts <$> readIORef adversary
  record <- case (releaseFaults, closed) of
    ([], Right record) -> pure record
    ([], Left errors) -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")
    (_, Right _) -> assertFailure "the close succeeded although its head release was refused" >> pure (error "unreachable")
    (_, Left _) -> do
      -- The close was journalled; closing again only completes the release.
      closeTransaction store confirming input >>= either (\errors -> assertFailure ("the repeated close was refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  assertBool "classes" (all (`elem` Map.elems (closedClasses record)) [ClassLanded landed, ClassNeverStarted] && Map.size (closedClasses record) == 2)
  closedNeverStarted record @?= Set.singleton (declarationId extra)
  Map.elems (closedScopes record) @?= [KeepDesired]
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing
  headConverged after @?= headConverged before
  headIncarnations after @?= incarnations
  Map.lookup owner (headAccepted after) @?= Map.lookup owner (reviewDesiredRevisions (reviewedDocument reviewed))
  pure writes

-- | The first native tunnel run: the old payload's parser could never prove a landed update, and the
-- fixed payload is not the one that planned it. Only close can end it, and only across payloads.
crossPayloadClose :: RecoveryDecision -> OperationClass -> Assertion
crossPayloadClose decision expected = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "cross-payload" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      service digest = member owner cluster "service" digest
      landed = ok (mkPhysicalIdentity "landed-uid")
      registry =
        recordingRegistryWith
          (\_ _ -> pure (Right ()))
          (\operation _ -> pure (if plannedAction operation == UpdateResource then AdapterEffectAmbiguous "the old parser refused the answer" else AdapterEffectCompleted))
          (\_ _ -> pure decision)
  _ <- converge store registry owner [service "v1"] [(declarationId (service "v1"), ConfirmedAbsent (contentDigest "absent"))]
  reviewed <- reviewFor store registry owner [service "v2"] [(declarationId (service "v2"), ObservedPresent landed)]
  applied <- applyReviewed store registry reviewed >>= expectRight
  transaction <- case applied of
    StoppedAmbiguous tx _ _ -> pure tx
    other -> assertFailure ("the update did not stop: " <> show other) >> pure (error "unreachable")
  let base = ok (lookupAdapter registry KubernetesExecutor)
      fixed = ok (mkAdapterRegistry [base {adapterVersion = adapterVersion base <> "-fixed"}])
      input = CloseInput transaction (reviewedDigest reviewed) False Nothing
  closeTransaction store fixed input >>= \case
    Left errors -> assertBool (show errors) (any ((== "adapter-version") . admissionErrorCode) (NE.toList errors))
    Right _ -> assertFailure "a changed adapter closed under its own payload's rule"
  record <- closeTransactionWith ClosesAcrossPayloads store fixed input >>= either (\errors -> assertFailure (show (NE.toList errors)) >> pure (error "unreachable")) pure
  assertBool "the update is settled" (expected `elem` Map.elems (closedClasses record))
  Map.elems (closedScopes record) @?= [KeepDesired]
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing

-- | A changed scope whose update was refused at preflight (never started) and
-- a retired scope with retention proofs: nothing took effect, so both revert to
-- the review's base and the retirement's retained additions are removed (H1,
-- H3).
revertedClose :: (ScopeId -> ScopeId) -> Assertion
revertedClose minting = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "revert-test" >>= expectRight
  let web = ok (mkScopeId Application "web")
      jobs = ok (mkScopeId Application "jobs")
      cluster scope = mintResourceId scope (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      service digest = memberFrom (minting web) web (cluster web) "service" digest
      worker = memberFrom (minting jobs) jobs (cluster jobs) "worker" "w1"
      present = ObservedPresent (ok (mkPhysicalIdentity "uid"))
      recording =
        recordingRegistryWith
          (\operation _ -> pure (if plannedAction operation == UpdateResource then Left "refused before any effect" else Right ()))
          (\_ _ -> pure AdapterEffectCompleted)
          (\_ _ -> pure RecoverySafeToRetry)
      -- Admission re-observes the retained worker.
      registry = ok (mkAdapterRegistry [(ok (lookupAdapter recording KubernetesExecutor)) {adapterObserve = \resources -> pure (observationSet [(resource, present) | resource <- resources])}])
  _ <- converge store registry web [service "v1"] [(declarationId (service "v1"), ConfirmedAbsent (contentDigest "absent"))]
  _ <- converge store registry jobs [worker] [(declarationId worker, ConfirmedAbsent (contentDigest "absent"))]
  before <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  -- One review updates web (refused) and retires jobs (retained).
  history <- loadInventoryHistory store >>= expectRight
  let accepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding accepted (historyReservations history))) (ReplaceScope (scopeOf web [service "v2"]) :| [RetireScope jobs RetainResources]))
      facts = ok (observationSet [(declarationId (service "v2"), present), (declarationId worker, present)])
  planning <- loadInventoryPlanningHistory store candidate >>= expectRight
  proposal <- expectRight (decideRetirement candidate planning facts >>= \decisions -> planChanges candidate decisions planning facts)
  reviewed <- publishReviewed store registry proposal
  assertBool "the review retains the retired worker" (Map.member (declarationId worker) (reviewRetentions (reviewedDocument reviewed)))
  applied <- applyReviewed store registry reviewed
  transaction <- case applied of
    Left _ -> do
      admitted <- readHead store >>= expectRight
      maybe (assertFailure "the review was not admitted" >> pure (error "unreachable")) (pure . ok . mkTransactionId) (admitted >>= headActiveTransaction)
    Right (StoppedFailed tx _ _) -> pure tx
    Right (StoppedAmbiguous tx _ _) -> pure tx
    Right other -> assertFailure ("the refused update did not stop: " <> show other) >> pure (error "unreachable")
  admitted <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  assertBool "admission retained the worker" (Map.member (declarationId worker) (headRetained admitted))
  record <- closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  Map.elems (closedScopes record) @?= [RevertTo (Map.lookup jobs (headAccepted before)), RevertTo (Map.lookup web (headAccepted before))]
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing
  headAccepted after @?= headAccepted before
  headRetained after @?= headRetained before
  headConverged after @?= headConverged before

-- | An ambiguous update whose adapter cannot settle it: close refuses and the
-- transaction stays active.
unknownBlocks :: Assertion
unknownBlocks = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "unknown-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      service digest = member owner cluster "service" digest
      registry =
        recordingRegistryWith
          (\_ _ -> pure (Right ()))
          (\operation _ -> pure (if plannedAction operation == UpdateResource then AdapterEffectAmbiguous "provider unreachable" else AdapterEffectCompleted))
          (\_ _ -> pure (RecoveryUnresolved "the provider cannot be observed"))
  _ <- converge store registry owner [service "v1"] [(declarationId (service "v1"), ConfirmedAbsent (contentDigest "absent"))]
  reviewed <- reviewFor store registry owner [service "v2"] [(declarationId (service "v2"), ObservedPresent (ok (mkPhysicalIdentity "uid")))]
  transaction <-
    applyReviewed store registry reviewed >>= expectRight >>= \case
      StoppedAmbiguous tx _ _ -> pure tx
      other -> assertFailure ("the update did not stop: " <> show other) >> pure (error "unreachable")
  closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= \case
    Left errors -> assertBool ("unexpected refusal: " <> show (NE.toList errors)) (any ((== "unknown-operation") . admissionErrorCode) (NE.toList errors))
    Right record -> assertFailure ("an unproved operation was closed: " <> show record)
  stuck <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction stuck @?= Just (transactionIdText transaction)
  -- §5 (E's U2): the operator attests, and the close accepts nothing.
  let attestation = Attestation "operator@example.test" "the provider's change log shows no write" [AttestedEvidence "provider audit log export" Nothing]
      attested = CloseInput transaction (reviewedDigest reviewed) False (Just attestation)
  record <- closeTransaction store registry attested >>= either (\errors -> assertFailure ("attested close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  closedAttestation record @?= Just attestation
  Map.elems (closedScopes record) @?= [KeepDesired]
  closedNeverStarted record @?= mempty
  closed <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction closed @?= Nothing
  headAccepted closed @?= headAccepted stuck
  headConverged closed @?= headConverged stuck
  headRetained closed @?= headRetained stuck
  headIncarnations closed @?= headIncarnations stuck
  -- Repeating it only completes the release.
  closeTransaction store registry attested >>= either (\errors -> assertFailure ("repeated close refused: " <> show (NE.toList errors))) (@?= record)

-- | H2: a review creates one member and then has its dependent update refused
-- before any effect. The legacy abandon reset the scope to its converged
-- revision and disowned the created member; close keeps the review's desired
-- revision because something took effect.
keepsCompletedEffects :: (ScopeId -> ScopeId) -> Assertion
keepsCompletedEffects minting = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "h2-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      settings digest = memberFrom (minting owner) owner cluster "settings" digest
      created = memberFrom (minting owner) owner cluster "created" "c1"
      dependent digest = case settings digest of
        Managed value -> Managed (value {dependencies = [OrderedAfter (declarationId created)]})
        other -> other
      registry = refusingUpdates
  _ <- converge store registry owner [settings "v1"] [(declarationId (settings "v1"), ConfirmedAbsent (contentDigest "absent"))]
  reviewed <- reviewFor store registry owner [dependent "v2", created] [(declarationId (settings "v1"), ObservedPresent (ok (mkPhysicalIdentity "settings-uid"))), (declarationId created, ConfirmedAbsent (contentDigest "absent"))]
  before <- currentHead store
  transaction <- stoppedTransaction store registry reviewed
  -- Every operation is proved, so an attestation has nothing to decide.
  let unneeded = Attestation "operator@example.test" "unneeded" []
  closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False (Just unneeded)) >>= \case
    Left errors -> map admissionErrorCode (NE.toList errors) @?= ["attestation-unneeded"]
    Right record -> assertFailure ("an attestation overrode the proof: " <> show record)
  -- Every target reads absent at close, yet the refused update is no
  -- never-started create, so nothing may be replanned as one.
  let absent = ok (mkAdapterRegistry [(ok (lookupAdapter registry KubernetesExecutor)) {adapterObserve = \resources -> pure (observationSet [(resource, ConfirmedAbsent (contentDigest "absent")) | resource <- resources])}])
  record <- closeTransaction store absent (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  closedNeverStarted record @?= mempty
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing
  Map.elems (closedScopes record) @?= [KeepDesired]
  headConverged after @?= headConverged before
  Map.lookup owner (headAccepted after) @?= Map.lookup owner (reviewDesiredRevisions (reviewedDocument reviewed))

-- | The scope that created the transferred members, before an application
-- took them over.
former :: ScopeId
former = ok (mkScopeId Standalone "service-web")

data OwnEffect = NewOwnerEffect | FormerOwnerEffect | NoOwnEffect | RetiredFormer
  deriving stock (Eq, Show)

-- | A review moves @config@ from the former owner to the application, and its
-- verification never starts because the application's own update is refused.
-- Whichever side had an effect, the two scopes share one disposition, so the
-- head that results owns @config@ exactly once.
stoppedTransfer :: OwnEffect -> Assertion
stoppedTransfer effect = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "transfer-close" >>= expectRight
  (before, reviewed, transaction, config) <- transferThatStops store refusingUpdates effect
  record <- closeTransaction store refusingUpdates (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  [cls | entry <- reviewOperations (reviewedDocument reviewed), let { operation = reviewPlannedOperation entry }, plannedAction operation == VerifyResource, config `elem` NE.toList (plannedResources operation), Just cls <- [Map.lookup (plannedOperationId operation) (closedClasses record)]] @?= [ClassNeverStarted]
  after <- currentHead store
  headActiveTransaction after @?= Nothing
  headConverged after @?= (if effect == RetiredFormer then Map.delete former else id) (headConverged before)
  headAccepted after @?= (if effect == NoOwnEffect then headAccepted before else reviewDesiredRevisions (reviewedDocument reviewed))
  ownersOfMember store config >>= (@?= [if effect == NoOwnEffect then former else ok (mkScopeId Application "web")])

-- | Converge both scopes, then apply the transfer until it stops. Returns the
-- head before the review, the review, its transaction and the moved member.
transferThatStops :: InventoryStore -> AdapterRegistry -> OwnEffect -> IO (HeadManifest, ReviewedPlan, TransactionId, ResourceId)
transferThatStops store closing effect = do
  let -- Admission re-observes what a retirement retains.
      registry = ok (mkAdapterRegistry [(ok (lookupAdapter closing KubernetesExecutor)) {adapterObserve = \resources -> pure (observationSet [(resource, present) | resource <- resources])}])
      web = ok (mkScopeId Application "web")
      cluster = mintResourceId former (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      absent = ConfirmedAbsent (contentDigest "absent")
      present = ObservedPresent (ok (mkPhysicalIdentity "uid"))
      after' earlier = \case
        Managed value -> Managed (value {dependencies = map (OrderedAfter . declarationId) earlier})
        other -> other
      settings digest = member web cluster "settings" digest
      config owner = after' [settings "v1"] (memberFrom former owner cluster "config" "c1")
      kept = member former cluster "kept" "k1"
      created owner = member owner cluster "created" "n1"
      webMembers = case effect of
        NewOwnerEffect -> [after' [created web] (settings "v2"), created web, config web]
        FormerOwnerEffect -> [after' [created former] (settings "v2"), config web]
        NoOwnEffect -> [settings "v2", config web]
        RetiredFormer -> [after' [created web] (settings "v2"), created web, config web]
      formerMembers = case effect of
        FormerOwnerEffect -> [kept, created former]
        _ -> [kept]
      desired = webMembers <> formerMembers
      approve resource decision = LifecycleProposal (declarationId resource) decision (lifecycleObservationDigest fixtureBinding (declarationId resource) present)
      (formerChange, retirements) = case effect of
        RetiredFormer -> (RetireScope former RetainResources, [approve kept ApproveRetirement])
        _ -> (ReplaceScope (scopeOf former formerMembers), [])
  _ <- converge store registry web [settings "v1"] [(declarationId (settings "v1"), absent)]
  _ <- converge store registry former [config former, kept] [(declarationId (config former), absent), (declarationId kept, absent)]
  before <- currentHead store
  reviewed <-
    reviewChanges
      store
      registry
      (ReplaceScope (scopeOf web webMembers) :| [formerChange])
      (approve (config web) ApproveTransfer : retirements)
      [(identity, if identity `elem` map declarationId [created web, created former] then absent else present) | identity <- map declarationId desired]
  transaction <- stoppedTransaction store registry reviewed
  pure (before, reviewed, transaction, declarationId (config web))

-- | A store whose reads of the objects the cell names fail, as an
-- unreachable bucket's do.
withUnreadable :: IORef [ContentDigest] -> Text -> IO InventoryStore
withUnreadable hidden name = do
  base <- fakeObjectOps
  let unreadable (ObjectName key) = any (\digest -> digestText digest `T.isInfixOf` key) <$> readIORef hidden
      wrapped =
        base
          { getObject = \key -> unreadable key >>= \gone -> if gone then pure (GetUnknown "injected: unreadable") else getObject base key
          , getImmutableObject = \key -> unreadable key >>= \gone -> if gone then pure (ImmutableUnknown "injected: unreadable") else getImmutableObject base key
          }
  store <- newObjectStore wrapped fixtureBinding name Nothing >>= expectRight
  _ <- initializeStore store fixtureBinding name >>= expectRight
  pure store

-- | The base revision the transfer replaced cannot be read, so close cannot
-- tell which scopes the member moved between. It refuses and changes nothing.
unreadableOwner :: Assertion
unreadableOwner = do
  hidden <- newIORef []
  store <- withUnreadable hidden "unreadable-owner"
  (before, reviewed, transaction, _) <- transferThatStops store refusingUpdates NewOwnerEffect
  stopped <- currentHead store
  let input = CloseInput transaction (reviewedDigest reviewed) False Nothing
  writeIORef hidden (map revisionDigest (Map.elems (headAccepted before)))
  closeTransaction store refusingUpdates input >>= \case
    Left errors -> map admissionErrorCode (NE.toList errors) @?= ["ownership-evidence"]
    Right record -> assertFailure ("close decided without its evidence: " <> show (closedScopes record))
  refused <- currentHead store
  (headActiveTransaction refused, headAccepted refused) @?= (Just (transactionIdText transaction), headAccepted stopped)
  writeIORef hidden []
  _ <- closeTransaction store refusingUpdates input >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  after <- currentHead store
  (headActiveTransaction after, headAccepted after) @?= (Nothing, headAccepted stopped)

-- | An operator's attested close keeps every scope, so evidence it does not
-- use cannot block the last exit.
attestedWithoutOwnership :: Assertion
attestedWithoutOwnership = do
  hidden <- newIORef []
  store <- withUnreadable hidden "attested-owner"
  let registry =
        recordingRegistryWith
          (\_ _ -> pure (Right ()))
          (\operation _ -> pure (if plannedAction operation == UpdateResource then AdapterEffectAmbiguous "provider unreachable" else AdapterEffectCompleted))
          (\_ _ -> pure (RecoveryUnresolved "the provider cannot be observed"))
  (before, reviewed, transaction, _) <- transferThatStops store registry RetiredFormer
  stopped <- currentHead store
  writeIORef hidden (map revisionDigest (Map.elems (headAccepted before)))
  let attestation = Attestation "operator@example.test" "the provider's change log shows no write" [AttestedEvidence "provider audit log export" Nothing]
  record <- closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False (Just attestation)) >>= either (\errors -> assertFailure ("attested close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  Map.elems (closedScopes record) @?= [KeepDesired, KeepDesired]
  after <- currentHead store
  (headActiveTransaction after, headAccepted after) @?= (Nothing, headAccepted stopped)

-- | One write completes and a durable create after a refused update never
-- starts. Its absence lets the next plan of the owning application create it;
-- the scope its ID names cannot use that proof, nor can another revision.
neverStartedOwner :: Assertion
neverStartedOwner = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "never-started-owner" >>= expectRight
  let web = ok (mkScopeId Application "web")
      cluster = mintResourceId former (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      absent = ConfirmedAbsent (contentDigest "absent")
      present = ObservedPresent (ok (mkPhysicalIdentity "uid"))
      held role digest earlier = case memberFrom former web cluster role digest of
        Managed value -> Managed (value {dependencies = map (OrderedAfter . declarationId) earlier})
        other -> other
      settings digest = held "settings" digest
      created = held "created" "n1" []
      changed = settings "v2" [created]
      volume = case held "volume" "d1" [changed] of
        Managed value -> Managed (value {dataPolicy = Durable (RecoveryIntent (ok (mkName "volume")) (mkSecretRef (ok (mkName "volume-key")) (ok (mkName "v1")) :| []))})
        other -> other
      registry = refusingUpdates
  _ <- converge store registry web [settings "v1" []] [(declarationId changed, absent)]
  _ <- converge store registry former [member former cluster "kept" "k1"] [(declarationId (member former cluster "kept" "k1"), absent)]
  reviewed <- reviewFor store registry web [created, changed, volume] [(declarationId created, absent), (declarationId changed, present), (declarationId volume, absent)]
  transaction <- stoppedTransaction store registry reviewed
  record <- closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  closedNeverStarted record @?= Set.singleton (declarationId volume)
  again <- reviewFor store registry web [created, changed, volume] [(declarationId created, present), (declarationId changed, present), (declarationId volume, absent)]
  [plannedAction operation | entry <- reviewOperations (reviewedDocument again), let { operation = reviewPlannedOperation entry }, declarationId volume `elem` NE.toList (plannedResources operation)] @?= [CreateResource]
  history <- loadInventoryHistory store >>= expectRight
  let current = historyHead history
      unstarted selected headValue = loadUnstartedApplicationCreates store (Set.fromList selected) (history {historyHead = headValue}) >>= expectRight
      unconverged = current {headConverged = Map.empty}
      laterRevision = current {headAccepted = Map.adjust (\revision -> revision {revisionGeneration = ok (mkScopeGeneration 99)}) web (headAccepted current)}
  unstarted [web] current >>= (@?= Set.singleton (declarationId volume))
  unstarted [former] unconverged >>= (@?= mempty)
  unstarted [web] laterRevision >>= (@?= mempty)
  unstarted [web] (current {headAccepted = Map.delete web (headAccepted current), headConverged = Map.empty}) >>= (@?= mempty)

-- | One declared operation writes members of two changed scopes and
-- completes; a later update in one of them is refused. Both had an effect.
spanningOperation :: Assertion
spanningOperation = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "spanning-close" >>= expectRight
  let web = ok (mkScopeId Application "web")
      jobs = ok (mkScopeId Application "jobs")
      cluster = mintResourceId former (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      absent = ConfirmedAbsent (contentDigest "absent")
      present = ObservedPresent (ok (mkPhysicalIdentity "uid"))
      page = memberFrom former web cluster "page" "p1"
      worker = memberFrom former jobs cluster "worker" "w1"
      task = mintResourceId former (ok (mkLogicalKey "task")) (ok (mkName "task"))
      settings digest earlier = case memberFrom former web cluster "settings" digest of
        Managed value -> Managed (value {dependencies = map OrderedAfter earlier})
        other -> other
      spanning = DeclaredOperation task (declarationId page :| [declarationId worker]) [] VerifyBeforeRetry SchemaMigration
      webScope = ok (mkScopeDeclaration web [ResourceBundle [page, settings "v2" [task]] [] [] [] [spanning] []])
      registry = refusingUpdates
  _ <- converge store registry web [page, settings "v1" []] [(declarationId page, absent), (declarationId (settings "v1" []), absent)]
  _ <- converge store registry jobs [worker] [(declarationId worker, absent)]
  before <- currentHead store
  reviewed <-
    reviewChanges
      store
      registry
      (ReplaceScope webScope :| [ReplaceScope (withScopeOverrides (Map.singleton "revision" "2") (scopeOf jobs [worker]))])
      []
      [(identity, present) | identity <- map declarationId [page, worker, settings "v1" []]]
  transaction <- stoppedTransaction store registry reviewed
  record <- closeTransaction store registry (CloseInput transaction (reviewedDigest reviewed) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  closedScopes record @?= Map.fromList [(web, KeepDesired), (jobs, KeepDesired)]
  after <- currentHead store
  assertBool "both scopes changed" (headAccepted after /= headAccepted before)
  headAccepted after @?= reviewDesiredRevisions (reviewedDocument reviewed)

-- | The scopes whose accepted declaration holds a resource, recomposed from
-- the head.
ownersOfMember :: InventoryStore -> ResourceId -> IO [ScopeId]
ownersOfMember store resource = do
  history <- loadInventoryHistory store >>= expectRight
  declared <- expectRight (composedDeclarations (Map.map snd (historyAccepted history)))
  pure [managed ^. #owner | Managed managed <- declared, managed ^. #identity == resource]

currentHead :: InventoryStore -> IO HeadManifest
currentHead store = readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure

-- | F79, ADR 26 (missing access is an error, not evidence): a never-started
-- create is admitted to the never-started set only when its absence is
-- confirmed. An unreadable target refuses close with a named reason and
-- leaves the transaction open to close again; it never drops the member.
unconfirmedAbsence :: Assertion
unconfirmedAbsence = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "f79-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      first' = member owner cluster "first" "f1"
      second = case member owner cluster "second" "s1" of
        Managed value -> Managed (value {dependencies = [OrderedAfter (declarationId first')]})
        other -> other
      refusingCreates =
        recordingRegistryWith
          (\operation _ -> pure (if plannedAction operation == CreateResource then Left "refused before any effect" else Right ()))
          (\_ _ -> pure AdapterEffectCompleted)
          (\_ _ -> pure RecoverySafeToRetry)
      observing facts = ok (mkAdapterRegistry [(ok (lookupAdapter refusingCreates KubernetesExecutor)) {adapterObserve = facts}])
      absentFact = ConfirmedAbsent (contentDigest "absent")
  reviewed <- reviewFor store refusingCreates owner [first', second] [(declarationId first', absentFact), (declarationId second, absentFact)]
  transaction <- stoppedTransaction store refusingCreates reviewed
  let input = CloseInput transaction (reviewedDigest reviewed) False Nothing
  forM_
    [ \resources -> pure (observationSet [(resource, ObservationUnavailable "injected: read timed out") | resource <- resources])
    , \_ -> pure (Left "injected: cluster unreachable")
    ]
    $ \unreadable -> do
      closeTransaction store (observing unreadable) input >>= \case
        -- One named refusal for each member whose absence is unread.
        Left errors -> map admissionErrorCode (NE.toList errors) @?= ["absence-unconfirmed", "absence-unconfirmed"]
        Right record -> assertFailure ("close dropped an unconfirmed member: " <> show (closedNeverStarted record))
      open <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
      headActiveTransaction open @?= Just (transactionIdText transaction)
  -- Once every target reads definitely, close admits only what is absent:
  -- an object present at a never-started create's address keeps it out.
  let readable resources = pure (observationSet [(resource, if resource == declarationId second then ObservedForeign (ok (mkPhysicalIdentity "foreign-uid")) else absentFact) | resource <- resources])
  record <- closeTransaction store (observing readable) input >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  closedNeverStarted record @?= Set.singleton (declarationId first')

-- | H1: a stop leaves a scope accepted at its first review's desired
-- revision; a correction's update is then refused. The legacy abandon reset
-- the scope to its converged revision, past the stop; close reverts it to the
-- correction's base.
revertsToReviewBase :: Assertion
revertsToReviewBase = do
  store <- newMemoryStore
  _ <- initializeStore store fixtureBinding "h1-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      settings digest = member owner cluster "settings" digest
      first' = refusingUpdates
  _ <- converge store first' owner [settings "v1"] [(declarationId (settings "v1"), ConfirmedAbsent (contentDigest "absent"))]
  -- A review whose update is refused and closed with nothing taking effect
  -- would revert; instead stop the first change with a landed update so the
  -- scope stays accepted at its desired revision without converging.
  let landed = ok (mkPhysicalIdentity "landed-uid")
      landing =
        recordingRegistryWith
          (\_ _ -> pure (Right ()))
          (\operation _ -> pure (if plannedAction operation == UpdateResource then AdapterEffectAmbiguous "readiness wait timed out" else AdapterEffectCompleted))
          (\_ _ -> pure (RecoveryLandedUnready landed))
  stopped <- reviewFor store landing owner [settings "v2"] [(declarationId (settings "v1"), ObservedPresent landed)]
  stoppedTx <- stoppedTransaction store landing stopped
  _ <- closeTransaction store landing (CloseInput stoppedTx (reviewedDigest stopped) False Nothing) >>= either (\errors -> assertFailure ("close refused: " <> show (NE.toList errors)) >> pure (error "unreachable")) pure
  afterStop <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  -- The correction's update is refused before any effect, then abandoned.
  correction <- reviewFor store first' owner [settings "v3"] [(declarationId (settings "v1"), ObservedPresent landed)]
  transaction <- stoppedTransaction store first' correction
  abandonRefused store first' correction transaction UpdateResource
  after <- readHead store >>= expectRight >>= maybe (assertFailure "head missing" >> pure (error "unreachable")) pure
  headActiveTransaction after @?= Nothing
  Map.lookup owner (headAccepted after) @?= Map.lookup owner (headAccepted afterStop)

-- | U1: the legacy abandon journalled its decision before its head release; a
-- refused release then left no command that could end the transaction. A
-- repeated abandon (now a close) completes it. With no faults it returns the
-- store writes the abandon made.
abandonWithRefusedRelease :: [(Boundary, Fault)] -> IO Int
abandonWithRefusedRelease releaseFaults = do
  adversary <- newAdversary releaseFaults
  base <- fakeObjectOps
  store <- newObjectStore (faultingObjectOps adversary base) fixtureBinding "u1-test" Nothing >>= expectRight
  _ <- initializeStore store fixtureBinding "u1-test" >>= expectRight
  let owner = ok (mkScopeId Application "web")
      cluster = mintResourceId owner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
      settings digest = member owner cluster "settings" digest
      registry = refusingUpdates
      present = [(declarationId (settings "v1"), ObservedPresent (ok (mkPhysicalIdentity "settings-uid")))]
  _ <- converge store registry owner [settings "v1"] [(declarationId (settings "v1"), ConfirmedAbsent (contentDigest "absent"))]
  reviewed <- reviewFor store registry owner [settings "v2"] present
  transaction <- stoppedTransaction store registry reviewed
  operation <- case [plannedOperationId (reviewPlannedOperation entry) | entry <- reviewOperations (reviewedDocument reviewed)] of
    [selected] -> pure selected
    other -> assertFailure ("expected one operation, found " <> show other) >> pure (error "unreachable")
  let decision = OperatorRecoveryInput transaction operation (reviewedDigest reviewed) AbandonRefusedOperation
  modifyIORef' adversary (\value -> value {storeArmed = True})
  first' <- recordOperatorRecovery store registry decision False
  writes <- maybe 0 id . Map.lookup StorePutCall . counts <$> readIORef adversary
  case (releaseFaults, first') of
    ([], Left errors) -> assertFailure ("abandon refused: " <> show (NE.toList errors))
    (_ : _, Right ()) -> assertFailure "the abandon succeeded although its head release was refused"
    (_ : _, Left _) -> recordOperatorRecovery store registry decision False >>= either (\errors -> assertFailure ("the repeated abandon was refused: " <> show (NE.toList errors))) pure
    _ -> pure ()
  after <- readHead store >>= expectRight
  (after >>= headActiveTransaction) @?= Nothing
  pure writes

-- | Updates are refused at preflight, before any effect; everything else
-- completes.
refusingUpdates :: AdapterRegistry
refusingUpdates =
  recordingRegistryWith
    (\operation _ -> pure (if plannedAction operation == UpdateResource then Left "refused before any effect" else Right ()))
    (\_ _ -> pure AdapterEffectCompleted)
    (\_ _ -> pure RecoverySafeToRetry)

stoppedTransaction :: InventoryStore -> AdapterRegistry -> ReviewedPlan -> IO TransactionId
stoppedTransaction store registry reviewed = do
  _ <- applyReviewed store registry reviewed
  current <- readHead store >>= expectRight
  maybe (assertFailure "the review did not stop with an active transaction" >> pure (error "unreachable")) (pure . ok . mkTransactionId) (current >>= headActiveTransaction)

-- | The legacy abandon-refused-operation decision for the operation with the
-- given action, as an operator's saved decision file names it.
abandonRefused :: InventoryStore -> AdapterRegistry -> ReviewedPlan -> TransactionId -> OperationAction -> Assertion
abandonRefused store registry reviewed transaction action = do
  operation <- case [plannedOperationId (reviewPlannedOperation entry) | entry <- reviewOperations (reviewedDocument reviewed), plannedAction (reviewPlannedOperation entry) == action] of
    [selected] -> pure selected
    other -> assertFailure ("expected one operation, found " <> show other) >> pure (error "unreachable")
  recordOperatorRecovery store registry (OperatorRecoveryInput transaction operation (reviewedDigest reviewed) AbandonRefusedOperation) False
    >>= either (\errors -> assertFailure ("abandon refused: " <> show (NE.toList errors))) pure

-- Fixtures ---------------------------------------------------------------

converge :: InventoryStore -> AdapterRegistry -> ScopeId -> [Declaration] -> [(ResourceId, ResourceObservation)] -> IO TransactionResult
converge store registry owner members facts = do
  reviewed <- reviewFor store registry owner members facts
  applyReviewed store registry reviewed >>= expectRight

reviewFor :: InventoryStore -> AdapterRegistry -> ScopeId -> [Declaration] -> [(ResourceId, ResourceObservation)] -> IO ReviewedPlan
reviewFor store registry owner members facts = do
  history <- loadInventoryHistory store >>= expectRight
  let accepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding accepted (historyReservations history))) (ReplaceScope (scopeOf owner members) :| []))
  planning <- loadInventoryPlanningHistory store candidate >>= expectRight
  proposal <- expectRight (planChanges candidate noLifecycleDecisions planning (ok (observationSet facts)))
  publishReviewed store registry proposal

-- | Review several scope changes at once, with their lifecycle decisions.
reviewChanges :: InventoryStore -> AdapterRegistry -> NonEmpty ScopeChange -> [LifecycleProposal] -> [(ResourceId, ResourceObservation)] -> IO ReviewedPlan
reviewChanges store registry changes approvals facts = do
  history <- loadInventoryHistory store >>= expectRight
  let accepted = Map.map (\(revision, declared) -> (revisionGeneration revision, declared)) (historyAccepted history)
      candidate = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding accepted (historyReservations history))) changes)
      observed = ok (observationSet facts)
  planning <- loadInventoryPlanningHistory store candidate >>= expectRight
  decisions <- if null approvals then pure noLifecycleDecisions else expectRight (validateLifecycleDecisions candidate planning observed approvals)
  proposal <- expectRight (planChanges candidate decisions planning observed)
  publishReviewed store registry proposal

publishReviewed :: InventoryStore -> AdapterRegistry -> ChangeProposal -> IO ReviewedPlan
publishReviewed store registry proposal = do
  snapshot <- readStoreSnapshot store >>= expectRight
  bundle <- prepareReview registry snapshot proposal >>= expectRight
  _ <- publishReview store bundle >>= expectRight
  published <- readStoreSnapshot store >>= expectRight
  expectRight (verifyReview published bundle)

reviewedDigest :: ReviewedPlan -> ContentDigest
reviewedDigest = contentDigest . encodeReviewDocument . reviewedDocument

scopeOf :: ScopeId -> [Declaration] -> ScopeDeclaration
scopeOf owner members = ok (mkScopeDeclaration owner [ResourceBundle members [] [] [] [] []])

member :: ScopeId -> ResourceId -> Text -> Text -> Declaration
member owner = memberFrom owner owner

-- | A member @owner@ now holds, under the ID the scope @minted@ gave it: what an
-- ownership transfer leaves (IR-70).
memberFrom :: ScopeId -> ScopeId -> ResourceId -> Text -> Text -> Declaration
memberFrom minted owner cluster role digest =
  Managed
    ManagedResource
      { identity = mintResourceId minted (ok (mkLogicalKey role)) (ok (mkName "resource"))
      , owner = owner
      , executor = KubernetesExecutor
      , address = Kubernetes cluster "" (ok (mkName "configmap")) (Just (ok (mkName "system"))) (ok (mkName role))
      , aliases = []
      , spec = NativeObject (contentDigest (TE.encodeUtf8 digest))
      , lifecycle = Retain
      , dataPolicy = Stateless
      , sensitivity = Public
      , dependencies = []
      , delegations = []
      , source = SourceLocation "test" role
      }

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (\err -> assertFailure (show err) >> pure (error "unreachable")) pure

ok :: (Show e) => Either e a -> a
ok = either (error . show) id
