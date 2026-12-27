-- | The reviewed release transition of an admitted inventory context (EP-172,
-- ADR 6): whether the running CLI's payload may move a context pinned to
-- another release. Planning refuses an unsupported pair before any write.
module Nagare.Platform.Transition
  ( TransitionPair (..)
  , TransitionRefusal (..)
  , inventorySchemaVersion
  , checkTransition
  , platformReviewExpectation
  , renderTransitionRefusal
  , transitionOwnerRefusal
  , transitionCloseRefusal
  , transitionContinueRefusal
  , transitionCommitRefusal
  , transitionOpenRefusal
  , TransitionState (..)
  , TransitionDelta (..)
  , TransitionRow (..)
  , transitionTable
  , renderTransitionTable
  )
where

import Control.Monad (unless, when)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Inventory.Store (HeadManifest (..), TransitionMarker (..), parseTransitionReviewIdentity)
import Nagare.Inventory.Store.Manifest (parseMoveReviewIdentity)
import Nagare.Platform.Workspace (PayloadManifest)
import Nagare.Resource.Inventory (ScopeDeclaration)
import Nagare.Resource.Types (ScopeId, scopeIdText)

-- | An accepted move: the context's pinned release and this payload's.
data TransitionPair = TransitionPair
  { source :: !Text
  , target :: !Text
  }
  deriving stock (Eq, Show, Generic)

data TransitionRefusal
  = -- | The context has no release pin, so there is nothing to move from.
    UnpinnedContext
  | -- | The context already runs this payload's release.
    AlreadyAtTarget !Text
  | -- | This payload does not list the pinned release as a source.
    UnsupportedSource !Text !Text ![Text]
  | -- | The store head's wire version is outside what this payload reads.
    UnsupportedStoreVersion !Int !Int !Int
  deriving stock (Eq, Show)

-- | The inventory store's current head wire version (`version` in head.json).
inventorySchemaVersion :: Int
inventorySchemaVersion = 2

-- | Refuse or accept moving a context pinned to @pin@, whose store head has
-- wire version @headVersion@, to this payload. Pure: the caller reads the pin
-- and the head, and nothing is written.
checkTransition :: PayloadManifest -> Maybe Text -> Int -> Either TransitionRefusal TransitionPair
checkTransition manifest pin headVersion = do
  source <- maybe (Left UnpinnedContext) Right pin
  let target = manifest ^. #platformVersion
      accepted = manifest ^. #transitionsFrom
      oldest = manifest ^. #minimumInventorySchemaVersion
  when (source == target) (Left (AlreadyAtTarget target))
  unless (source `elem` accepted) (Left (UnsupportedSource source target accepted))
  unless (headVersion >= oldest && headVersion <= inventorySchemaVersion) (Left (UnsupportedStoreVersion headVersion oldest inventorySchemaVersion))
  pure (TransitionPair source target)

-- | While a transition is open, only the target payload's CLI may mutate the
-- context: any other refuses and names the payload that finishes the move.
transitionOwnerRefusal :: TransitionMarker -> Text -> Maybe Text
transitionOwnerRefusal marker payload
  | payload == transitionTarget marker = Nothing
  | otherwise =
      Just
        ( "a release transition from "
            <> transitionSource marker
            <> " to payload "
            <> transitionTarget marker
            <> " is open since "
            <> transitionStartedAt marker
            <> "; this nagarectl carries payload "
            <> payload
            <> ", so only the target release's nagarectl applies, resumes, recovers or closes until platform transition commit ends it"
        )

-- | F130: planning or applying under an open transition. Its target payload
-- continues it. While the store is idle, a newer release that moves the same
-- pinned source may supersede it: its first admitted stage retargets the
-- marker, so a defect that strands the target cannot strand the context.
transitionContinueRefusal :: HeadManifest -> TransitionMarker -> Text -> Maybe Text
transitionContinueRefusal headValue marker payload
  | Just pin <- transitionFinalizing marker =
      Just ("the release transition from " <> transitionSource marker <> " is finalizing the context pin to " <> pin <> "; run platform transition commit to finish it")
  | isNothing (headActiveTransaction headValue) && isNothing (headExecutorClaim headValue) = Nothing
  | otherwise = transitionOwnerRefusal marker payload

-- | F139: close writes to no provider, so any payload may settle a transition's stopped stage. Its target
-- could be the very payload whose defect stopped it, with a resume that can only refuse again. Only a
-- finalizing transition, which has already moved past its stages, refuses.
transitionCloseRefusal :: TransitionMarker -> Maybe Text
transitionCloseRefusal marker = case transitionFinalizing marker of
  Just pin -> Just ("the release transition from " <> transitionSource marker <> " is finalizing the context pin to " <> pin <> "; finish it with platform transition commit")
  Nothing -> Nothing

