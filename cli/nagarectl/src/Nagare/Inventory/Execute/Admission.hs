{-# LANGUAGE RankNTypes #-}

-- | Admission responsibilities; internal implementation behind Nagare.Inventory.Execute.
module Nagare.Inventory.Execute.Admission
  ( admit
  , admitWithHistory
  , delegationAdmission
  )
where

import Control.Monad (forM, forM_)
import Data.Containers.ListUtils (nubOrd)
import Data.Generics.Labels ()
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (getCurrentTime)
import Nagare.Context.MoveStore (moveAdmissionRefusal)
import Nagare.Contract.Trace (OperationRecord (RecordExecuted))
import Nagare.Dsl.Prelude
import Nagare.Inventory.Actor (Actor (..))
import Nagare.Inventory.Adapter
  ( Adapter (adapterIdentity, adapterPreflight, adapterVerify, adapterVersion)
  , AdapterRegistry
  , MigrationStage (BackUpSource)
  , OperationAction
    ( MigrateResource
    , OpenMaintenanceSession
    , RestoreLiveDatabase
    , RetireResource
    )
  , PlannedOperation (plannedAction, plannedExecutor, plannedOperationId, plannedResources)
  , ResourceObservation (ConfirmedAbsent, ObservedPresent)
  , lookupAdapter
  , observationMap
  , observeWithRegistry
  )
import Nagare.Inventory.BackupRetention (standardRetention)
import Nagare.Inventory.CsiCloudAccess (csiProposalConflicts)
import Nagare.Inventory.CsiScopes (csiMember)
import Nagare.Inventory.DeployerDelegation (admittedDelegationViolations, renderViolation)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute.AdapterEnv (withAdapterEnv)
import Nagare.Inventory.Execute.Claims (observeCurrentHead)
import Nagare.Inventory.Execute.Inputs
  ( preparedFor
  , validateOperationInputs
  )
import Nagare.Inventory.Execute.Journal (appendEvent)
import Nagare.Inventory.Execute.Types
  ( AdmissionError (..)
  , ExecutablePlan (..)
  , failure
  , reviewDocumentDigest
  , showText
  , timestamp
  , transactionFor
  )
import Nagare.Inventory.Journal
  ( OperationState (Pending)
  , operationIdText
  , transactionIdText
  )
import Nagare.Inventory.Migration.Types (MigrationContract (..), migrationPoliciesCompatible)
import Nagare.Inventory.Plan
  ( AbsenceProof (absenceOwner, absenceRevision)
  , InventoryHistory (historyAccepted, historyHead, historyRetained)
  , MigrationProof
    ( migrationProofContract
    , migrationProofDestinationAddress
    , migrationProofOwner
    , migrationProofPhysical
    , migrationProofRevision
    , migrationProofSourceAddress
    )
  , RebindProof (rebindLive)
  , RetentionProof
    ( retentionOwner
    , retentionPhysical
    , retentionReplacedBy
    , retentionRevision
    )
  , ReviewDocument
    ( reviewAbsences
    , reviewActor
    , reviewBaseRevisions
    , reviewCollections
    , reviewContextBinding
    , reviewDesiredRevisions
    , reviewHeadGeneration
    , reviewHeadSequence
    , reviewMigrations
    , reviewOperations
    , reviewPayloadIdentity
    , reviewRebinds
    , reviewRebuilds
    , reviewRetentions
    , reviewValidations
    )
  , ReviewOperation (reviewAdapterIdentity, reviewAdapterVersion, reviewPlannedOperation)
  , ReviewedPlan
  , loadInventoryHistoryAt
  , loadUnstartedApplicationCreates
  , reviewedDocument
  )
import Nagare.Inventory.ScheduledPrune (isNewScheduledPrune, scheduledPruneRetentionAdmission)
import Nagare.Inventory.Store
  ( ExecutorClaim (ExecutorClaim)
  , HeadManifest
    ( headAccepted
    , headActiveTransaction
    , headBinding
    , headClientIdentity
    , headCollected
    , headDataFence
    , headExecutorClaim
    , headGeneration
    , headMove
    , headRetained
    , headSequence
    , headTransition
    )
  , InventoryStore
  , LockedStore
  , RetainedIncarnation (RetainedIncarnation)
  , ScopeRevision (revisionDigest)
  , StoreError
  , TransitionMarker (..)
  , lockedStore
  , parseTransitionReviewIdentity
  , readObject
  , replaceObservedHead
  , scopeKey
  , storeClientIdentity
  )
import Nagare.Inventory.Store.Counters (traceOperations)
import Nagare.Resource.Inventory (Executor (..))
import Nagare.Resource.Inventory qualified as Resource
import Nagare.Resource.Policy (DataPolicy (..))
import Nagare.Resource.Types (ResourceId, digestText)
import Nagare.Resource.Wire (decodeScope)

admit :: LockedStore s -> AdapterRegistry -> ReviewedPlan -> IO (Either (NonEmpty AdmissionError) (ExecutablePlan s))
admit locked registry reviewed = admitWithHistory locked registry reviewed Nothing

-- | 'admit' with the history the command loaded before taking the lock. It
-- is used only when the head observed under the lock is the head it was
-- loaded from; otherwise admission loads the history of the locked head, once
-- (EP-212, ADR 22).
admitWithHistory :: LockedStore s -> AdapterRegistry -> ReviewedPlan -> Maybe InventoryHistory -> IO (Either (NonEmpty AdmissionError) (ExecutablePlan s))
admitWithHistory locked registry reviewed pinned = do
  let store = lockedStore locked
      document = reviewedDocument reviewed
      transaction = transactionFor document
  headResult <- observeCurrentHead store
  case headResult of
    Left err -> pure (failure "store" (showText err))
    Right (_, Nothing) -> pure (failure "store" "inventory store is not initialized")
    Right (observed, Just headValue) -> do
      let staticErrors =
            [AdmissionError "context-binding" "review belongs to a different context or provider target" | reviewContextBinding document /= headBinding headValue]
              <> [ AdmissionError "deferred-operation" "new live database restores and interactive maintenance sessions are deferred; recover an already-admitted transaction by its original ID"
                 | operation <- reviewOperations document
                 , plannedAction (reviewPlannedOperation operation)
                     `elem` [RestoreLiveDatabase, OpenMaintenanceSession]
                 ]
              <> [AdmissionError "stale-head" "review was issued against a different head generation or journal sequence" | reviewHeadGeneration document /= headGeneration headValue || reviewHeadSequence document /= headSequence headValue]
              <> [AdmissionError "stale-base" "review base revisions differ from accepted desired state" | reviewBaseRevisions document /= headAccepted headValue]
              <> [AdmissionError "active-transaction" "another transaction is unresolved" | isJust (headActiveTransaction headValue)]
              <> [AdmissionError "active-data-fence" "a live data target remains fenced; recover and verify it before applying another review" | isJust (headDataFence headValue)]
              <> [ AdmissionError "retention-base" "retention proof does not name the accepted scope revision"
                 | (_, proof) <- Map.toAscList (reviewRetentions document)
                 , Map.lookup (retentionOwner proof) (headAccepted headValue) /= Just (retentionRevision proof)
                 ]
              <> [ AdmissionError "retention-history" "retained resource already has a historical incarnation"
                 | resource <- Map.keys (reviewRetentions document)
                 , Map.member resource (headRetained headValue)
                 ]
              <> [ AdmissionError "migration-base" "migration source differs from the accepted scope revision"
                 | (resource, proof) <- Map.toAscList (reviewMigrations document)
                 , Map.lookup (migrationProofOwner proof) (headAccepted headValue)
                     /= Just (migrationProofRevision proof)
                     || Map.member resource (headRetained headValue)
                     || Map.member resource (headCollected headValue)
                 ]
              <> validateOperationInputs registry reviewed Map.empty
              <> transitionAdmission (headTransition headValue) (reviewPayloadIdentity document)
              -- EP-243: while a context move is open only its step in progress is admitted.
              <> [ AdmissionError "open-move" reason
                 | Just reason <- [moveAdmissionRefusal (headMove headValue) (reviewPayloadIdentity document)]
                 ]
      historyAt <- lockedHistory store headValue
      -- EP-247 D5: a deployer's bounds are judged with the other static
      -- refusals, so a review a revocation made stale says so.
      delegated <- delegationAdmission store historyAt headValue document
      case staticErrors <> either NE.toList (const []) delegated of
        firstError : rest -> pure (Left (firstError :| rest))
        [] -> do
          retention <- scheduledPruneRetention store historyAt headValue document
          case retention of
            Left err -> pure (failure "retention-policy" err)
            Right () ->
              csiReservationAdmission store historyAt headValue document >>= \case
                Left err -> pure (failure "csi-reservation" err)
                Right () -> do
                  coverage <- retentionCoverage store historyAt document
                  continueAdmission store historyAt document transaction observed headValue coverage
  where
    lockedHistory store headValue = case pinned of
      Just history | historyHead history == headValue -> pure (pure (Right history))
      _ -> do
        memo <- newIORef Nothing
        pure $
          readIORef memo >>= \case
            Just loaded -> pure loaded
            Nothing -> do
              loaded <- loadInventoryHistoryAt store headValue
              loaded <$ writeIORef memo (Just loaded)
    continueAdmission store historyAt document transaction observed headValue coverage = case coverage of
      Left err -> pure (failure "retention-coverage" err)
      Right retentionRequests -> do
        -- ADR 27 (N8): a collection deletes only the retained incarnation its
        -- proof names, so it is reverified like a retention.
        let collectionRequests =
              Map.fromListWith
                (<>)
                [ (plannedExecutor operation, [resource])
                | entry <- reviewOperations document
                , let operation = reviewPlannedOperation entry
                , plannedAction operation == RetireResource
                , resource <- NE.toList (plannedResources operation)
                , Map.member resource (reviewCollections document)
                ]
            -- ADR 27 §3: a rebind records the reviewed live object, so that
            -- object must still be the live one.
            rebindRequests = Map.fromList [(KubernetesExecutor, Map.keys (reviewRebinds document)) | not (Map.null (reviewRebinds document))]
            -- EP-183 M4: a rebuild recreates a member reviewed as absent, read
            -- through the executor that creates it (an app database's logical
            -- database is not a Kubernetes object).
            rebuildExecutors =
              Map.fromList
                [ (resource, plannedExecutor operation)
                | entry <- reviewOperations document
                , let operation = reviewPlannedOperation entry
                , resource <- NE.toList (plannedResources operation)
                ]
            rebuildRequests =
              Map.fromListWith
                (<>)
                [ (Map.findWithDefault KubernetesExecutor resource rebuildExecutors, [resource])
                | resource <- Map.keys (reviewRebuilds document)
                ]
            retainedRequests = nubOrd <$> Map.unionsWith (<>) [retentionRequests, collectionRequests, rebindRequests, rebuildRequests]
        migrationChecked <- migrationCoverage store historyAt document
        migrationSourceErrors <- case migrationChecked of
          Left _ -> pure []
          Right () -> migrationAdmissionChecks registry reviewed
        let sourceChecked = case migrationSourceErrors of
              [] -> Right ()
              firstError : _ -> Left (admissionErrorMessage firstError)
        checked <-
          if Map.null retainedRequests
            then pure (Right ())
            else do
              observed <- observeWithRegistry registry retainedRequests
              pure $ do
                facts <- observed
                -- N1: a replaced member is retired with its record retained;
                -- the reviewed replacement is what must still be live.
                forM_ (Map.toAscList (reviewRetentions document)) $ \(resource, proof) ->
                  unless
                    ( Map.lookup resource (observationMap facts)
                        == Just (ObservedPresent (fromMaybe (retentionPhysical proof) (retentionReplacedBy proof)))
                    )
                    (Left "retained physical incarnation changed since review")
                forM_ (Map.toAscList (reviewCollections document)) $ \(resource, proof) ->
                  unless
                    ( Map.lookup resource (observationMap facts)
                        == Just (ObservedPresent (retentionPhysical proof))
                    )
                    (Left "collected physical incarnation changed since review")
                forM_ (Map.toAscList (reviewRebinds document)) $ \(resource, proof) ->
                  unless
                    (Map.lookup resource (observationMap facts) == Just (ObservedPresent (rebindLive proof)))
                    (Left "the object a rebind records changed since review")
                forM_ (Map.keys (reviewRebuilds document)) $ \resource ->
                  case Map.lookup resource (observationMap facts) of
                    Just (ConfirmedAbsent _) -> Right ()
                    _ -> Left "a member a rebuild recreates is no longer confirmed absent"
                forM_ (Map.keys (reviewAbsences document)) $ \resource ->
                  case Map.lookup resource (observationMap facts) of
                    Just (ConfirmedAbsent _) -> Right ()
                    _ -> Left "a resource reviewed as absent is present or unobserved"
        validated <- (<>) <$> validationRefusals registry reviewed <*> csiRefusals registry reviewed
        case migrationChecked >> sourceChecked of
          Left err -> pure (failure "migration-coverage" err)
          Right () -> case checked of
            Left reason -> pure (failure "retention-observation" ("a reviewed incarnation could not be reverified: " <> reason))
            Right ()
              | firstRefusal : rest <- validated -> pure (Left (firstRefusal :| rest))
            Right () -> do
              now <- timestamp
              let client = maybe (headClientIdentity headValue) id (storeClientIdentity store)
                  claim = ExecutorClaim (transactionIdText transaction) client 1 now
                  retained =
                    Map.map
                      ( \proof ->
                          RetainedIncarnation
                            (retentionOwner proof)
                            (retentionRevision proof)
                            (retentionPhysical proof)
                            now
                            Nothing
                            (retentionReplacedBy proof)
                      )
                      (reviewRetentions document)
                  migrated =
                    Map.map
                      ( \proof ->
                          RetainedIncarnation
                            (migrationProofOwner proof)
                            (migrationProofRevision proof)
                            (migrationProofPhysical proof)
                            now
                            (Just (reviewDocumentDigest document))
                            Nothing
                      )
                      (reviewMigrations document)
                  activated =
                    headValue
                      { headGeneration = headGeneration headValue + 1
                      , headAccepted = reviewDesiredRevisions document
                      , headRetained = Map.unions [retained, migrated, headRetained headValue]
                      , headActiveTransaction = Just (transactionIdText transaction)
                      , headExecutorClaim = Just claim
                      , headTransition = case (headTransition headValue, opened) of
                          (Just marker, Just next) | transitionTarget marker /= transitionTarget next -> Just next
                          (current, next) -> current <|> next
                      }
                  -- EP-172: the first review of a release transition opens its marker;
                  -- F130: a superseding release's first review retargets it.
                  opened = (\(source, target) -> TransitionMarker source target now Nothing) <$> parseTransitionReviewIdentity (reviewPayloadIdentity document)
              activation <- replaceObservedHead observed activated
              case activation of
                Left err -> pure (failure "head-condition" (showText err))
                Right () -> do
                  event <- appendEvent locked transaction Nothing Pending ("admitted review " <> digestText (reviewDocumentDigest document))
                  pure $ case event of
                    Left err -> failure "journal" (showText err)
                    Right _ -> Right (ExecutablePlan transaction reviewed)

-- | EP-225 M2: prove each validation requirement freshly and serially, with
-- its adapter's own preflight and effect-free verification, just before the
-- transaction would start. Nothing is journaled; a refusal leaves the store
-- as it was. An unknown, foreign, replaced, drifted or unready member
-- refuses exactly as its verification operation would have stopped.
validationRefusals :: AdapterRegistry -> ReviewedPlan -> IO [AdmissionError]
validationRefusals registry reviewed =
  fmap concat . forM (reviewValidations document) $ \validation -> do
    let operation = reviewPlannedOperation validation
        refused reason = [AdmissionError "validation" (operationIdText (plannedOperationId operation) <> ": " <> reason)]
    case (lookupAdapter registry (plannedExecutor operation), preparedFor reviewed validation) of
      (Left reason, _) -> pure (refused reason)
      (_, Left reason) -> pure (refused reason)
      (Right adapter, Right prepared)
        | adapterIdentity adapter /= reviewAdapterIdentity validation || adapterVersion adapter /= reviewAdapterVersion validation ->
            pure (refused "the installed adapter is not the reviewed identity and version")
        | otherwise -> do
            traceOperations RecordExecuted [("ValidateResource", T.pack (show (plannedExecutor operation)))]
            checked <- withAdapterEnv (transactionFor document) operation $ do
              preflight <- adapterPreflight adapter operation prepared
              case preflight of
                Left reason -> pure (Left ("preflight refused: " <> reason))
                Right () -> first ("verification failed: " <>) . void <$> adapterVerify adapter operation prepared
            pure (either refused (const []) checked)
  where
    document = reviewedDocument reviewed

-- | EP-299: a disk snapshot's expiry, source and dependents are judged again before the
-- transaction starts, so a review that time overtook leaves nothing to close.
csiRefusals :: AdapterRegistry -> ReviewedPlan -> IO [AdmissionError]
csiRefusals registry reviewed =
  fmap concat . forM [entry | entry <- reviewOperations document, any csiMember (plannedResources (reviewPlannedOperation entry))] $ \entry -> do
    let operation = reviewPlannedOperation entry
    case (lookupAdapter registry (plannedExecutor operation), preparedFor reviewed entry) of
      (Right adapter, Right prepared) -> either (pure . AdmissionError "csi-snapshot") (const []) <$> withAdapterEnv (transactionFor document) operation (adapterPreflight adapter operation prepared)
      (adapter, prepared) -> pure [AdmissionError "csi-snapshot" reason | Left reason <- [void adapter, void prepared]]
  where
    document = reviewedDocument reviewed

-- | EP-172: while a release transition is open only its own reviews are
-- admitted, and a transition review opens or continues only the transition
-- it names. A review moving the same source to another payload supersedes it
-- (F130); admission runs only on an idle store. The refusal names the target
-- payload, whose CLI finishes the move.
transitionAdmission :: Maybe TransitionMarker -> Text -> [AdmissionError]
transitionAdmission open identity = case (open, parseTransitionReviewIdentity identity) of
  (Nothing, _) -> []
  -- EP-228 M1: the commit is moving the context pin; nothing is admitted
  -- until it finishes.
  (Just marker, _)
    | Just pin <- transitionFinalizing marker ->
        [ AdmissionError
            "transition-finalizing"
            ("the release transition from " <> transitionSource marker <> " is finalizing the context pin to " <> pin <> "; run platform transition commit with payload " <> transitionTarget marker <> "'s nagarectl to finish it")
        ]
  (Just marker, Just (source, _))
    | source == transitionSource marker -> []
  (Just marker, _) ->
    [ AdmissionError
        "open-transition"
        ( "a release transition from "
            <> transitionSource marker
            <> " to payload "
            <> transitionTarget marker
            <> " is open since "
            <> transitionStartedAt marker
            <> "; only that payload's nagarectl applies, resumes, recovers or closes it, and platform transition commit ends it"
        )
    ]

-- EP-183 M2: a new scheduled prune is admitted only while the retention
-- policy, evaluated now against the accepted receipts, places every pruned run
-- past policy. Inspect the stored scope member, rather than trusting a public
-- review's operation summary. Receipt-only recovery carries a distinct
-- accepted failed review and stays available through the existing provider
-- preflight.
scheduledPruneRetention ::
  InventoryStore ->
  IO (Either StoreError InventoryHistory) ->
  HeadManifest ->
  ReviewDocument ->
  IO (Either Text ())
scheduledPruneRetention store historyAt headValue document = do
  checked <- forM changed $ \(_, revision) -> do
    member <- readObject store (scopeKey (revisionDigest revision))
    pure $ do
      bytes <-
        first showText member
          >>= maybe
            (Left "reviewed scope member is missing")
            Right
      first showText (decodeScope bytes)
  case filter isNewScheduledPrune <$> sequence checked of
    Left err -> pure (Left err)
    Right [] -> pure (Right ())
    Right prunes -> do
      historical <- historyAt
      now <- getCurrentTime
      pure $ do
        history <- first showText historical
        scheduledPruneRetentionAdmission standardRetention now (historyAccepted history) prunes
  where
    changed =
      [ (scope, revision)
      | (scope, revision) <- Map.toAscList (reviewDesiredRevisions document)
      , Map.lookup scope (headAccepted headValue) /= Just revision
      ]

-- | No accepted managed declaration may disappear solely because a scope
-- revision was replaced. A reviewed retention proof is required for every
-- disappeared identity; a transferred identity remains in the desired set. A
-- confirmed-absent member that holds no data may instead carry an absence
-- proof (F58): a stateless member, or a durable member whose create never
-- started in a stopped application review.
retentionCoverage :: InventoryStore -> IO (Either StoreError InventoryHistory) -> ReviewDocument -> IO (Either Text (Map Executor [ResourceId]))
retentionCoverage store historyAt document = do
  historical <- historyAt
  desired <- traverse loadDesired (Map.elems (reviewDesiredRevisions document))
  unstartedResult <- case historical of
    Right loaded
      | not (Map.null absences) ->
          loadUnstartedApplicationCreates store (Set.fromList (map absenceOwner (Map.elems absences))) (historyHead loaded)
    _ -> pure (Right Set.empty)
  pure $ do
    history <- first showText historical
    unstarted <- first showText unstartedResult
    scopes <- sequence desired
    desiredDeclarations <-
      first
        showText
        ( Resource.composedDeclarations
            (Map.fromList [(Resource.scopeId scope, scope) | scope <- scopes])
        )
    oldDeclarations <-
      first
        showText
        ( Resource.composedDeclarations
            (fmap snd (historyAccepted history))
        )
    let desiredIds = Set.fromList (map Resource.declarationId desiredDeclarations)
        removedChildren =
          [ resource
          | Resource.ObservedChild resource _ _ _ _ <- oldDeclarations
          , Set.notMember resource desiredIds
          ]
        removed =
          Map.fromList
            [ (resource ^. #identity, (resource ^. #owner, revision, resource ^. #executor))
            | Resource.Managed resource <- oldDeclarations
            , Just (revision, _) <- [Map.lookup (resource ^. #owner) (historyAccepted history)]
            , Set.notMember (resource ^. #identity) desiredIds
            ]
        holdsNoData =
          Set.fromList
            [ resource ^. #identity
            | Resource.Managed resource <- oldDeclarations
            , resource ^. #dataPolicy == Stateless || Set.member (resource ^. #identity) unstarted
            ]
        proofs = reviewRetentions document
    unless
      (null removedChildren)
      (Left "observed controller children cannot disappear without retained child claims")
    let previouslyActive = Set.fromList (map Resource.declarationId oldDeclarations)
    unless
      ( Set.null
          ( Set.difference
              (Set.intersection desiredIds (Map.keysSet (headRetained (historyHead history))))
              previouslyActive
          )
      )
      (Left "retained logical identity cannot be reactivated without reviewed recovery")
    unless
      (Set.null (Set.intersection desiredIds (Map.keysSet (headCollected (historyHead history)))))
      (Left "collected logical identity cannot be reused after its deletion tombstone")
    unless
      ( Map.keysSet removed == Map.keysSet proofs `Set.union` Map.keysSet absences
          && Set.null (Map.keysSet proofs `Set.intersection` Map.keysSet absences)
      )
      (Left "removed managed resources require exactly one retained-incarnation or absence proof")
    forM_ (Map.toAscList absences) $ \(resource, proof) ->
      unless
        ( fmap (\(owner, revision, _) -> (owner, revision)) (Map.lookup resource removed)
            == Just (absenceOwner proof, absenceRevision proof)
            && Set.member resource holdsNoData
        )
        (Left "absence proof names a resource that holds data or differs from accepted ownership history")
    forM_ (Map.toAscList proofs) $ \(resource, proof) ->
      unless
        ( fmap (\(owner, revision, _) -> (owner, revision)) (Map.lookup resource removed)
            == Just (retentionOwner proof, retentionRevision proof)
        )
        (Left "retention proof differs from accepted resource ownership history")
    pure
      ( Map.fromListWith
          (<>)
          [(executor, [resource]) | (resource, (_, _, executor)) <- Map.toAscList removed]
      )
  where
    absences = reviewAbsences document
    loadDesired revision = do
      let key = scopeKey (revisionDigest revision)
      loaded <- readObject store key
      pure $ do
        bytes <- first showText loaded >>= maybe (Left "desired scope member is missing") Right
        unless
          (contentDigest bytes == revisionDigest revision)
          (Left "desired scope member digest mismatch")
        first showText (decodeScope bytes)

-- | Migration admission transfers the old physical incarnation into retained
-- history. Its source-binding proof must still hold before that transfer. The
-- BackUpSource adapter contract checks that original source; it must not depend
-- on effects of PrepareDestination. This is an authority check, never a resume
-- prerequisite or a sweep of future operations' readiness conditions.
migrationAdmissionChecks :: AdapterRegistry -> ReviewedPlan -> IO [AdmissionError]
migrationAdmissionChecks registry reviewed = fmap concat $ forM sources $ \entry ->
  case (lookupAdapter registry (plannedExecutor (reviewPlannedOperation entry)), preparedFor reviewed entry) of
    (Right adapter, Right prepared) -> do
      checked <- adapterPreflight adapter (reviewPlannedOperation entry) prepared
      pure [AdmissionError "migration-source" reason | Left reason <- [checked]]
    (Left reason, _) -> pure [AdmissionError "adapter" reason]
    (_, Left reason) -> pure [AdmissionError "native-bundle" reason]
  where
    sources =
      [ entry
      | entry <- reviewOperations (reviewedDocument reviewed)
      , plannedAction (reviewPlannedOperation entry) == MigrateResource BackUpSource
      ]

-- | Reconstruct both declarations from immutable scope members before the
-- accepted head can advance. migrationAdmissionChecks rechecks source identity
-- while the writer lock is held, before this authority transfer.
migrationCoverage :: InventoryStore -> IO (Either StoreError InventoryHistory) -> ReviewDocument -> IO (Either Text ())
migrationCoverage _ _ document | Map.null (reviewMigrations document) = pure (Right ())
migrationCoverage store historyAt document = do
  historical <- historyAt
  desired <- traverse loadDesired (Map.elems (reviewDesiredRevisions document))
  pure $ do
    history <- first showText historical
    scopes <- sequence desired
    desiredDeclarations <-
      first
        showText
        ( Resource.composedDeclarations
            (Map.fromList [(Resource.scopeId scope, scope) | scope <- scopes])
        )
    oldDeclarations <-
      first
        showText
        ( Resource.composedDeclarations
            (fmap snd (historyAccepted history))
        )
    let oldManaged =
          Map.fromList
            [(resource ^. #identity, resource) | Resource.Managed resource <- oldDeclarations]
        newManaged =
          Map.fromList
            [(resource ^. #identity, resource) | Resource.Managed resource <- desiredDeclarations]
        migratedPairs =
          [ (source, destination)
          | resourceId <- Map.keys (reviewMigrations document)
          , Just source <- [Map.lookup resourceId oldManaged]
          , Just destination <- [Map.lookup resourceId newManaged]
          ]
    forM_ (Map.toAscList (reviewMigrations document)) $ \(resourceId, proof) -> do
      source <-
        maybe
          (Left "migration source declaration is missing")
          Right
          (Map.lookup resourceId oldManaged)
      destination <-
        maybe
          (Left "migration destination declaration is missing")
          Right
          (Map.lookup resourceId newManaged)
      let sourceClaims = Set.fromList (map snd (NE.toList (Resource.claimsOf (Resource.Managed source))))
          destinationClaims = Set.fromList (map snd (NE.toList (Resource.claimsOf (Resource.Managed destination))))
      unless
        ( source ^. #owner == migrationProofOwner proof
            && fmap fst (Map.lookup (migrationProofOwner proof) (historyAccepted history))
              == Just (migrationProofRevision proof)
            && source ^. #owner == destination ^. #owner
            && source ^. #address == migrationProofSourceAddress proof
            && destination ^. #address == migrationProofDestinationAddress proof
            && migrationPoliciesCompatible migratedPairs source destination
            && Set.null (Set.intersection sourceClaims destinationClaims)
            && case (source ^. #dataPolicy, migrationProofContract proof) of
              (Stateless, StatelessMigration) -> True
              (Durable _, DurableMigration {}) -> True
              _ -> False
        )
        (Left "migration proof differs from historical or destination declaration")
    pure ()
  where
    loadDesired revision = do
      let key = scopeKey (revisionDigest revision)
      loaded <- readObject store key
      pure $ do
        bytes <- first showText loaded >>= maybe (Left "migration destination scope is missing") Right
        unless
          (contentDigest bytes == revisionDigest revision)
          (Left "migration destination scope digest mismatch")
        first showText (decodeScope bytes)

-- | EP-247 D5: a deployer's review is bounded again by the delegation the
-- admitted head records. A revoked or narrowed delegation refuses a review
-- saved before it, before any journal event.
delegationAdmission :: InventoryStore -> IO (Either StoreError InventoryHistory) -> HeadManifest -> ReviewDocument -> IO (Either (NonEmpty AdmissionError) ())
delegationAdmission store historyAt headValue document = case reviewActor document of
  OperatorActor _ -> pure (Right ())
  DeployerActor deployer -> do
    historical <- historyAt
    loaded <- changedScopes store headValue document
    pure $ case (,) <$> first showText historical <*> loaded of
      Left reason -> Left (AdmissionError "delegation-bounds" reason :| [])
      Right (history, replacedScopes) ->
        first
          (fmap (\violation -> AdmissionError (violation ^. #code) (renderViolation violation)))
          ( admittedDelegationViolations
              deployer
              (fmap snd (historyAccepted history))
              replacedScopes
              [scope | scope <- Map.keys (headAccepted headValue), Map.notMember scope (reviewDesiredRevisions document)]
              (Map.keys (reviewCollections document))
          )

-- | The scopes a review changes, as its desired revisions store them.
changedScopes :: InventoryStore -> HeadManifest -> ReviewDocument -> IO (Either Text [Resource.ScopeDeclaration])
changedScopes store headValue document =
  sequence <$> forM changed load
  where
    changed = [revision | (scope, revision) <- Map.toAscList (reviewDesiredRevisions document), Map.lookup scope (headAccepted headValue) /= Just revision]
    load revision = do
      member <- readObject store (scopeKey (revisionDigest revision))
      pure $ do
        bytes <- first showText member >>= maybe (Left "a desired scope of the review is missing") Right
        unless (contentDigest bytes == revisionDigest revision) (Left "a desired scope of the review changed")
        first showText (decodeScope bytes)

-- | EP-299: Google trusts whoever controls the disk CSI controller's Kubernetes account,
-- so a review saved before that trust was accepted may not take its namespace after.
csiReservationAdmission :: InventoryStore -> IO (Either StoreError InventoryHistory) -> HeadManifest -> ReviewDocument -> IO (Either Text ())
csiReservationAdmission store historyAt headValue document = do
  historical <- historyAt
  loaded <- changedScopes store headValue document
  pure $ do
    history <- first showText historical
    replaced <- loaded
    case csiProposalConflicts
      False
      (fmap snd (historyAccepted history))
      [resource | (identity, (_, resource)) <- Map.toList (historyRetained history), Map.notMember identity (reviewCollections document)]
      replaced
      [scope | scope <- Map.keys (headAccepted headValue), Map.notMember scope (reviewDesiredRevisions document)] of
      [] -> Right ()
      conflicts -> Left (T.intercalate "; " conflicts)
