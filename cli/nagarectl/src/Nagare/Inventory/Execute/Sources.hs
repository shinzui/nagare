-- | Lifecycle source facts of a converged release (EP-231, EP-232); internal
-- implementation behind Nagare.Inventory.Execute.
--
-- The producers see the converging transaction and, for each member some
-- producer wants that the transaction operated, its native object bytes at
-- the desired scope revision and at the revision converged before this
-- release. Only those members' objects are read, so a transaction no producer
-- cares about reads none. An operation's owners come from the review's own
-- declarations, never from a resource ID (IR-70).
module Nagare.Inventory.Execute.Sources
  ( builtinProducers
  , convergedSourceFacts
  )
where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, listToMaybe)
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Events.Application (deletionProducer, operationalProducer)
import Nagare.Events.Backup (backupProducer)
import Nagare.Events.Change (changeProducer)
import Nagare.Events.ChangeOutcome (operationActionName)
import Nagare.Events.Deployment (deploymentProducer)
import Nagare.Events.Restore (restoreProducer)
import Nagare.Events.Source (MemberView (..), OperationView (..), ScopeView (..), SourceFacts, SourceInput (..), SourceProducer, assembleFacts)
import Nagare.Events.Subscription (subscriptionProducer)
import Nagare.Events.Transition (transitionProducer)
import Nagare.Inventory.Adapter (PlannedOperation (plannedAction, plannedOperationId, plannedResources))
import Nagare.Inventory.Execute.Types (reviewDocumentDigest)
import Nagare.Inventory.Journal (JournalEvent (eventTransaction), TransactionId)
import Nagare.Inventory.Ownership (composedOwnership, desiredScopes, operationOwners, plannedOwners)
import Nagare.Inventory.Plan
  ( RetentionProof (retentionOwner)
  , ReviewDocument (reviewActor, reviewBaseRevisions, reviewCollections, reviewDesiredRevisions, reviewOperations, reviewPayloadIdentity, reviewRetentions, reviewSource)
  , ReviewOperation (reviewAdapterIdentity, reviewPlannedOperation, reviewPublicSummary)
  , ReviewedPlan
  , reviewedDocument
  , reviewedScopeMembers
  )
import Nagare.Inventory.ScopeMember (decodeScopeMember)
import Nagare.Inventory.Store (HeadManifest (headBinding, headConverged), InventoryStore, ScopeRevision (revisionDigest), objectKeyFor, readObject, scopeKey)
import Nagare.Resource.Inventory (Declaration (Managed), DesiredSpec (..), ManagedResource, ScopeDeclaration, scopeBundles, scopeOverrides)
import Nagare.Resource.Types

-- | The producers every converged release runs, whichever command applied
-- or resumed it, ahead of any the registry adds. 'changeProducer' yields one
-- candidate for every converged transaction (EP-276), so every one commits
-- a facts object.
builtinProducers :: [SourceProducer]
builtinProducers = [deploymentProducer, backupProducer, subscriptionProducer, changeProducer, deletionProducer, operationalProducer, restoreProducer, transitionProducer]