-- | Why `platform transition commit` may not write the pin yet, if anything:
-- no transition is open, another payload's is, a transaction is unresolved, or
-- a scope the transition moves (@moved@) is accepted at a revision that has
-- not converged. The pin is the transition's last write (ADR 6), so it waits
-- for every such scope update to land.
transitionCommitRefusal :: Text -> (ScopeId -> Bool) -> HeadManifest -> Maybe Text
transitionCommitRefusal payload moved headValue = case headTransition headValue of
  Nothing -> Just "no release transition is open; review one with platform transition plan"
  Just marker
    | Just reason <- transitionOwnerRefusal marker payload -> Just reason
    | isJust (headActiveTransaction headValue) || isJust (headExecutorClaim headValue) ->
        Just "the transition has an unresolved transaction; resume or close it before committing"
    | scope : _ <- unconverged ->
        Just ("scope " <> scopeIdText scope <> " is accepted at a revision that has not converged; review the transition's next stage before committing")
    | otherwise -> Nothing
  where
    unconverged =
      [ scope
      | (scope, revision) <- Map.toList (headAccepted headValue)
      , moved scope
      , Map.lookup scope (headConverged headValue) /= Just revision
      ]

-- | MasterPlan 37 D1: a release whose plan found no platform work admits no
-- stage, so no stage opened a marker; the commit opens one already finalizing.
-- That needs an idle head with no open transition or move and every moved scope
-- converged at its accepted revision.
transitionOpenRefusal :: (ScopeId -> Bool) -> HeadManifest -> Maybe Text
transitionOpenRefusal moved headValue
  | isJust (headTransition headValue) = Just "a release transition is already open"
  | isJust (headMove headValue) = Just "a context move is open; finish it before committing a release"
  | isJust (headActiveTransaction headValue) || isJust (headExecutorClaim headValue) =
      Just "the store has an unresolved transaction; resume or close it before committing"
  | scope : _ <- unconverged =
      Just ("scope " <> scopeIdText scope <> " is accepted at a revision that has not converged; review the transition's next stage before committing")
  | otherwise = Nothing
  where
    unconverged =
      [ scope
      | (scope, revision) <- Map.toList (headAccepted headValue)
      , moved scope
      , Map.lookup scope (headConverged headValue) /= Just revision
      ]

