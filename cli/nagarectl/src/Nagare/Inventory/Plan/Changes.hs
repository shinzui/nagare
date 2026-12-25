-- | Changes responsibilities; internal implementation behind Nagare.Inventory.Plan.
module Nagare.Inventory.Plan.Changes
  ( candidateDesiredRevisions
  , planChanges
  )
where

import Data.Aeson (KeyValue ((.=)), ToJSON (toJSON), object)
import Data.Generics.Labels ()
import Data.List (sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Database.AppDatabase.Catalog (credentialMissingCode, grantDriftCode, readerDefinerCode, readerInvokerCode)
import Nagare.Dsl.Prelude hiding ((.=), (<.>))
import Nagare.Inventory.Adapter
  ( MigrationStage
      ( AdmitWrites
      , BackUpSource
      , FenceWriters
      , PrepareDestination
      , RetainSource
      , SwitchConsumers
      , TransferState
      , VerifyDestination
      )
  , ObservationSet
  , OperationAction
    ( AdoptResource
    , CreateResource
    , MigrateResource
    , OpenMaintenanceSession
    , ReplaceStuckPod
    , RestoreLiveDatabase
    , RetireResource
    , RunDeclaredOperation
    , UpdateResource
    , VerifyResource
    )
  , PlannedOperation (..)
  , ResourceObservation
    ( ConfirmedAbsent
    , ObservationUnavailable
    , ObservedDrifted
    , ObservedForeign
    , ObservedPresent
    , ObservedReplacementRequired
    , ObservedUnowned
    )
  , artifactOwnershipCode
  , observationMap
  , observationStuck
  )
import Nagare.Inventory.CloudCollection (cloudCollectionPolicyOnly)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Identity (IdentityCheck (..), checkedPhysical)
import Nagare.Inventory.Journal (mkOperationId, operationIdText)
import Nagare.Inventory.Migration.Types
  ( ValidatedMigration
      ( validatedContract
      , validatedDestination
      , validatedDestinationAbsence
      , validatedSource
      , validatedSourcePhysical
      )
  , migrationStageDigest
  )
import Nagare.Inventory.Plan.Lifecycle
  ( combineDecisions
  , validateLifecycleDecisions
  , validatePairedMigrations
  )
import Nagare.Inventory.Plan.Observation
  ( affectedManagedIds
  , observationRequirements
  )
import Nagare.Inventory.Plan.Types
  ( AbsenceProof (..)
  , ChangeProposal (..)
  , InventoryHistory (..)
  , LifecycleDecisionKind (..)
  , LifecycleDecisions (..)
  , LifecycleProposal (..)
  , MigrationProof (..)
  , ObservationRequirements (..)
  , PlanError (..)
  , RebindProof (..)
  , RetentionProof (..)
  , freshDataScopes
  , heldForRestore
  , historyComposition
  , historyDeclarations
  , historyReservations
  , revisionEntries
  )
import Nagare.Inventory.Plan.ValidationRequirements (separateValidations)
import Nagare.Inventory.Store
  ( HeadManifest
      ( headActiveTransaction
      , headBinding
      , headCollected
      , headDataFence
      , headIncarnations
      , headRetained
      )
  , RetainedIncarnation
    ( retainedOwner
    , retainedPhysical
    , retainedRevision
    )
  , ScopeRevision (ScopeRevision, revisionGeneration)
  )
import Nagare.Resource.Inventory
  ( CompositionCandidate
  , Declaration (Managed, ObservedChild)
  , Executor
    ( AccessExecutor
    , AppDatabaseExecutor
    , ArtifactExecutor
    , BrokerExecutor
    , CdnExecutor
    , CloudFoundationExecutor
    , HelmExecutor
    , KubernetesExecutor
    , PulumiExecutor
    )
  , ManagedResource (dependencies, source)
  , OperationKind
    ( ActivateHost
    , CreateLogicalCache
    , DrainSessions
    , MaintainData
    , PreDeployHook
    , PruneHostImage
    , PublishRelease
    , PurgeCdnCache
    , PurgeCdnZone
    , RestoreLiveData
    , ResumeSessions
    , RotateCredential
    , SchemaMigration
    , StartVm
    , StopVm
    )
  , ScopeChange (CollectRetained, ReplaceScope, RetireScope)
  , candidateBase
  , candidateChanges
  , candidateGenerations
  , candidateInventory
  , candidateReservations
  , declarationDependencies
  , declarationId
  , inventoryBinding
  , inventoryDeclarations
  , inventoryScopes
  , requiresMigration
  , scopeBundles
  , scopeId
  )
import Nagare.Resource.Policy
  ( DataPolicy (Durable, Stateless)
  , RecoveryClass (Idempotent, OperatorRecovery, VerifyBeforeRetry)
  , RetirementIntent (RetainResources)
  )
import Nagare.Resource.Reference
  ( Capability (NixCachePublicKey)
  , Dependency (Consumes, OrderedAfter, ReadyAfter)
  , SomeRef (SomeRef)
  , refProducer
  , refSignature
  )
import Nagare.Resource.Types
  ( PhysicalIdentity
  , ProviderAddress (Kubernetes)
  , ResourceId
  , ScopeId
  , SourceLocation (SourceLocation)
  , digestText
  , nameText
  , scopeKind
  )
import Nagare.Resource.Wire
  ( canonicalValue
  , encodeCanonicalScope
  )

-- | The review's desired vector is determined by the candidate alone. A
-- provider that captures private fence evidence before planning must use the
-- same canonical revisions that the resulting proposal will publish.
candidateDesiredRevisions :: CompositionCandidate -> Map ScopeId ScopeRevision
candidateDesiredRevisions candidate =
  Map.mapWithKey
    ( \scope declaration ->
        ScopeRevision
          (candidateGenerations candidate Map.! scope)
          (contentDigest (encodeCanonicalScope declaration))
    )
    (inventoryScopes (candidateInventory candidate))

planChanges :: CompositionCandidate -> LifecycleDecisions -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) ChangeProposal
planChanges candidate decisions history observations = do
  unless (null structuralErrors) (Left (NE.fromList structuralErrors))
  case decisions of
    LifecycleDecisions (Just (reviewed, reviewedHistory)) _ _
      | reviewed /= candidate ->
          Left
            ( PlanError
                "stale-lifecycle-candidate"
                "lifecycle decisions were validated for a different composition candidate"
                []
                :| []
            )
      | reviewedHistory /= history ->
          Left
            ( PlanError
                "stale-lifecycle-history"
                "lifecycle decisions were validated for a different inventory history"
                []
                :| []
            )
    _ -> pure ()
  let (submitted, migrations) = case decisions of
        LifecycleDecisions _ values migrationValues -> (values, migrationValues)
  ordinary <-
    validateLifecycleDecisions
      candidate
      history
      observations
      [proposal | proposal <- Map.elems submitted, lifecycleDecision proposal /= ApproveMigration]
  migrationDecisions <- validatePairedMigrations candidate history observations migrations
  checkedDecisions@(LifecycleDecisions _ checked _) <- combineDecisions ordinary migrationDecisions
  unless
    (submitted == checked)
    ( Left
        ( PlanError
            "stale-lifecycle-evidence"
            "lifecycle decision evidence differs from current candidate and observations"
            []
            :| []
        )
    )
  let absences = buildAbsenceProofs candidate history observations
  (operations, validations) <- buildOperations candidate checkedDecisions history observations
  retentions <- buildRetentionProofs candidate checkedDecisions history observations
  collections <- buildCollectionProofs candidate checkedDecisions history observations
  let migrationProofs = buildMigrationProofs checkedDecisions
      rebinds = buildRebindProofs checkedDecisions history observations
      rebuilds = Map.fromList [(resource, proof) | (resource, decision) <- Map.toList checked, ApproveRebuild proof <- [lifecycleDecision decision]]
  let desiredScopes = inventoryScopes (candidateInventory candidate)
      scopeMembers = Map.fromList [(contentDigest bytes, bytes) | declaration <- Map.elems desiredScopes, let bytes = encodeCanonicalScope declaration]
      desiredRevisions = candidateDesiredRevisions candidate
      candidateBytes =
        either (error . T.unpack) id $
          canonicalValue $
            object
              [ "binding" .= inventoryBinding (candidateInventory candidate)
              , "base" .= revisionEntries baseRevisions
              , "desired" .= revisionEntries desiredRevisions
              , "changes" .= map (T.pack . show) (NE.toList (candidateChanges candidate))
              ]
  pure
    ChangeProposal
      { proposalBinding = inventoryBinding (candidateInventory candidate)
      , proposalBase = baseRevisions
      , proposalDesired = desiredRevisions
      , proposalScopes = scopeMembers
      , proposalCandidateDigest = contentDigest candidateBytes
      , proposalOperations = sortOn (operationIdText . plannedOperationId) operations
      , proposalValidations = sortOn (operationIdText . plannedOperationId) validations
      , proposalRetentions = retentions
      , proposalCollections = collections
      , proposalMigrations = migrationProofs
      , proposalAbsences = absences
      , proposalRebinds = rebinds
      , proposalRebuilds = rebuilds
      }
  where
    baseRevisions = fmap fst (historyAccepted history)
    observed = observationMap observations
    requirements = observationRequirements candidate history
    missing = Set.toAscList (requiredResources requirements `Set.difference` Map.keysSet observed)
    unavailableWithReasons = [(resource, reason) | (resource, ObservationUnavailable reason) <- Map.toAscList observed, Set.member resource (requiredResources requirements)]
    accessResources = Set.fromList (Map.findWithDefault [] AccessExecutor (requirementsByExecutor requirements))
    appDatabaseResources = Set.fromList (Map.findWithDefault [] AppDatabaseExecutor (requirementsByExecutor requirements))
    -- Access, artifact ownership and app database refusal reasons are fixed strings; others may carry provider output.
    printable resource reason =
      Set.member resource accessResources
        || artifactOwnershipCode `T.isPrefixOf` reason
        || (Set.member resource appDatabaseResources && any (`T.isPrefixOf` reason) [grantDriftCode, credentialMissingCode, readerDefinerCode, readerInvokerCode])
    unavailable = [resource | (resource, reason) <- unavailableWithReasons, not (printable resource reason)]
    unavailableAccess =
      Map.toAscList (Map.fromListWith (flip (<>)) [(reason, [resource]) | (resource, reason) <- unavailableWithReasons, printable resource reason])
    historyGenerations = fmap (revisionGeneration . fst) (historyAccepted history)
    structuralErrors =
      [PlanError "context-binding" "candidate belongs to a different context or provider target" [] | inventoryBinding (candidateInventory candidate) /= headBinding (historyHead history)]
        <> [ PlanError "active-transaction" "resume or resolve the active inventory transaction before planning another review" []
           | Just _ <- [headActiveTransaction (historyHead history)]
           ]
        <> [ PlanError "active-data-fence" "recover and verify the live data fence before planning another review" []
           | Just _ <- [headDataFence (historyHead history)]
           ]
        <> [PlanError "base-revision" "candidate base scope generations do not match the accepted store head" [] | candidateBase candidate /= historyGenerations]
        <> [PlanError "reservation-history" "candidate retained address reservations differ from the authoritative store" [] | candidateReservations candidate /= historyReservations history]
        <> [ PlanError "retained-reactivation" "a retained logical resource requires a reviewed restore or migration before becoming desired again" retainedReactivations
           | not (null retainedReactivations)
           ]
        <> [ PlanError "collected-reactivation" "a collected logical resource has a deletion tombstone and cannot be silently reused" collectedReactivations
           | not (null collectedReactivations)
           ]
        <> [PlanError "accepted-contributions" "accepted scopes cannot be composed into their effective resources" [] | either (const True) (const False) (historyComposition history)]
        <> [PlanError "observation-coverage" "required resource was not observed" missing | not (null missing)]
        <> [PlanError "observation-unavailable" "required resource observation is unavailable" unavailable | not (null unavailable)]
        <> [PlanError "observation-unavailable" ("required resource observation is unavailable: " <> reason) resources | (reason, resources) <- unavailableAccess]
    retainedReactivations =
      Set.toAscList
        ( Set.filter
            ( \resource ->
                Map.notMember
                  resource
                  ( Map.fromList
                      [(declarationId declaration, ()) | declaration <- historyDeclarations history]
                  )
            )
            ( Set.intersection
                (Map.keysSet (headRetained (historyHead history)))
                (Set.fromList (map declarationId (inventoryDeclarations (candidateInventory candidate))))
            )
        )
    collectedReactivations =
      Set.toAscList
        ( Set.intersection
            (Map.keysSet (headCollected (historyHead history)))
            (Set.fromList (map declarationId (inventoryDeclarations (candidateInventory candidate))))
        )