-- | The facts @producers@ return for a converged release that replaces
-- @headValue@. A member whose earlier bytes cannot be read stops the
-- release, so the transaction stays resumable.
convergedSourceFacts :: InventoryStore -> [SourceProducer] -> TransactionId -> ReviewedPlan -> [JournalEvent] -> HeadManifest -> IO (Either Text (Maybe SourceFacts))
convergedSourceFacts store producers transaction reviewed events headValue = case ownership of
  Left reason -> pure (Left ("the owners of the converged operations cannot be read: " <> reason))
  Right (declared, owners, operated) -> sourceFacts declared owners operated
  where
    document = reviewedDocument reviewed
    before = headConverged headValue
    -- Every operation's owners, and the owner of each member whose bytes some
    -- producer wants.
    ownership = do
      declared <- desiredScopes document (reviewedScopeMembers reviewed)
      known <- composedOwnership declared
      let planned = map reviewPlannedOperation (reviewOperations document)
      owners <- traverse (\operation -> (plannedOperationId operation,) <$> operationOwners document known operation) planned
      operated <-
        sequence
          [ (plannedOperationId operation,resource,) <$> (soleOwner resource =<< plannedOwners document known operation resource)
          | operation <- planned
          , resource <- NE.toList (plannedResources operation)
          , any (\producer -> (producer ^. #wants) resource) producers
          ]
      pure (declared, Map.fromList owners, operated)
    soleOwner resource found = case Set.toList found of
      [owner] -> Right owner
      _ -> Left ("several scopes declare " <> resourceIdText resource)
    sourceFacts declared owners operated = do
      let keys = concatMap (^. #scopeKeys) producers
          changed = [(owner, revision) | not (null keys), (owner, revision) <- Map.toAscList (reviewDesiredRevisions document), Map.lookup owner before /= Just revision]
      views <- traverse (view declared) operated
      scopeViews <- traverse (scopeView declared keys) changed
      pure $ do
        members <- Map.fromList <$> sequence views
        scopes <- Map.fromList . catMaybes <$> sequence scopeViews
        let input =
              SourceInput
                { context = headBinding headValue ^. #identity
                , transaction
                , review = reviewDocumentDigest document
                , payloadIdentity = reviewPayloadIdentity document
                , baseRevisions = reviewBaseRevisions document
                , desiredRevisions = reviewDesiredRevisions document
                , convergedBefore = before
                , operations =
                    Map.fromList
                      [ (plannedOperationId planned, plannedResources planned)
                      | operation <- reviewOperations document
                      , let planned = reviewPlannedOperation operation
                      ]
                , owners
                , steps =
                    [ OperationView
                        { operation = plannedOperationId planned
                        , action = operationActionName (plannedAction planned)
                        , adapter = reviewAdapterIdentity operation
                        , summary = reviewPublicSummary operation
                        , resources = plannedResources planned
                        }
                    | operation <- reviewOperations document
                    , let planned = reviewPlannedOperation operation
                    ]
                , actor = reviewActor document
                , source = reviewSource document
                , retained = Map.map retentionOwner (reviewRetentions document)
                , collected = Map.map retentionOwner (reviewCollections document)
                , journal = [event | event <- events, eventTransaction event == transaction]
                , members
                , scopes
                }
        assembleFacts input producers
    -- A changed scope whose desired overrides hold a key some producer
    -- names, with its overrides converged before; any other is not read
    -- further.
    scopeView declared keys (owner, revision) = do
      desired <- declarationAt declared owner revision
      case desired of
        Left reason -> pure (Left reason)
        Right declaration
          | not (any (`Map.member` scopeOverrides declaration) keys) -> pure (Right Nothing)
          | otherwise -> do
              earlier <- maybe (pure (Right Nothing)) (fmap (fmap Just) . declarationAt declared owner) (Map.lookup owner before)
              pure (fmap (\previous -> Just (owner, ScopeView revision (scopeOverrides declaration) (scopeOverrides <$> previous))) earlier)
    -- A scope at a revision: the review's own copy when it is the desired one.
    declarationAt :: Map ScopeId ScopeDeclaration -> ScopeId -> ScopeRevision -> IO (Either Text ScopeDeclaration)
    declarationAt declared owner revision
      | Map.lookup owner (reviewDesiredRevisions document) == Just revision, Just declaration <- Map.lookup owner declared = pure (Right declaration)
      | otherwise = do
          loaded <- readObject store (scopeKey (revisionDigest revision))
          pure (first (\err -> "the converged scope " <> scopeIdText owner <> " cannot be read: " <> T.pack (show err)) (loaded >>= decodeScopeMember owner (revisionDigest revision)))
    view declared (operationId, resource, owner) = do
      now' <- maybe (pure (Right Nothing)) (nativeOf resource) (declaredMember resource =<< Map.lookup owner declared)
      found <- convergedMember declared resource (earlierHolders owner)
      earlier <- either (pure . Left) (maybe (pure (Right Nothing)) (nativeOf resource)) found
      pure $ do
        desired <- now'
        previous <- earlier
        pure (resource, MemberView owner operationId desired previous)
    -- Where the member may have converged before this release: in its owner,
    -- or, when its owner changed since, in a scope whose converged revision is
    -- no longer the desired one, those this review changed first.
    earlierHolders owner =
      [(owner, revision) | Just revision <- [Map.lookup owner before]]
        <> filter inReview others
        <> filter (not . inReview) others
      where
        others = [(scope, revision) | (scope, revision) <- Map.toAscList before, scope /= owner, Map.lookup scope (reviewDesiredRevisions document) /= Just revision]
        inReview (scope, _) = Map.lookup scope (reviewBaseRevisions document) /= Map.lookup scope (reviewDesiredRevisions document)
    convergedMember declared resource = \case
      [] -> pure (Right Nothing)
      (scope, revision) : rest ->
        declarationAt declared scope revision >>= \case
          Left reason -> pure (Left reason)
          Right declaration -> maybe (convergedMember declared resource rest) (pure . Right . Just) (declaredMember resource declaration)
    declaredMember :: ResourceId -> ScopeDeclaration -> Maybe ManagedResource
    declaredMember resource declaration = listToMaybe [member | bundle <- scopeBundles declaration, Managed member <- bundle ^. #declarations, member ^. #identity == resource]
    -- A member's native object bytes: the reviewed observation evidence its
    -- review published, by the object's digest.
    nativeOf :: ResourceId -> ManagedResource -> IO (Either Text (Maybe ByteString))
    nativeOf resource member = case member ^. #spec of
      NativeObject digest -> first (\err -> "the converged native object of " <> resourceIdText resource <> " cannot be read: " <> T.pack (show err)) <$> readObject store (objectKeyFor "native" digest)
      _ -> pure (Right Nothing)