-- | What a platform review's payload identity requires at apply: the payload
-- that planned it and the context pin it expects. A bootstrap review was
-- planned by this payload against a context pinned to its release; a
-- transition review (EP-172) by the target payload against the source release.
platformReviewExpectation :: PayloadManifest -> Text -> Maybe (Text, Text)
platformReviewExpectation manifest identity = case T.stripPrefix "nagare-bootstrap:" identity of
  Just payload -> Just (payload, manifest ^. #platformVersion)
  Nothing -> case parseMoveReviewIdentity identity of
    -- EP-243: a move step is planned by this payload against a context pinned to its release.
    Just (_, _, payload) -> Just (payload, manifest ^. #platformVersion)
    Nothing -> (\(source, payload) -> (payload, source)) <$> parseTransitionReviewIdentity identity

renderTransitionRefusal :: TransitionRefusal -> Text
renderTransitionRefusal = \case
  UnpinnedContext -> "the context has no platform version pin; a transition moves an admitted, pinned context"
  AlreadyAtTarget target -> "the context is already pinned to " <> target <> "; nothing to move"
  UnsupportedSource source target accepted ->
    "this payload (" <> target <> ") accepts transitions from " <> listed accepted <> ", not from the pinned " <> source
  UnsupportedStoreVersion found oldest newest ->
    "the inventory head has wire version " <> showText found <> "; this payload reads versions " <> showText oldest <> " to " <> showText newest
  where
    listed [] = "no release"
    listed versions = T.intercalate ", " versions
    showText = T.pack . show

-- | One kind of state a release transition moves (EP-172 M1).
data TransitionState
  = -- | The per-context payload workspace the CLI runs from.
    PayloadWorkspace
  | -- | The inventory store head: its wire version and the transition marker.
    StoreHead
  | -- | The inventory journal's event wire.
    JournalWire
  | -- | One accepted platform scope's declarations.
    PlatformScope !Text
  | -- | The cloud stages' scopes, which a local context does not have.
    CloudScopes
  | -- | The host's NixOS closure, reached through the host flake's nagare input.
    HostClosure
  | -- | ConfigMap nagare-platform-version in nagare-system (scope bootstrap-stamp).
    ClusterStamp
  | -- | NAGARE_PLATFORM_VERSION in the context file.
    ContextPin
  deriving stock (Eq, Ord, Show)

-- | How a state differs between the source release and this payload, as the
-- transition fixture observes it for v0.4.0.
data TransitionDelta
  = -- | The same at both releases.
    Unchanged
  | -- | Differs only in where its members were compiled from: provenance, so
    -- the planner keeps the accepted revision (EP-225).
    ProvenanceOnly
  | -- | Differs only in a source location code reads as data (an artifact
    -- or local substrate input path), so the scope is re-accepted.
    SourcePathsOnly
  | -- | Differs in substance.
    Changed
  | -- | A local context, which the fixture records, has no such state.
    NotInLocalContext
  deriving stock (Eq, Ord, Show, Enum, Bounded)

data TransitionRow = TransitionRow
  { state :: !TransitionState
  , truth :: !Text
  -- ^ Where the state lives.
  , step :: !Int
  -- ^ Its place in the transition; 0 when nothing moves it.
  , move :: !Text
  -- ^ The operation that moves it.
  , refusal :: !Text
  -- ^ What refuses, and when.
  , recovery :: !Text
  -- ^ The supported exit from a stop at that step.
  , observed :: !TransitionDelta
  -- ^ What the fixture observes from v0.4.0 to this payload.
  }
  deriving stock (Eq, Show, Generic)

-- | Every state a release transition must move, in the order it moves them:
-- planning prepares the workspace, the first admitted stage opens the marker,
-- the stages move the substrate, host, kubeconfig and platform scopes with the
-- stamp after every member it covers, and the commit writes the pin last.
-- `PlatformTransitionTableSpec` checks each row's 'observed' against the
-- two-release fixture.
transitionTable :: [TransitionRow]
transitionTable =
  [ TransitionRow
      PayloadWorkspace
      "${XDG_STATE_HOME}/nagare/<context>/platform/<payloadId>-<digest>, selected by payload digest"
      1
      "platform transition plan prepares the target payload's workspace beside the source's; local and outside the store"
      "a workspace whose manifest disagrees with the payload refuses before planning; this release refuses the source payload's MinIO and auth-plane manifests (F41), so the workspace moves with the CLI"
      "prepared again from the immutable payload; the source workspace is kept"
      Changed
  , TransitionRow
      StoreHead
      "head.json in the inventory store: wire version and transition marker"
      2
      "admission of the first transition review opens the marker (source, target payload, start); later transition reviews keep it; the commit clears it after the pin"
      "planning refuses a head wire version outside the payload's minimumInventorySchemaVersion to inventorySchemaVersion; while the marker is open, admission refuses any other review and apply, resume, recover and close refuse under a CLI whose payload is not the target"
      "the marker survives every stop; resume, recover and close with the target's nagarectl"
      Unchanged
  , TransitionRow
      JournalWire
      "journal/<sequence>.json in the inventory store"
      0
      "nothing is rewritten: the target reads the source's version 1 events; a converged release with lifecycle facts appends a version 2 convergence event and raises the head to wire version 2, which a source CLI refuses at head read (EP-231)"
      "a release that changes the journal wire ships a reviewed migration step with a model scenario, or does not ship the change"
      "none needed"
      Unchanged
  , platformScope 3 "local-substrate" SourcePathsOnly
  , TransitionRow
      CloudScopes
      "accepted cloud-foundation, cloud, host-image-build, host-image, cache and cache-image scopes"
      4
      "the cloud stages are planned again from the target payload; an accepted host is re-pinned, never re-imaged"
      "planning refuses a cloud context whose cloud foundation is not accepted"
      "inventory resume, recover and close of the stage's transaction"
      NotInLocalContext
  , TransitionRow
      HostClosure
      "the host flake's nagare input, the payload's NixOS source (scope host)"
      5
      "the host stage re-targets the input to the target payload's NixOS source, re-locks it, and applies the reviewed self-reverting activation (ADR 11)"
      "hostLockRepin refuses a lock that leaves the payload; a local context has no host"
      "the activation reverts itself unless confirmed; resume or recover the host operation"
      -- EP-236: the host module records its identity into the cluster.
      Changed
  , platformScope 6 "kubeconfig" Unchanged
  , -- EP-198: opt in per context with NAGARE_ADMIN_API_ENABLED=1; the
    -- fixture's local context does not enable it.
    -- EP-237: like auth, its image comes from the target payload.
    (platformScope 7 "admin-api" NotInLocalContext)
      { move = "planned in its stage when the context has it; the target payload's release image unless NAGARE_ADMIN_API_IMAGE overrides it, so a new image rolls the Deployment"
      }
  , -- EP-235: opt in per context with NAGARE_LIFECYCLE_EVENTS_ENABLED=1; the
    -- fixture's local context does not enable it.
    (platformScope 7 "lifecycle-events" NotInLocalContext)
      { move = "planned in its stage when the context has it; the target payload's admin API release image, so a new image rolls the worker Deployment; its feed and delivery state stay in the store"
      }
  , -- EP-299: opt in per context with NAGARE_CSI_SNAPSHOTS_ENABLED=1, cloud only.
    (platformScope 7 "csi-snapshot-crds" NotInLocalContext)
      { move = "planned in its own stage before the platform's when the context first has it; kept at its accepted revision after"
      }
  , (platformScope 7 "csi-snapshots" NotInLocalContext)
      { move = "planned in its stage when the context has it; the target payload's driver manifest, so a new image rolls the controllers, the node plugin and a Forge namespace's verifier and moves no volume or snapshot"
      }
  , -- EP-237: the target payload's releaseImages select the images; the
    -- recorded fixture's two releases ran the same exported images.
    (platformScope 7 "auth" Unchanged)
      { move = "the target payload's releaseImages select each image unless an immutable override names one; a changed image runs its migration Job, then rolls its server, in reviewed update operations; unchanged images keep the accepted revision"
      }
  , platformScope 7 "cert-manager" Unchanged
  , platformScope 7 "certificate-issuer" Unchanged
  , platformScope 7 "foundation" ProvenanceOnly
  , platformScope 7 "kourier" Unchanged
  , platformScope 7 "local-object-store" Unchanged
  , platformScope 7 "net-certmanager" Unchanged
  , platformScope 7 "net-controller-image" Unchanged
  , -- EP-237: absent until a payload names its images; the fixture's do not.
    (platformScope 7 "release-images" NotInLocalContext)
      { move = "the target payload's releaseImages name one artifact per image; a new digest fetches its layout from the binary cache and publishes it into the context registry by digest, and the image it supersedes stays there; an unchanged digest does nothing"
      }
  , platformScope 7 "observability-extra" Unchanged
  , platformScope 7 "observability-otel-collector" ProvenanceOnly
  , platformScope 7 "observability-secrets" Unchanged
  , platformScope 7 "observability-victoria-logs" ProvenanceOnly
  , platformScope 7 "observability-victoria-logs-collector" ProvenanceOnly
  , platformScope 7 "observability-victoria-traces" ProvenanceOnly
  , platformScope 7 "observability-vmks" ProvenanceOnly
  , platformScope 7 "serving" Unchanged
  , TransitionRow
      ClusterStamp
      "ConfigMap nagare-platform-version in nagare-system, accepted as scope bootstrap-stamp"
      8
      "one reviewed update in the platform stage, ordered after every other member of that review"
      "platform transition commit refuses while the cluster marker does not report the target"
      "inventory resume, recover and close; plan the stage again"
      Changed
  , TransitionRow
      ContextPin
      "NAGARE_PLATFORM_VERSION in ${XDG_CONFIG_HOME}/nagare/contexts/<context>.env"
      9
      "platform transition commit writes it last, then clears the marker"
      "planning refuses an unpinned context, a pin equal to the target, and a pin the payload's transitionsFrom does not list; the commit refuses unless the head is idle, the marker names this payload, and payload, host and cluster report the target"
      "until the commit, the context is still pinned to the source and the target's nagarectl owns completion"
      Changed
  ]
  where
    platformScope order name delta =
      TransitionRow
        (PlatformScope name)
        ("accepted scope platform:" <> name)
        order
        ( case delta of
            Unchanged -> "nothing: the planner keeps the accepted revision"
            ProvenanceOnly -> "nothing: its deployment meaning is unchanged, so the planner keeps the accepted revision and bytes; only where its members were compiled from differs"
            SourcePathsOnly -> "re-accepted at a new revision with no operation; only an input path its executor reads differs"
            Changed -> "reviewed update operations in its stage"
            NotInLocalContext -> "planned in its stage when the context has it"
        )
        "admission refuses a review whose base revisions are not the head's accepted ones"
        "inventory resume, recover and close of the stage's transaction"
        delta

-- | The table as Markdown, for the plan and the release notes.
renderTransitionTable :: [TransitionRow] -> Text
renderTransitionTable rows =
  T.unlines
    ( "| Step | State | Source of truth | Moved by | Refuses | Recovery | v0.4.0 to this payload |"
        : "|---|---|---|---|---|---|---|"
        : map row rows
    )
  where
    row r =
      "| "
        <> T.intercalate
          " | "
          [ if r ^. #step == 0 then "-" else T.pack (show (r ^. #step))
          , stateName (r ^. #state)
          , r ^. #truth
          , r ^. #move
          , r ^. #refusal
          , r ^. #recovery
          , T.pack (show (r ^. #observed))
          ]
        <> " |"
    stateName = \case
      PlatformScope name -> "platform scope " <> name
      other -> T.pack (show other)
