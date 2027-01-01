{-# LANGUAGE RankNTypes #-}

-- | ADR 26: close a stopped transaction by per-operation proof; internal
-- implementation behind Nagare.Inventory.Execute.
--
-- Every operation of the active review is classified once, from the journal
-- or from its adapter's settlement. When resume cannot progress and no
-- operation is unknown, the close publishes a record of the classes and writes
-- one head: the transaction ends, scopes the review did not change are
-- untouched, a changed scope in which nothing took effect reverts to the
-- review's base (with its own retained additions removed), and every other
-- changed scope keeps its desired revision. Scopes a member moved between are
-- decided together, and an operation belongs to the scopes that own its
-- resources in the review's declarations (IR-70). Close never writes to a provider,
-- converges nothing and binds no incarnation.
module Nagare.Inventory.Execute.Close
  ( CloseInput (..)
  , CloseScope (..)
  , closeTransactionWith
  , closeTransaction
  , closeRolledBack
  , releaseClosedTransaction
  , abandonedMarker
  , journalClass
  , reviewDigestOf
  )
where

import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.ByteString (ByteString)
import Data.Either (isRight)
import Data.Generics.Labels ()
import Data.List (find, foldl', partition)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
  ( Adapter (adapterIdentity, adapterObserve, adapterPreflight, adapterRecover, adapterVersion)
  , AdapterRegistry
  , MigrationStage (FenceWriters)
  , OperationAction (CreateResource, MigrateResource, VerifyResource)
  , PlannedOperation (plannedAction, plannedExecutor, plannedOperationId, plannedResources)
  , RecoveryDecision (RecoveryProvedComplete, RecoverySafeToRetry)
  , ResourceObservation (ConfirmedAbsent, ObservationUnavailable)
  , Settlement (..)
  , lookupAdapter
  , observationMap
  , settleOperationWith
  )
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute.AdapterEnv (withAdapterEnv)
import Nagare.Inventory.Execute.Claims (acquireResumeClaim, observeCurrentHead)
import Nagare.Inventory.Execute.Inputs (preparedFor)
import Nagare.Inventory.Execute.Journal (appendEvent, readJournalAtHead, retryPause)
import Nagare.Inventory.Execute.Types
  ( AdmissionError (..)
  , failure
  , reviewAdmission
  , showText
  )
import Nagare.Inventory.Journal
  ( FailureClass (KnownNoEffect)
  , JournalEvent (eventOperation, eventState, eventTransaction)
  , OperationId
  , OperationState (..)
  , TransactionId
  , operationStates
  , reviewDigestOf
  , transactionIdText
  )
import Nagare.Inventory.OperationStep (OperationStep (..), nextOperation)
import Nagare.Inventory.Ownership (Ownership, composedOwnership, desiredScopes, movedBetween, operationOwners)
import Nagare.Inventory.Plan
  ( MigrationProof (migrationProofOwner)
  , RetentionProof (retentionOwner)
  , ReviewDocument (reviewBaseRevisions, reviewDesiredRevisions, reviewMigrations, reviewOperations, reviewRetentions)
  , ReviewOperation (reviewAdapterIdentity, reviewAdapterVersion, reviewPlannedOperation)
  , ReviewedPlan
  , loadPublishedReview
  , reviewBundleDocument
  , reviewBundleScopes
  , reviewedDocument
  , reviewedScopeMembers
  , verifyActiveReview
  )
import Nagare.Inventory.Plan.CloseRecord
  ( Attestation
  , CloseRecord (..)
  , OperationClass (..)
  , ScopeDisposition (..)
  , closedMarker
  , closedRecordDigest
  , loadCloseRecord
  , publishCloseRecord
  )
import Nagare.Inventory.ScopeMember (decodeScopeMember)
import Nagare.Inventory.Store
  ( HeadManifest (..)
  , InventoryStore
  , LockedStore
  , ObservedHead
  , ScopeRevision (revisionDigest)
  , lockedStore
  , observeHead
  , observedHeadManifest
  , publishIfAbsent
  , readObject
  , readReviewSnapshot
  , replaceObservedHead
  , scopeKey
  , withProcessLock
  )
import Nagare.Resource.Types
  ( ContentDigest
  , PhysicalIdentity
  , ResourceId
  , ScopeId
  , digestText
  , mkContentDigest
  , resourceIdText
  )
import Nagare.Resource.Wire (canonicalValue)

data CloseInput = CloseInput
  { closeTarget :: !TransactionId
  , closeReview :: !ContentDigest
  , closeTakeOver :: !Bool
  , closeAttestation :: !(Maybe Attestation)
  }
  deriving stock (Eq, Show)

-- | Whether the running payload planned the review. A stage's review resumes only under the payload
-- that planned it, so from another one resume cannot progress by definition, and the running adapters
-- need not be the reviewed versions: they only observe, and close writes to no provider (F139).
data CloseScope = ClosesOwnPayload | ClosesAcrossPayloads
  deriving stock (Eq, Show)

closeTransaction :: InventoryStore -> AdapterRegistry -> CloseInput -> IO (Either (NonEmpty AdmissionError) CloseRecord)
closeTransaction = closeTransactionWith ClosesOwnPayload

-- | Close the active transaction when every operation is proved and resume
-- cannot progress. A repeated close, after its event was journalled, only
-- completes the head release. With an attestation, close is admissible when
-- unknown operations are all that block it, and it accepts nothing (§5).
closeTransactionWith :: CloseScope -> InventoryStore -> AdapterRegistry -> CloseInput -> IO (Either (NonEmpty AdmissionError) CloseRecord)
closeTransactionWith scope store registry input = do
  locked <- withProcessLock store closeLocked
  pure $ case locked of
    Left err -> failure "process-lock" (showText err)
    Right result -> result
  where
    transaction = closeTarget input
    closeLocked :: forall s. LockedStore s -> IO (Either (NonEmpty AdmissionError) CloseRecord)
    closeLocked lock = do
      headResult <- observeCurrentHead store
      case headResult of
        Left err -> pure (failure "store" (showText err))
        Right (_, Nothing) -> pure (failure "store" "inventory store is not initialized")
        Right (observed, Just headValue) -> do
          eventsResult <- readJournalAtHead store headValue
          case eventsResult of
            Left err -> pure (failure "journal" (showText err))
            Right events
              | Just recordDigest <- closedRecordDigest transaction events -> reenter lock recordDigest
              | headActiveTransaction headValue /= Just (transactionIdText transaction) ->
                  pure (failure "inactive-transaction" "close requires the active transaction")
              | isJust (headDataFence headValue) ->
                  pure (failure "active-data-fence" "a fenced data operation keeps its own recovery phases; recover the fence first")
              | isJust (headMigration headValue) ->
                  pure (failure "active-migration" "a migration is excluded from close; resume it or use its forward exit")
              | Just (closeReview input) /= reviewDigestOf transaction ->
                  pure (failure "close-review" "the review digest differs from the transaction")
              | otherwise -> do
                  claimed <- acquireResumeClaim store transaction observed headValue (closeTakeOver input)
                  case claimed of
                    Left err -> pure (Left err)
                    Right () -> withReview (proceed lock events)
    reenter :: forall s. LockedStore s -> ContentDigest -> IO (Either (NonEmpty AdmissionError) CloseRecord)
    reenter lock recordDigest = do
      loaded <- loadCloseRecord store recordDigest
      case loaded of
        Left err -> pure (failure "close-record" err)
        Right record -> do
          released <- releaseClosedTransaction lock record
          pure (if released then Right record else failure "head-condition" "the closed transaction's head release did not land; run close again")
    withReview continue = do
      bundle <- loadPublishedReview store (closeReview input)
      snapshot <- readReviewSnapshot store (closeReview input)
      case (bundle, snapshot) of
        (Left err, _) -> pure (failure "review" (showText err))
        (_, Left err) -> pure (failure "store" (showText err))
        (Right published, Right state) -> case verifyActiveReview state (transactionIdText transaction) published of
          Left errs -> pure (Left (fmap reviewAdmission errs))
          Right reviewed -> continue reviewed
    proceed :: forall s. LockedStore s -> [JournalEvent] -> ReviewedPlan -> IO (Either (NonEmpty AdmissionError) CloseRecord)
    proceed lock events reviewed = do
      let document = reviewedDocument reviewed
          states = operationStates transaction events
          entries = reviewOperations document
          versionErrors =
            [ AdmissionError "adapter-version" ("the adapter differs from the issued review for " <> T.pack (show (plannedOperationId (reviewPlannedOperation entry))))
            | scope == ClosesOwnPayload
            , entry <- entries
            , Right adapter <- [lookupAdapter registry (plannedExecutor (reviewPlannedOperation entry))]
            , adapterIdentity adapter /= reviewAdapterIdentity entry || adapterVersion adapter /= reviewAdapterVersion entry
            ]
      progress <- if scope == ClosesOwnPayload then resumeProgress registry reviewed transaction entries states else pure Nothing
      case (versionErrors, progress) of
        (err : more, _) -> pure (Left (err :| more))
        (_, Just why) -> pure (failure "resume-progresses" ("resume can still progress: " <> why <> "; run inventory resume first"))
        (_, Nothing)
          | fencedMigration document states ->
              pure (failure "migration-fenced" "the migration fenced its source and has not finished; inventory abandon-migration releases the fence and ends the transaction")
        (_, Nothing) -> do
          classes <- Map.fromList <$> traverse (\entry -> (plannedOperationId (reviewPlannedOperation entry),) <$> classify scope registry reviewed transaction states entry) entries
          case [(operation, reason, resolvesBy) | (operation, ClassUnknown reason resolvesBy) <- Map.toList classes] of
            unknowns@(_ : _)
              | Just attestation <- closeAttestation input ->
                  commitClose lock (attestedRecord transaction (closeReview input) document classes attestation)
              | otherwise ->
                  pure
                    ( Left
                        ( NE.fromList
                            [ AdmissionError "unknown-operation" (T.pack (show operation) <> " is not proved: " <> reason <> " (resolved by " <> resolvesBy <> ")")
                            | (operation, reason, resolvesBy) <- unknowns
                            ]
                        )
                    )
            []
              | isJust (closeAttestation input) ->
                  pure (failure "attestation-unneeded" "every operation is proved; close without --attest so the proof decides each scope")
            [] ->
              neverStartedAbsent registry entries classes >>= \case
                Left unconfirmed -> pure (Left unconfirmed)
                Right absent -> commitProved lock transaction (closeReview input) document (reviewedScopeMembers reviewed) classes absent

-- | Publish the record, journal it and write the head. The journal event is
-- the commit point: a repeat only redoes the head write.
commitClose :: LockedStore s -> CloseRecord -> IO (Either (NonEmpty AdmissionError) CloseRecord)
commitClose lock record = do
  published <- publishCloseRecord (lockedStore lock) record
  case published of
    Left err -> pure (failure "close-record" err)
    Right recordDigest -> do
      appended <- appendEvent lock (closedTransaction record) Nothing (OperatorResolved (closedMarker <> digestText recordDigest)) "transaction closed by per-operation proof"
      case appended of
        Left err -> pure (failure "journal" (showText err))
        Right _ -> do
          released <- releaseClosedTransaction lock record
          pure (if released then Right record else failure "head-condition" "the close was journalled but its head release did not land; run close again")

-- | A proved fenced rollback ends its transaction through the same record and
-- head write as close. Its review has no other mutating work, so every class
-- comes from the journal; any operation the journal cannot class refuses.
-- The caller holds the claim and has released the fence.
closeRolledBack :: LockedStore s -> TransactionId -> IO (Either (NonEmpty AdmissionError) CloseRecord)
closeRolledBack lock transaction = case reviewDigestOf transaction of
  Nothing -> pure (failure "close-review" "the transaction names no review digest")
  Just review -> do
    let store = lockedStore lock
    headResult <- observeCurrentHead store
    published <- loadPublishedReview store review
    case (headResult, published) of
      (Left err, _) -> pure (failure "store" (showText err))
      (Right (_, Nothing), _) -> pure (failure "store" "inventory store is not initialized")
      (_, Left err) -> pure (failure "review" (showText err))
      (Right (_, Just headValue), Right bundle) -> do
        eventsResult <- readJournalAtHead store headValue
        case eventsResult of
          Left err -> pure (failure "journal" (showText err))
          Right events
            | Just recordDigest <- closedRecordDigest transaction events ->
                loadCloseRecord store recordDigest >>= \case
                  Left err -> pure (failure "close-record" err)
                  Right record -> do
                    released <- releaseClosedTransaction lock record
                    pure (if released then Right record else failure "head-condition" "the closed transaction's head release did not land; run close again")
            | otherwise -> do
                let document = reviewBundleDocument bundle
                    states = operationStates transaction events
                    classes =
                      Map.fromList
                        [ (plannedOperationId operation, fromMaybe (ClassUnknown "a fenced rollback classes only from its journal" "inventory close") (journalClass states operation))
                        | entry <- reviewOperations document
                        , let operation = reviewPlannedOperation entry
                        ]
                case [operation | (operation, ClassUnknown _ _) <- Map.toList classes] of
                  [] -> commitProved lock transaction review document (reviewBundleScopes bundle) classes Set.empty
                  unknowns -> pure (failure "unknown-operation" ("a fenced rollback left unproved operations: " <> T.pack (show unknowns)))

-- | Whether resume could still progress, and why. Resume runs the same serial
-- step: a recovery that the adapter proves complete or safe to retry, or a
-- pending operation whose fresh preflight passes, is progress.
resumeProgress :: AdapterRegistry -> ReviewedPlan -> TransactionId -> [ReviewOperation] -> Map OperationId OperationState -> IO (Maybe Text)
resumeProgress registry reviewed transaction entries states = case nextOperation entries states of
  OperationsFinished -> pure (Just "every operation is complete")
  OperationBlocked _ _ -> pure Nothing
  RecoverOperation entry -> withPrepared entry $ \adapter operation prepared -> do
    decision <- withAdapterEnv transaction operation (adapterRecover adapter operation prepared)
    pure $ case decision of
      RecoveryProvedComplete _ -> Just ("the adapter proves " <> operationText operation <> " complete")
      RecoverySafeToRetry -> Just ("the adapter proves " <> operationText operation <> " safe to retry")
      _ -> Nothing
  ExecuteOperation entry
    -- A retry of an operation already refused with no effect repeats the same
    -- refused write; a passing preflight is not progress.
    | Just (Failed (KnownNoEffect _)) <- Map.lookup (plannedOperationId (reviewPlannedOperation entry)) states -> pure Nothing
  ExecuteOperation entry -> withPrepared entry $ \adapter operation prepared -> do
    checked <- withAdapterEnv transaction operation (adapterPreflight adapter operation prepared)
    pure (either (const Nothing) (const (Just (operationText operation <> " passes a fresh preflight"))) checked)
  where
    withPrepared entry action =
      let operation = reviewPlannedOperation entry
       in case (lookupAdapter registry (plannedExecutor operation), preparedFor reviewed entry) of
            (Right adapter, Right prepared) -> action adapter operation prepared
            _ -> pure Nothing
    operationText = T.pack . show . plannedOperationId

-- | ADR 26 §1: first match wins. Journal classes need no adapter call.
classify :: CloseScope -> AdapterRegistry -> ReviewedPlan -> TransactionId -> Map OperationId OperationState -> ReviewOperation -> IO OperationClass
classify scope registry reviewed transaction states entry = case journalClass states operation of
  Just cls -> pure cls
  Nothing -> case (lookupAdapter registry (plannedExecutor operation), preparedFor reviewed entry) of
    (Left reason, _) -> pure (ClassUnknown reason "an installed adapter")
    (_, Left reason) -> pure (ClassUnknown reason "the saved review's native bundle")
    (Right adapter, Right prepared) -> do
      settled <- withAdapterEnv transaction operation (settleOperationWith adapter operation prepared)
      case settled of
        SettledNoEffect evidence -> pure (ClassNoEffect evidence)
        SettledLanded physical -> pure (ClassLanded physical)
        SettledTargetGone physical -> pure (ClassTargetGone physical)
        SettledTerminalPartial physical -> pure (ClassTerminalPartial physical)
        SettledPartial present absent -> pure (ClassPartial present absent)
        -- Resume would finish a proved effect, and across payloads resume is refused, so the proof is the finish.
        SettledUnknown reason resolvesBy
          | scope == ClosesAcrossPayloads ->
              withAdapterEnv transaction operation (adapterRecover adapter operation prepared) >>= \case
                RecoveryProvedComplete _ -> pure ClassCompleted
                _ -> pure (ClassUnknown reason resolvesBy)
          | otherwise -> pure (ClassUnknown reason resolvesBy)
  where
    operation = reviewPlannedOperation entry

-- | F81: a migration whose fence stage may have taken effect and that did not
-- finish. Close never writes, so it cannot release the fence; the backward
-- exit is abandon-migration.
fencedMigration :: ReviewDocument -> Map OperationId OperationState -> Bool
fencedMigration document states = any fenceStarted operations && any unfinished operations
  where
    operations = [reviewPlannedOperation entry | entry <- reviewOperations document, migrationStage (reviewPlannedOperation entry)]
    migrationStage operation = case plannedAction operation of
      MigrateResource _ -> True
      _ -> False
    stateOf operation = Map.lookup (plannedOperationId operation) states
    fenceStarted operation =
      plannedAction operation == MigrateResource FenceWriters && case stateOf operation of
        Nothing -> False
        Just Pending -> False
        Just (Failed (KnownNoEffect _)) -> False
        Just (OperatorResolved marker) -> not (abandonedMarker `T.isPrefixOf` marker)
        Just _ -> True
    unfinished operation = case stateOf operation of
      Just (Completed _) -> False
      _ -> True

-- | The journal marker of a migration stage abandon-migration ended (F81).
abandonedMarker :: Text
abandonedMarker = "migration-abandoned"

-- | The classes the journal alone proves.
journalClass :: Map OperationId OperationState -> PlannedOperation -> Maybe OperationClass
journalClass states operation = case Map.lookup (plannedOperationId operation) states of
  Just (Completed _) -> Just ClassCompleted
  Nothing -> Just ClassNeverStarted
  Just Pending -> Just ClassNeverStarted
  Just (Failed (KnownNoEffect _)) -> Just ClassRefused
  Just (OperatorResolved marker)
    | "fenced-recovery-proved" `T.isPrefixOf` marker -> Just ClassReverted
    | abandonedMarker `T.isPrefixOf` marker -> Just ClassReverted
  _
    | plannedAction operation == VerifyResource -> Just (ClassNoEffect "a verification writes nothing")
    | otherwise -> Nothing

-- | Creates that never started or were refused, confirmed absent now (O8).
-- F79, ADR 26: missing access is an error, not evidence. A target whose
-- absence cannot be read (no adapter, a failed read, an unavailable
-- observation) refuses close with its reason, so the operator closes again
-- once it can be read; it is never silently left out of the set. A definite
-- observation of a present object is not absence, and the member stays.
neverStartedAbsent :: AdapterRegistry -> [ReviewOperation] -> Map OperationId OperationClass -> IO (Either (NonEmpty AdmissionError) (Set ResourceId))
neverStartedAbsent registry entries classes = do
  observed <- traverse observe candidates
  pure $ case concatMap fst observed of
    [] -> Right (Set.fromList (concatMap snd observed))
    unconfirmed@(_ : _) ->
      Left
        ( NE.fromList
            [ AdmissionError "absence-unconfirmed" (resourceIdText resource <> " never started, but its absence cannot be confirmed: " <> reason <> "; close again once it can be read")
            | (resource, reason) <- unconfirmed
            ]
        )
  where
    candidates =
      [ operation
      | entry <- entries
      , let operation = reviewPlannedOperation entry
      , plannedAction operation == CreateResource
      , Map.lookup (plannedOperationId operation) classes `elem` [Just ClassNeverStarted, Just ClassRefused]
      ]
    observe operation = do
      let resources = NE.toList (plannedResources operation)
      case lookupAdapter registry (plannedExecutor operation) of
        Left reason -> pure ([(resource, "no adapter: " <> showText reason) | resource <- resources], [])
        Right adapter -> do
          facts <- adapterObserve adapter resources
          pure $ case facts of
            Left reason -> ([(resource, reason) | resource <- resources], [])
            Right observations ->
              ( [(resource, reason) | resource <- resources, reason <- unreadable (Map.lookup resource (observationMap observations))]
              , [resource | resource <- resources, Just (ConfirmedAbsent _) <- [Map.lookup resource (observationMap observations)]]
              )
    unreadable = \case
      Nothing -> ["the adapter returned no observation"]
      Just (ObservationUnavailable reason) -> [reason]
      Just _ -> []

-- | What close reads of ownership: who owns each resource at the review's
-- desired revisions, and the scopes each member that changed owner moved
-- between.
data ReviewedOwnership = ReviewedOwnership
  { desired :: !Ownership
  , moves :: ![Set ScopeId]
  }
  deriving stock (Generic)

-- | Read ownership from the review's own declarations, never from a resource
-- ID (IR-70). Only a review that changed two scopes can move a member, and
-- only the base revisions it replaced are read from the store.
reviewedOwnership :: InventoryStore -> ReviewDocument -> Map ContentDigest ByteString -> IO (Either Text ReviewedOwnership)
reviewedOwnership store document members = case desiredScopes document members of
  Left reason -> pure (Left reason)
  Right scopes -> do
    replaced <- if length changed < 2 then pure (Right Map.empty) else sequence <$> Map.traverseWithKey readBase (Map.restrictKeys base (Set.fromList changed))
    pure $ do
      owned <- composedOwnership scopes
      earlier <- replaced
      moved <-
        if Map.null earlier
          then pure []
          else (`movedBetween` owned) <$> composedOwnership (Map.union earlier (Map.restrictKeys scopes (Map.keysSet base `Set.difference` Set.fromList changed)))
      pure (ReviewedOwnership owned moved)
  where
    base = reviewBaseRevisions document
    changed = changedScopes document
    readBase scope revision = do
      found <- readObject store (scopeKey (revisionDigest revision))
      pure (first showText (found >>= decodeScopeMember scope (revisionDigest revision)))

-- | The scopes whose revision the review changes, adds or removes.
changedScopes :: ReviewDocument -> [ScopeId]
changedScopes document = [scope | scope <- Set.toList (Map.keysSet base <> Map.keysSet desired), Map.lookup scope base /= Map.lookup scope desired]
  where
    base = reviewBaseRevisions document
    desired = reviewDesiredRevisions document

-- | Record the proved classes and decide each changed scope. A resource whose
-- owner cannot be resolved refuses the close: it is missing evidence, never a
-- scope without effects.
commitProved :: LockedStore s -> TransactionId -> ContentDigest -> ReviewDocument -> Map ContentDigest ByteString -> Map OperationId OperationClass -> Set ResourceId -> IO (Either (NonEmpty AdmissionError) CloseRecord)
commitProved lock transaction review document members classes absent = do
  ownership <- reviewedOwnership (lockedStore lock) document members
  case ownership >>= \known -> closeRecordFor transaction review document known classes absent of
    Left reason -> pure (failure "ownership-evidence" ("the scopes this transaction affected cannot be read: " <> reason <> "; close again once they can"))
    Right record -> commitClose lock record

closeRecordFor :: TransactionId -> ContentDigest -> ReviewDocument -> ReviewedOwnership -> Map OperationId OperationClass -> Set ResourceId -> Either Text CloseRecord
closeRecordFor transaction review document ownership classes absent = do
  operations <- traverse (owned . reviewPlannedOperation) (reviewOperations document)
  let dispositions = Map.fromList [(scope, disposition) | unit <- units, let decide = unitDisposition operations unit, scope <- Set.toList unit, let disposition = decide scope]
      reverted scope = case Map.lookup scope dispositions of
        Just (RevertTo _) -> True
        _ -> False
  pure
    CloseRecord
      { closedTransaction = transaction
      , closedReview = review
      , closedClasses = classes
      , closedScopes = dispositions
      , closedDesired = reviewDesiredRevisions document
      , closedRetainedRemoved =
          Map.keysSet (Map.filter (reverted . retentionOwner) (reviewRetentions document))
            <> Map.keysSet (Map.filter (reverted . migrationProofOwner) (reviewMigrations document))
      , -- A partial create's absent members are proved absent at close too.
        closedNeverStarted = absent <> Set.fromList [resource | ClassPartial _ gone <- Map.elems classes, resource <- gone]
      , closedAttestation = Nothing
      }
  where
    owned operation = (operation,) <$> operationOwners document (ownership ^. #desired) operation
    -- Scopes a member moved between share one disposition: deciding each alone
    -- could restore the old owner beside the new one, or lose both.
    units = foldl' join (map Set.singleton (changedScopes document)) (ownership ^. #moves)
    join sets move = case partition (Set.disjoint move) sets of
      (_, []) -> sets
      (apart, touching) -> Set.unions touching : apart
    unitDisposition operations unit
      | all noEffect unitClasses = revert
      | migrationIncomplete = revert
      | otherwise = const KeepDesired
      where
        revert scope = RevertTo (Map.lookup scope (reviewBaseRevisions document))
        unitOperations = [operation | (operation, owners) <- operations, not (Set.disjoint unit owners)]
        unitClasses = [cls | operation <- unitOperations, Just cls <- [Map.lookup (plannedOperationId operation) classes]]
        -- F81: a migration accepted half done names members whose data was never
        -- moved. Unless every stage completed, the scope keeps its source.
        migrationIncomplete =
          or
            [ Map.lookup (plannedOperationId operation) classes /= Just ClassCompleted
            | operation <- unitOperations
            , MigrateResource _ <- [plannedAction operation]
            ]
    noEffect cls = case cls of
      ClassNeverStarted -> True
      ClassRefused -> True
      ClassReverted -> True
      ClassNoEffect _ -> True
      _ -> False

-- | An attested close accepts nothing: every changed scope keeps the
-- admitted desired revision, no retained entry is removed and no create is
-- recorded as never-started, so the next plan re-observes every member. It
-- decides no scope by its effects, so it reads no ownership.
attestedRecord :: TransactionId -> ContentDigest -> ReviewDocument -> Map OperationId OperationClass -> Attestation -> CloseRecord
attestedRecord transaction review document classes attestation =
  CloseRecord
    { closedTransaction = transaction
    , closedReview = review
    , closedClasses = classes
    , closedScopes = Map.fromList [(scope, KeepDesired) | scope <- changedScopes document]
    , closedDesired = reviewDesiredRevisions document
    , closedRetainedRemoved = Set.empty
    , closedNeverStarted = Set.empty
    , closedAttestation = Just attestation
    }

-- | The single head write of a close: clear the transaction and claim, revert
-- reverted scopes to the review's base and remove their retained additions.
-- Incarnations are untouched, and so is every converged revision but that of
-- a scope the close keeps retired: a head with no active transaction that
-- still names one is invalid, and no command could read it. Retried like a journal
-- head advance; a head that no longer names the transaction is already
-- released.
releaseClosedTransaction :: LockedStore s -> CloseRecord -> IO Bool
releaseClosedTransaction locked record = attempt (3 :: Int)
  where
    store = lockedStore locked
    attempt retries = do
      current <- observeCurrentHead store
      case current of
        Right (observed, Just headValue)
          | headActiveTransaction headValue /= Just (transactionIdText (closedTransaction record)) -> pure True
          | otherwise -> do
              written <- replaceObservedHead observed (released headValue)
              case written of
                Right () -> pure True
                Left _ -> do
                  reread <- observeHead store
                  case reread of
                    Right now
                      | fmap headActiveTransaction (observedHeadManifest now) == Just Nothing -> pure True
                      | retries > 0 -> retryPause store retries >> attempt (retries - 1)
                    _ -> pure False
        _ -> pure False
    released headValue =
      headValue
        { headGeneration = headGeneration headValue + 1
        , headActiveTransaction = Nothing
        , headExecutorClaim = Nothing
        , headAccepted = accepted headValue
        , headConverged = Map.restrictKeys (headConverged headValue) (Map.keysSet (accepted headValue))
        , headRetained = Map.withoutKeys (headRetained headValue) (closedRetainedRemoved record)
        }
    accepted headValue = Map.foldrWithKey revert (headAccepted headValue) (closedScopes record)
    revert scope disposition revisions = case disposition of
      RevertTo (Just revision) -> Map.insert scope revision revisions
      RevertTo Nothing -> Map.delete scope revisions
      KeepDesired -> revisions