buildMigrationProofs :: LifecycleDecisions -> Map ResourceId MigrationProof
buildMigrationProofs (LifecycleDecisions _ _ migrations) = Map.map one migrations
  where
    one (migration, _) =
      let (revision, source) = validatedSource migration
          destination = validatedDestination migration
       in MigrationProof
            (source ^. #owner)
            revision
            (validatedSourcePhysical migration)
            (source ^. #address)
            (destination ^. #address)
            (validatedDestinationAbsence migration)
            (validatedContract migration)

-- | F58: members a retirement or scope replacement removes that are confirmed
-- absent and hold no data leave history without a retention proof. That is a
-- stateless member, or a durable member whose create never started in a
-- stopped application review. There is nothing to retain, and a retention
-- proof would name an object that does not exist.
buildAbsenceProofs :: CompositionCandidate -> InventoryHistory -> ObservationSet -> Map ResourceId AbsenceProof
buildAbsenceProofs candidate history observations =
  Map.fromList
    [ (resourceId, AbsenceProof (resource ^. #owner) revision evidence)
    | Managed resource <- historyDeclarations history
    , let resourceId = resource ^. #identity
    , Set.notMember resourceId desired
    , Set.member (resource ^. #owner) (removingScopes candidate)
    , Just (ConfirmedAbsent evidence) <- [Map.lookup resourceId (observationMap observations)]
    , resource ^. #dataPolicy == Stateless || Set.member resourceId (historyUnstartedCreates history)
    , Just (revision, _) <- [Map.lookup (resource ^. #owner) (historyAccepted history)]
    ]
  where
    desired = Set.fromList (map declarationId (inventoryDeclarations (candidateInventory candidate)))

-- | Scopes whose removed members need a lifecycle decision.
removingScopes :: CompositionCandidate -> Set ScopeId
removingScopes candidate =
  Set.fromList
    [ scope
    | change <- NE.toList (candidateChanges candidate)
    , Just scope <-
        [ case change of
            RetireScope owner RetainResources -> Just owner
            ReplaceScope replacement -> Just (scopeId replacement)
            _ -> Nothing
        ]
    ]

-- | BUG-9: completed migration Jobs a scope replacement no longer declares.
-- A migration Job is named after its image so a new image runs its
-- migrations in a new Job; the previous one is an execution record holding
-- no data. It is retained, never deleted, without an operator decision, so
-- an image change cannot strand it. Only a stateless member that an accepted
-- schema migration ran on qualifies, and only under 'ReplaceScope'.
supersededMigrationJobs :: CompositionCandidate -> InventoryHistory -> Set ResourceId
supersededMigrationJobs candidate history = jobs <> Set.fromList [p | Managed r <- old, Set.member (r ^. #identity) jobs, OrderedAfter p <- r ^. #dependencies, Set.member p prerequisites]
  where
    -- A superseded migration Job's own prerequisite Job (the cache's config check) goes with it.
    old = historyDeclarations history
    supersedable resource = Set.notMember (resource ^. #identity) desired && Set.member (resource ^. #owner) replaced && resource ^. #dataPolicy == Stateless
    jobs = Set.fromList [resource ^. #identity | Managed resource <- old, supersedable resource, Set.member (resource ^. #identity) migrated]
    prerequisites = Set.fromList [resource ^. #identity | Managed resource <- old, supersedable resource, Kubernetes _ "batch" kind _ _ <- [resource ^. #address], nameText kind == "job"]
    desired = Set.fromList (map declarationId (inventoryDeclarations (candidateInventory candidate)))
    replaced = Set.fromList [scopeId scope | ReplaceScope scope <- NE.toList (candidateChanges candidate)]
    migrated =
      Set.fromList
        [ resource
        | (_, declaration) <- Map.elems (historyAccepted history)
        , bundle <- scopeBundles declaration
        , operation <- bundle ^. #operations
        , operation ^. #operationKind == SchemaMigration
        , resource <- NE.toList (operation ^. #affects)
        ]

buildRetentionProofs :: CompositionCandidate -> LifecycleDecisions -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) (Map ResourceId RetentionProof)
buildRetentionProofs candidate (LifecycleDecisions _ decisions _) history observations = do
  unless
    (null disappearingChildren)
    (Left (PlanError "retained-child-history" "retirement of observed controller children requires retained child claims" disappearingChildren :| []))
  Map.fromList <$> traverse one selected
  where
    desired = Set.fromList (map declarationId (inventoryDeclarations (candidateInventory candidate)))
    disappearingChildren =
      [ resource
      | ObservedChild resource _ _ _ _ <- historyDeclarations history
      , Set.notMember resource desired
      ]
    absent = buildAbsenceProofs candidate history observations
    superseded = supersededMigrationJobs candidate history
    -- Admission counts removed members over composed history, which includes
    -- contribution targets owned by the scope; prove exactly that set (F40).
    selected =
      [ (resource ^. #identity, resource)
      | Managed resource <- historyDeclarations history
      , Set.notMember (resource ^. #identity) desired
      , Set.member (resource ^. #owner) (removingScopes candidate)
      , Map.notMember (resource ^. #identity) absent
      ]
    one (resourceId, resource) = case ( Map.lookup resourceId decisions
                                      , Map.lookup resourceId (observationMap observations)
                                      , Map.lookup (resource ^. #owner) (historyAccepted history)
                                      ) of
      (Just decision, Just (ObservedPresent physical), Just (revision, _))
        | lifecycleDecision decision `elem` [ApproveRetirement, ApprovePrune] ->
            -- F51: retain the accepted incarnation. An object that replaced it
            -- outside review never enters retained history; N1: the proof
            -- names it, so admission verifies the replacement still stands.
            Right (resourceId, retentionFor (resource ^. #owner) revision (headIncarnations (historyHead history)) resourceId physical)
      (Nothing, Just (ObservedPresent physical), Just (revision, _))
        | Set.member resourceId superseded ->
            -- BUG-9: a superseded migration Job is retained the same way.
            Right (resourceId, retentionFor (resource ^. #owner) revision (headIncarnations (historyHead history)) resourceId physical)
      _ -> Left (PlanError "retention-proof" "retired resource lacks a reviewed present incarnation" [resourceId] :| [])

-- | A retention proof names the recorded incarnation (F51). When the live
-- object replaced it outside review, the proof also names the replacement
-- (ADR 27, N1), so a replaced member can still be retired.
retentionFor :: ScopeId -> ScopeRevision -> Map ResourceId PhysicalIdentity -> ResourceId -> PhysicalIdentity -> RetentionProof
retentionFor owner revision recorded resource live = case checkedPhysical recorded resource live of
  IdentityReplaced accepted _ -> RetentionProof owner revision accepted (Just live)
  _ -> RetentionProof owner revision live Nothing

-- | ADR 27 §3: each approved rebind names the identity it supersedes (none
-- for a member never recorded) and the live object it records.
buildRebindProofs :: LifecycleDecisions -> InventoryHistory -> ObservationSet -> Map ResourceId RebindProof
buildRebindProofs (LifecycleDecisions _ decisions _) history observations =
  Map.fromList
    [ (resource, RebindProof (Map.lookup resource (headIncarnations (historyHead history))) live)
    | (resource, decision) <- Map.toList decisions
    , lifecycleDecision decision == ApproveRebind
    , Just (ObservedPresent live) <- [Map.lookup resource (observationMap observations)]
    ]

buildCollectionProofs :: CompositionCandidate -> LifecycleDecisions -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) (Map ResourceId RetentionProof)
buildCollectionProofs candidate (LifecycleDecisions _ decisions _) history observations =
  Map.union pruned . Map.fromList <$> traverse one selected
  where
    -- EP-299: a prune collects what the same review retains.
    pruned = Map.fromList [(resource, RetentionProof owner revision physical Nothing) | (resource, decision) <- Map.toList decisions, lifecycleDecision decision == ApprovePrune, Managed old <- historyDeclarations history, old ^. #identity == resource, let owner = old ^. #owner, Just (revision, _) <- [Map.lookup owner (historyAccepted history)], Just (ObservedPresent physical) <- [Map.lookup resource (observationMap observations)]]
    selected = [resource | CollectRetained resource <- NE.toList (candidateChanges candidate)]
    one resource = case ( Map.lookup resource decisions
                        , Map.lookup resource (historyRetained history)
                        , Map.lookup resource (observationMap observations)
                        ) of
      (Just decision, Just (incarnation, _), Just (ObservedPresent physical))
        | lifecycleDecision decision `elem` [ApproveCollection, ApprovePrune]
        , physical == retainedPhysical incarnation ->
            Right
              ( resource
              , RetentionProof
                  (retainedOwner incarnation)
                  (retainedRevision incarnation)
                  physical
                  Nothing
              )
      _ -> Left (PlanError "collection-proof" "collection lacks an exact retained incarnation proof" [resource] :| [])

-- | The review's operations and its validation requirements (EP-225 M2): a
-- verification only a bootstrap review asks for proves an unchanged member
-- freshly at admission and is never journaled, so no operation waits on it.
buildOperations :: CompositionCandidate -> LifecycleDecisions -> InventoryHistory -> ObservationSet -> Either (NonEmpty PlanError) ([PlannedOperation], [PlannedOperation])
buildOperations candidate (LifecycleDecisions _ decisions migrations) history observations =
  if null errors then Right (separateValidations bootstrapValidated (map addDependencies preliminary <> map snd declaredOperations)) else Left (NE.fromList errors)
  where
    bootstrapValidated =
      Set.fromList
        [ resourceId
        | bootstrapReview
        , (resourceId, resource, Just old, _) <- desiredManaged
        , sameManaged old resource && resource ^. #executor `elem` [KubernetesExecutor, HelmExecutor]
        , Set.notMember (resource ^. #owner) unconvergedSelectedScopeIds && Set.notMember resourceId requiredTopics
        ]
    desiredDeclarations = Map.fromList [(declarationId declaration, declaration) | declaration <- inventoryDeclarations (candidateInventory candidate)]
    -- Accepted markers stay composed during ordinary reviews; only selecting one requests the
    -- bootstrap-wide verification. One already published over converged scopes publishes nothing (F124).
    bootstrapReview =
      any
        (not . markerSettled)
        [ resource
        | ReplaceScope scope <- NE.toList (candidateChanges candidate)
        , bundle <- scopeBundles scope
        , Managed resource <- bundle ^. #declarations
        , resource ^. #source . #file == "generated:bootstrap"
        ]
    markerSettled marker =
      maybe False (`sameManaged` marker) (Map.lookup (marker ^. #identity) oldDeclarations)
        && all
          scopeConverged
          [ scopeId scope
          | scope <- Map.elems (inventoryScopes (candidateInventory candidate))
          , scopeKind (scopeId scope) == scopeKind (marker ^. #owner)
          ]
        && all memberAsAccepted desiredManaged
    scopeConverged owner = case Map.lookup owner (historyAccepted history) of
      Just (revision, _) -> Map.lookup owner (historyConverged history) == Just revision
      Nothing -> False
    memberAsAccepted = \case
      (resourceId, resource, Just old, Just (ObservedPresent _)) ->
        sameManaged old resource && Map.notMember resourceId (observationStuck observations)
      _ -> False
    oldDeclarations = Map.fromList [(declarationId declaration, declaration) | declaration <- historyDeclarations history]
    oldOperations =
      Map.fromList
        [ (operation ^. #identity, operation)
        | (_, scope) <- Map.elems (historyAccepted history)
        , bundle <- scopeBundles scope
        , operation <- bundle ^. #operations
        ]
    -- Converged scope revisions retain proof of unchanged forward-only
    -- operations. Kubernetes TTL can remove migration Jobs, while host
    -- activation and artifact publication retain their verified receipts in
    -- the journal. A missing artifact still gets a focused create operation.
    -- A fresh rebuild runs its scope's operations again (F142), but not a drain or resume of the lost server's sessions.
    provenOperations =
      Map.fromList
        [ (operation ^. #identity, operation)
        | (scope, (revision, declaration)) <- Map.toAscList (historyAccepted history)
        , Map.lookup scope (historyConverged history) == Just revision
        , operation <- concatMap (^. #operations) (scopeBundles declaration)
        , convergedOnly operation && (Set.notMember scope (freshDataScopes decisions desiredDeclarations) || operation ^. #operationKind `elem` [DrainSessions, ResumeSessions])
        ]
    operationIsProven operation =
      convergedOnly operation
        && Map.lookup (operation ^. #identity) provenOperations == Just operation
    -- A logical cache is observed as its own resource, so an absent or
    -- drifted cache plans its create or update; an unchanged configure on a
    -- converged scope has nothing left to do (F124).
    convergedOnly operation =
      forwardOnly operation || operation ^. #operationKind == CreateLogicalCache
    forwardOnly operation =
      operation ^. #operationKind
        `elem` [SchemaMigration, PreDeployHook, ActivateHost, MaintainData, RestoreLiveData, PurgeCdnCache, PurgeCdnZone, StartVm, StopVm, PruneHostImage, RotateCredential, DrainSessions, ResumeSessions]
        || ( operation ^. #operationKind == PublishRelease
               && all isArtifact (NE.toList (operation ^. #affects))
           )
    isArtifact resourceId = case Map.lookup resourceId oldDeclarations of
      Just (Managed resource) -> resource ^. #executor == ArtifactExecutor
      _ -> False
    provenMigrationJobs =
      Set.fromList
        [ resource
        | scope <- Map.elems (inventoryScopes (candidateInventory candidate))
        , bundle <- scopeBundles scope
        , operation <- bundle ^. #operations
        , operationIsProven operation
        , resource <- NE.toList (operation ^. #affects)
        , Just (Managed affected) <- [Map.lookup resource desiredDeclarations]
        , isMigrationJob (affected ^. #address)
        ]
    observed = observationMap observations
    selectedIds = affectedManagedIds candidate history
    desiredManaged =
      [ (resource ^. #identity, resource, Map.lookup (resource ^. #identity) oldDeclarations, Map.lookup (resource ^. #identity) observed)
      | Managed resource <- Map.elems desiredDeclarations
      , Set.member (resource ^. #identity) selectedIds
      ]
    selectedScopeIds =
      Set.fromList
        [scopeId scope | ReplaceScope scope <- NE.toList (candidateChanges candidate)]
    unconvergedSelectedScopeIds =
      Set.filter
        ( \owner ->
            case Map.lookup owner (historyAccepted history) of
              Just (revision, _) -> Map.lookup owner (historyConverged history) /= Just revision
              Nothing -> False
        )
        selectedScopeIds
    requiredTopics =
      Set.fromList
        [ target
        | Managed consumer <- Map.elems desiredDeclarations
        , Set.member (consumer ^. #owner) selectedScopeIds
        , dependency <- consumer ^. #dependencies
        , let target = dependencyResource dependency
        , Just (Managed producer) <- [Map.lookup target desiredDeclarations]
        , producer ^. #executor == BrokerExecutor
        ]
    retired = [(resource, declaration) | (resource, declaration@(Managed _)) <- Map.toAscList oldDeclarations, Map.notMember resource desiredDeclarations]
    selectedCollections =
      [ (resourceId, resource)
      | CollectRetained resourceId <- NE.toList (candidateChanges candidate)
      , Just (_, resource) <- [Map.lookup resourceId (historyRetained history)]
      ]
    classified = map classifyDesired desiredManaged
    errors =
      concatMap fst classified
        <> concatMap retireError retired
        <> [ PlanError
               "operation-revision-required"
               "a declared operation changed under the same identity; use a new release or operation key"
               [operation ^. #identity]
           | (operation, _) <- declaredSeeds
           , operation ^. #operationKind == PreDeployHook
           , Just previous <- [Map.lookup (operation ^. #identity) oldOperations]
           , previous /= operation
           ]
        <> [ PlanError "collection-decision" "retained collection lacks a validated lifecycle decision" [resourceId]
           | (resourceId, _) <- selectedCollections
           , not (decisionIs ApproveCollection resourceId || decisionIs ApprovePrune resourceId)
           ]
    preliminary = groupPulumiCreates preliminaryRaw
    preliminaryRaw =
      mapMaybe snd classified
        <> mapMaybe retireOperation retired
        <> concatMap migrationOperations (Map.toAscList migrations)
        <> [resourceOperation RetireResource resource | (_, resource) <- selectedCollections]
    -- Pulumi saved plans describe one stack snapshot. Independent plans for
    -- resources in that stack become stale as soon as the first one applies.
    -- F114: an existing member ordered after one the group creates must wait
    -- for the group, which may itself wait for that member, so it joins the
    -- group; the group's saved plan holds it unchanged.
    groupPulumiCreates operations =
      [operation | operation <- operations, isNothing (pulumiCreateOwner operation), not (joinsGroup operation)]
        <> [groupOwner (ownerOperations <> filter ((== Just owner) . pulumiOwner VerifyResource) joining) | (owner, ownerOperations) <- Map.toAscList creates]
      where
        creates = Map.fromListWith (<>) [(owner, [operation]) | operation <- operations, Just owner <- [pulumiCreateOwner operation]]
        joining = filter joinsGroup operations
        joinsGroup operation = case (pulumiOwner VerifyResource operation, NE.toList (plannedResources operation)) of
          (Just owner, [resourceId]) | Just grouped <- Map.lookup owner creates -> orderedAfterAny (Set.fromList (concatMap (NE.toList . plannedResources) grouped)) resourceId
          _ -> False
    pulumiCreateOwner = pulumiOwner CreateResource
    pulumiOwner action operation = case (plannedAction operation, plannedExecutor operation, NE.toList (plannedResources operation)) of
      (planned, PulumiExecutor, [resourceId]) | planned == action -> case Map.lookup resourceId desiredDeclarations of
        Just (Managed resource) -> Just (resource ^. #owner)
        _ -> Nothing
      _ -> Nothing
    orderedAfterAny targets start = go Set.empty [start]
      where
        go _ [] = False
        go seen (resourceId : rest)
          | Set.member resourceId seen = go seen rest
          | otherwise =
              let next = [dependencyResource dependency | Just declaration <- [Map.lookup resourceId desiredDeclarations], dependency <- declarationDependencies declaration]
               in any (`Set.member` targets) next || go (Set.insert resourceId seen) (next <> rest)
    groupOwner [operation] = operation
    groupOwner operations =
      let ordered = sortOn (NE.head . plannedResources) operations
          resources = NE.fromList (map (NE.head . plannedResources) ordered)
          digest =
            contentDigest
              ( canonicalBytes
                  ( toJSON
                      [(plannedResources operation, plannedInputDigest operation) | operation <- ordered]
                  )
              )
          recovery =
            if all ((== Idempotent) . plannedRecovery) ordered
              then Idempotent
              else VerifyBeforeRetry
       in mkPlanned CreateResource PulumiExecutor resources digest recovery
    -- A dependent update may start after the destination is verified, but
    -- the consumer-switch stage must wait for that update to complete. The
    -- final RetainSource stage is too late to be the dependency target.
    migrationVerification =
      Map.fromList
        [ (resource, plannedOperationId operation)
        | operation <- preliminary
        , plannedAction operation == MigrateResource VerifyDestination
        , resource <- NE.toList (plannedResources operation)
        ]
    operationByResource =
      Map.union
        migrationVerification
        ( Map.fromList
            [ (resource, plannedOperationId operation)
            | operation <- preliminary
            , case plannedAction operation of MigrateResource _ -> False; _ -> True
            , resource <- NE.toList (plannedResources operation)
            ]
        )
    operationByDeclaration =
      Map.fromList
        [ (declaredOperation ^. #identity, plannedOperationId operation)
        | (declaredOperation, operation) <- declaredSeeds
        ]
    operationByDependency = Map.union operationByResource operationByDeclaration
    addDependencies operation =
      operation
        { plannedDependencies =
            Set.toAscList
              ( Set.fromList
                  ( plannedDependencies operation
                      <> [ dependencyOperation
                         | resource <- NE.toList (plannedResources operation)
                         , Just declaration <- [Map.lookup resource desiredDeclarations]
                         , dependency <- declarationDependencies declaration
                         , Just dependencyOperation <- [operationForDependency dependency]
                         , dependencyOperation /= plannedOperationId operation
                         ]
                      <> switchPrerequisites operation
                  )
              )
        }
    switchPrerequisites operation = case plannedAction operation of
      MigrateResource SwitchConsumers ->
        [ plannedOperationId consumerOperation
        | migrated <- NE.toList (plannedResources operation)
        , consumerOperation <- preliminary
        , case plannedAction consumerOperation of MigrateResource _ -> False; _ -> True
        , consumer <- NE.toList (plannedResources consumerOperation)
        , Just declaration <- [Map.lookup consumer desiredDeclarations]
        , migrated `elem` map dependencyResource (declarationDependencies declaration)
        ]
      _ -> []
    declaredSeeds = concatMap scopeDeclared (Map.elems (inventoryScopes (candidateInventory candidate)))
    hookJobIds =
      Set.fromList
        [ resource
        | (operation, _) <- declaredSeeds
        , operation ^. #operationKind == PreDeployHook
        , resource <- NE.toList (operation ^. #affects)
        , Just (Managed affected) <- [Map.lookup resource desiredDeclarations]
        , isMigrationJob (affected ^. #address)
        ]
    cacheOutputOperations =
      Map.fromList
        [ (resource, plannedOperationId planned)
        | (declaredOperation, planned) <- declaredSeeds
        , declaredOperation ^. #operationKind == CreateLogicalCache
        , resource <- NE.toList (declaredOperation ^. #affects)
        ]
    operationForDependency dependency = case dependency of
      Consumes ref
        | refCapability ref == NixCachePublicKey ->
            Map.lookup (dependencyResource dependency) cacheOutputOperations
      _ -> Map.lookup (dependencyResource dependency) operationByDependency
    refCapability (SomeRef ref) = let (_, _, capability, _, _) = refSignature (SomeRef ref) in capability
    scopeDeclared declaration =
      mapMaybe
        declared
        [ operation
        | bundle <- scopeBundles declaration
        , operation <- bundle ^. #operations
        , any (selects (scopeId declaration) operation) (NE.toList (operation ^. #affects))
        , not (operationIsProven operation)
        ]
    -- A hook runs only for a review that selects its own Job, not the data every
    -- release's hook shares, which would re-plan a closed release's hook (BUG-10).
    selects owner operation resourceId =
      Set.member resourceId selectedIds
        && ( operation ^. #operationKind /= PreDeployHook
               || [owner] == [resource ^. #owner | Just (Managed resource) <- [Map.lookup resourceId desiredDeclarations]]
           )
    declared operation = do
      executor <- listToMaybe [resource ^. #executor | resourceId <- NE.toList (operation ^. #affects), Just (Managed resource) <- [Map.lookup resourceId desiredDeclarations]]
      let digest = contentDigest (canonicalBytes (toJSON operation))
      let action = case operation ^. #operationKind of
            MaintainData -> OpenMaintenanceSession
            RestoreLiveData -> RestoreLiveDatabase
            _ -> RunDeclaredOperation
      pure (operation, mkPlanned action executor (operation ^. #affects) digest (operation ^. #recovery))
    declaredOperations = map addDeclaredDependencies declaredSeeds
    addDeclaredDependencies (operation, planned) =
      let affected = NE.toList (operation ^. #affects)
          prerequisites =
            [ prerequisite
            | resourceId <- affected
            , Just resource <- [Map.lookup resourceId desiredDeclarations]
            , dependency <- declarationDependencies resource
            , Just prerequisite <- [Map.lookup (dependencyResource dependency) operationByDependency]
            ]
          affectedChanges = mapMaybe (`Map.lookup` operationByResource) affected
          -- An app database's drain and resume (EP-205) come after every change
          -- of their scope: the schedule's suspension is neither an affected
          -- member nor a dependency, and a tick before it would start a run.
          owners = Set.fromList [resource ^. #owner | resourceId <- affected, Just (Managed resource) <- [Map.lookup resourceId desiredDeclarations]]
          scopeChanges =
            [ change
            | operation ^. #operationKind `elem` [DrainSessions, ResumeSessions]
            , (resourceId, change) <- Map.toList operationByResource
            , Just (Managed resource) <- [Map.lookup resourceId desiredDeclarations]
            , Set.member (resource ^. #owner) owners
            ]
       in (operation, planned {plannedDependencies = Set.toAscList (Set.fromList (affectedChanges <> prerequisites <> scopeChanges))})
    sameManaged old resource = case old of
      Managed previous ->
        let canonicalDependencies value =
              value
                { dependencies = Set.toAscList (Set.fromList (value ^. #dependencies))
                , source = SourceLocation "" ""
                }
         in canonicalBytes (toJSON (Managed (canonicalDependencies previous)))
              == canonicalBytes (toJSON (Managed (canonicalDependencies resource)))
      _ -> False
    classifyDesired (resourceId, resource, Just (Managed old), observation)
      | Set.member resourceId hookJobIds
      , old ^. #spec /= resource ^. #spec =
          ([PlanError "job-revision-required" "a reviewed Job changed under the same identity; use a new release or run ID" [resourceId]], Nothing)
      | requiresMigration old resource
      , decisionIs ApproveMigration resourceId =
          ([], Nothing)
      | requiresMigration old resource =
          ([PlanError "migration-review-required" "changing a known resource address or executor needs a reviewed source and destination migration" [resourceId]], Nothing)
      | old ^. #owner /= resource ^. #owner
      , decisionIs ApproveTransfer resourceId =
          ([], Just (resourceOperation VerifyResource resource))
      | old ^. #owner /= resource ^. #owner =
          ([PlanError "owner-transfer-required" "moving a known resource between scopes needs a reviewed two-scope transfer" [resourceId]], Nothing)
      | cloudCollectionPolicyOnly old resource
      , Just (ObservedPresent _) <- observation =
          ([], Just (resourceOperation VerifyResource resource))
    classifyDesired (resourceId, resource, previous, observation) = case (previous, observation) of
      (Nothing, Just (ConfirmedAbsent _)) -> ([], Just (resourceOperation CreateResource resource))
      -- Observed only with this review's stamp, and its create writes nothing unless the digest differs (F139).
      (Nothing, Just (ObservedPresent _))
        | resource ^. #executor == ArtifactExecutor -> ([], Just (resourceOperation CreateResource resource))
      (Nothing, Just (ObservedPresent _)) -> unverifiedOwner resourceId
      (Nothing, Just (ObservedDrifted _ _)) -> unverifiedOwner resourceId
      (Nothing, Just (ObservedReplacementRequired _ _)) -> unverifiedOwner resourceId
      (Nothing, Just (ObservedUnowned _)) ->
        if decisionIs ApproveAdoption resourceId
          then ([], Just (resourceOperation AdoptResource resource))
          else ([PlanError "adoption-required" "resource exists without inventory ownership" [resourceId]], Nothing)
      (_, Just (ObservedUnowned _)) -> ([PlanError "foreign-resource" "accepted object lost its inventory owner stamp" [resourceId]], Nothing)
      (_, Just (ObservedForeign _)) -> ([PlanError "foreign-resource" "resource address is occupied by an object without accepted ownership" [resourceId]], Nothing)
      (_, Just (ObservationUnavailable reason))
        | Just (code, message) <- appDatabaseRefusal resource reason ->
            -- A credential the user no longer accepts is waived when this
            -- review rotates that user: rotation is its reviewed exit.
            if code == "app-database-credential-missing" && Set.member resourceId rotatedUsers
              then ([], Nothing)
              else ([PlanError code message [resourceId]], Nothing)
      (Nothing, Just (ObservationUnavailable reason)) -> ([PlanError "observation-unavailable" (unavailableMessage resource reason) [resourceId]], Nothing)
      (Just old, Just (ConfirmedAbsent _)) -> case resource ^. #dataPolicy of
        Stateless | heldForRestore decisions desiredDeclarations resource -> ([], Nothing)
        Stateless
          | Set.member resourceId provenMigrationJobs
          , sameManaged old resource
          , isMigrationJob (resource ^. #address) ->
              ([], Nothing)
        Stateless -> ([], Just (resourceOperation CreateResource resource))
        Durable _ ->
          -- EP-183 M4: a reviewed rebuild recreates it as a new incarnation.
          if (Set.member resourceId (historyUnstartedCreates history) || rebuilding resourceId)
            && sameManaged old resource
            then ([], Just (resourceOperation CreateResource resource))
            else
              (
                [ PlanError
                    "durable-resource-missing"
                    "accepted durable resource is absent; recover its data before replanning"
                    [resourceId]
                ]
              , Nothing
              )
      (Just _, Just (ObservedDrifted _ _)) -> ([], Just (resourceOperation UpdateResource resource))
      (Just _, Just (ObservedReplacementRequired _ _)) ->
        ([PlanError "replacement-review-required" "provider requires an explicit reviewed replacement or migration" [resourceId]], Nothing)
      -- EP-181 (RES-4 G3): an unchanged member whose rollout is stuck behind a
      -- pod that is not Ready gets the reviewed replacement of that pod. A
      -- drifted member gets its update first; the next plan replaces the pod.
      (Just old, Just (ObservedPresent _))
        | sameManaged old resource
        , Map.member resourceId (observationStuck observations) ->
            ([], Just ((resourceOperation ReplaceStuckPod resource) {plannedRecovery = VerifyBeforeRetry}))
      (Just old@(Managed previous), _) -- EP-246: a Kubernetes or cloud member that only changed its dependencies is not rewritten.
        | sameManaged old resource || (resource ^. #executor `elem` [KubernetesExecutor, PulumiExecutor] && sameManaged old (resource & #dependencies .~ previous ^. #dependencies)) ->
            ( []
            , if (bootstrapReview && resource ^. #executor `elem` [KubernetesExecutor, HelmExecutor])
                || Set.member (resource ^. #owner) unconvergedSelectedScopeIds
                || Set.member resourceId requiredTopics
                then Just (resourceOperation VerifyResource resource)
                else Nothing
            )
      (Just _, Just (ObservationUnavailable reason)) -> ([PlanError "observation-unavailable" (unavailableMessage resource reason) [resourceId]], Nothing)
      (Just _, _) -> ([], Just (resourceOperation UpdateResource resource))
      (_, Nothing) -> ([PlanError "observation-coverage" "resource was not observed" [resourceId]], Nothing)
    rotatedUsers =
      Set.fromList
        [ resource
        | scope <- Map.elems (inventoryScopes (candidateInventory candidate))
        , bundle <- scopeBundles scope
        , operation <- bundle ^. #operations
        , operation ^. #operationKind == RotateCredential
        , not (operationIsProven operation)
        , resource <- NE.toList (operation ^. #affects)
        ]
    -- EP-202: an app-database observation names its refusal (grant drift, a
    -- missing credential) so the plan reports it under that code.
    appDatabaseRefusal resource reason
      | resource ^. #executor == AppDatabaseExecutor
      , (code, rest) <- T.breakOn ": " reason
      , "app-database-" `T.isPrefixOf` code
      , not (T.null rest) =
          Just (code, T.drop 2 rest)
      | otherwise = Nothing
    unavailableMessage resource reason
      | resource ^. #executor == AccessExecutor = "resource observation is unavailable: " <> reason
      | otherwise = "resource observation is unavailable"
    absences = buildAbsenceProofs candidate history observations
    retireError (resource, Managed old)
      | Map.member resource absences = []
      | Just (ConfirmedAbsent _) <- Map.lookup resource observed
      , Durable _ <- old ^. #dataPolicy
      , not (decisionIs ApproveCollection resource) =
          [PlanError "durable-resource-missing" "accepted durable resource is absent; recover its data before retiring it" [resource]]
    retireError (resource, _)
      | any (`decisionIs` resource) [ApproveRetirement, ApproveCollection, ApprovePrune] = []
      | Set.member resource (supersededMigrationJobs candidate history) = []
      | otherwise = [PlanError "retirement-required" "accepted resource is absent from desired inventory without a lifecycle decision" [resource]]
    unverifiedOwner resourceId = ([PlanError "unverified-owner" "resource has an ownership stamp but no accepted history" [resourceId]], Nothing)
    retireOperation (resource, Managed old)
      | decisionIs ApproveCollection resource || decisionIs ApprovePrune resource = Just (resourceOperation RetireResource old)
      | otherwise = Nothing
    retireOperation _ = Nothing
    decisionIs kind resource = maybe False ((== kind) . lifecycleDecision) (Map.lookup resource decisions)
    rebuilding resource = case lifecycleDecision <$> Map.lookup resource decisions of
      Just (ApproveRebuild _) -> True
      _ -> False
    resourceOperation action resource =
      let digest = contentDigest (canonicalBytes (toJSON (Managed resource)))
          recovery = case (resource ^. #executor, resource ^. #dataPolicy) of
            (CdnExecutor, _) -> VerifyBeforeRetry
            (CloudFoundationExecutor, _) -> VerifyBeforeRetry
            -- SQL statements carry no idempotency token; resume re-observes first.
            (AppDatabaseExecutor, _) -> VerifyBeforeRetry
            (_, Stateless) -> Idempotent
            (_, Durable _) -> VerifyBeforeRetry
       in mkPlanned action (resource ^. #executor) (resource ^. #identity :| []) digest recovery
    migrationOperations (resourceId, (migration, _)) =
      zipWith addPrevious stages (Nothing : map (Just . plannedOperationId) stages)
      where
        sourceResource = snd (validatedSource migration)
        destinationResource = validatedDestination migration
        digest = either (error . T.unpack) id (migrationStageDigest resourceId migration)
        stages =
          [ stage PrepareDestination (destinationResource ^. #executor) Idempotent
          , stage BackUpSource (sourceResource ^. #executor) VerifyBeforeRetry
          , stage FenceWriters (sourceResource ^. #executor) OperatorRecovery
          , stage TransferState (destinationResource ^. #executor) VerifyBeforeRetry
          , stage VerifyDestination (destinationResource ^. #executor) Idempotent
          , stage SwitchConsumers (destinationResource ^. #executor) OperatorRecovery
          , stage AdmitWrites (destinationResource ^. #executor) OperatorRecovery
          , stage RetainSource (sourceResource ^. #executor) Idempotent
          ]
        stage name executor recovery =
          mkPlanned
            (MigrateResource name)
            executor
            (resourceId :| [])
            digest
            recovery
        addPrevious operation Nothing = operation
        addPrevious operation (Just predecessor) =
          operation
            { plannedDependencies = [predecessor]
            }
    isMigrationJob (Kubernetes _ "batch" kind _ _) = nameText kind == "job"
    isMigrationJob _ = False
    mkPlanned action executor resources digest recovery =
      let descriptor = object ["action" .= action, "executor" .= executor, "resources" .= resources, "inputDigest" .= digest]
          token = "op-" <> T.take 24 (digestText (contentDigest (canonicalBytes descriptor)))
          operationId = either (error . T.unpack) id (mkOperationId token)
       in PlannedOperation operationId action executor resources digest [] recovery
    canonicalBytes = either (error . T.unpack) id . canonicalValue
    dependencyResource (Consumes ref) = case ref of SomeRef value -> refProducer value
    dependencyResource (ReadyAfter ref) = case ref of SomeRef value -> refProducer value
    dependencyResource (OrderedAfter resource) = resource
