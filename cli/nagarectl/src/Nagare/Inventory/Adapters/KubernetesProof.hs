-- | The pure proof layer of reviewed Kubernetes mutations: the observed state
-- and the reviewed mutation with their encodings, the before-state guard, and
-- the completion and settlement proofs (ADR 26). The adapter in
-- "Nagare.Inventory.Adapters.Kubernetes" runs them against the provider.
module Nagare.Inventory.Adapters.KubernetesProof
  ( KubernetesState (..)
  , KubernetesMutation (..)
  , FieldTakeover (..)
  , settleMutation
  , requireSameBefore
  , requireWriteTarget
  , stampDistinguishes
  , completionProof
  , statePhysical
  , knativeServiceAddress
  , statefulSetAddress
  , deploymentAddress
  , domainMappingAddress
  , orTakeover
  , kubectlRefusal
  , resourceVersionConflict
  )
where

import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
import Nagare.Inventory.Digest
import Nagare.Inventory.Journal (OperationId)
import Nagare.Resource.Inventory
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

-- | The revision is the Kubernetes metadata.resourceVersion. The owner is
-- read from the guarded logical-identity stamp, never inferred from a name.
data KubernetesState
  = KubernetesAbsent !ContentDigest
  | KubernetesPresent !PhysicalIdentity !Text !(Maybe ResourceId) !ContentDigest
  | KubernetesNotReady !PhysicalIdentity !Text !(Maybe ResourceId) !ContentDigest
  | KubernetesFailed !PhysicalIdentity !Text !(Maybe ResourceId) !ContentDigest
  | KubernetesReplacementRequired !PhysicalIdentity !Text !(Maybe ResourceId) !ContentDigest
  | -- | G5, RES-4 U6: the API server accepted a DELETE that finalizers hold;
    -- the object keeps its UID and has a deletion timestamp.
    KubernetesTerminating !PhysicalIdentity !Text !(Maybe ResourceId) !ContentDigest
  | KubernetesUnknown !Text
  deriving stock (Eq, Show, Generic)

-- | Private reviewed plan. The native JSON is the exact canonical object
-- submitted by the transport, including any private Secret fields. Version 3
-- is a version-1 update that also carries a reviewed field takeover.
data KubernetesMutation = KubernetesMutation
  { mutationVersion :: !Int
  , mutationOperation :: !OperationId
  , mutationInputDigest :: !ContentDigest
  , mutationAction :: !OperationAction
  , mutationResource :: !ResourceId
  , mutationAddress :: !ProviderAddress
  , mutationNativeJson :: !Text
  , mutationNativeDigest :: !ContentDigest
  , mutationBefore :: !KubernetesState
  , mutationTakeover :: !(Maybe FieldTakeover)
  , mutationBeforeStamp :: !(Maybe ContentDigest)
  -- ^ An update's before-state stamp, observed at review (F67, RES-4 U3).
  -- Every update records it, as Nothing when the object carried none.
  }
  deriving stock (Eq, Generic)

-- | The foreign managed-field entries an operator reviewed for takeover (F37),
-- bound to the object's UID and resourceVersion at planning. Execution may
-- force Nagare's fields only while every live foreign entry is one of these.
data FieldTakeover = FieldTakeover
  { takeoverPhysical :: !PhysicalIdentity
  , takeoverResourceVersion :: !Text
  , takeoverManagers :: ![Value]
  }
  deriving stock (Eq, Show, Generic)

-- | ADR 26's proof classes for one Kubernetes operation (obligations O1–O5):
-- the reviewed before-state unchanged is no effect; the reviewed digest on the
-- reviewed (or, for a create, newly stamped) object, not ready, is landed; an
-- owned target that is gone or carries another UID, or an object not stamped
-- as this member's at a create's or update's address (F66, F68), is gone, and
-- so is one being deleted (G5), whose deletion is a retire's landed effect; a
-- failed object of this operation is a terminal partial effect. Anything else
-- stays unknown.
settleMutation :: KubernetesMutation -> KubernetesState -> KubernetesState -> Maybe ContentDigest -> RecoveryDecision -> Settlement
settleMutation mutation before current stamp decision = case decision of
  RecoveryProvedComplete _ -> SettledUnknown "the effect is proved complete" "inventory resume"
  RecoveryLandedUnready physical -> SettledLanded physical
  RecoveryAwaitingReadiness physical -> SettledLanded physical
  RecoveryTargetReplaced physical -> SettledTargetGone (Just physical)
  RecoveryTerminalFailure physical -> SettledTerminalPartial physical
  -- G5, RES-4 §3 and U6: a DELETE that finalizers hold leaves the object with
  -- its UID and a deletion timestamp. On the reviewed object a retire's own
  -- DELETE is landed; an object a create or update finds being deleted
  -- outside review is gone, whatever its stamp says.
  _
    | KubernetesTerminating physical _ _ _ <- current ->
        case mutationAction mutation of
          RetireResource | beforeIdentity == Just physical -> SettledLanded physical
          action | action `elem` [CreateResource, UpdateResource] -> SettledTargetGone (Just physical)
          _ -> SettledUnknown (unresolved decision) "a corrected review, or an attested close"
  _ | Right () <- requireSameBefore mutation before -> SettledNoEffect "the reviewed before-state is unchanged"
  -- F67, RES-4 U3: an update writes its stamp in the same atomic write as its
  -- spec, so on the reviewed UID the stamp says which write is live, whatever
  -- status or controller metadata did meanwhile. A drift repair, whose before
  -- stamp already was the reviewed digest, is decided by the rows below.
  _
    | stampProves
    , stamp == mutationBeforeStamp mutation ->
        SettledNoEffect "the reviewed object still carries its before-state stamp"
    | stampProves
    , stamp == Just (mutationNativeDigest mutation)
    , Just physical <- beforeIdentity ->
        SettledLanded physical
  _ -> case current of
    -- F66, F68: a create writes only to an empty address and an update only to
    -- the reviewed UID, and both stamp the object as this member's, so another
    -- object there not stamped as this member proves the write is not live.
    KubernetesPresent physical _ owner _ | notLive physical owner -> SettledTargetGone (Just physical)
    KubernetesNotReady physical _ owner _ | notLive physical owner -> SettledTargetGone (Just physical)
    KubernetesFailed physical _ owner _ | notLive physical owner -> SettledTargetGone (Just physical)
    KubernetesAbsent _
      | Just _ <- beforeIdentity -> SettledTargetGone Nothing
    KubernetesPresent physical _ (Just owner) _
      | owner == resource, Just prior <- beforeIdentity, prior /= physical -> SettledTargetGone (Just physical)
    KubernetesNotReady physical _ (Just owner) _
      | owner == resource, Just prior <- beforeIdentity, prior /= physical -> SettledTargetGone (Just physical)
    KubernetesNotReady physical _ (Just owner) digest
      | owner == resource
      , digest == mutationNativeDigest mutation
      , maybe True (== physical) beforeIdentity ->
          SettledLanded physical
    KubernetesFailed physical _ (Just owner) digest
      | owner == resource
      , digest == mutationNativeDigest mutation ->
          SettledTerminalPartial physical
    _ -> SettledUnknown (unresolved decision) "a corrected review, or an attested close"
  where
    resource = mutationResource mutation
    stampProves = stampDistinguishes mutation && isJust beforeIdentity && onReviewed == beforeIdentity
    onReviewed = case current of
      KubernetesPresent uid _ (Just owner) _ | owner == resource -> Just uid
      KubernetesNotReady uid _ (Just owner) _ | owner == resource -> Just uid
      KubernetesFailed uid _ (Just owner) _ | owner == resource -> Just uid
      _ -> Nothing
    notLive physical owner = owner /= Just resource && (createdOver || updatedOver physical)
    createdOver = mutationAction mutation == CreateResource && (case mutationBefore mutation of KubernetesAbsent {} -> True; _ -> False)
    updatedOver physical = mutationAction mutation == UpdateResource && maybe False (/= physical) beforeIdentity
    -- The owned object the operation was reviewed against, if any.
    beforeIdentity = case mutationBefore mutation of
      KubernetesPresent prior _ (Just owner) _ | owner == resource -> Just prior
      KubernetesNotReady prior _ (Just owner) _ | owner == resource -> Just prior
      KubernetesFailed prior _ (Just owner) _ | owner == resource -> Just prior
      _ -> Nothing
    unresolved = \case
      RecoveryUnresolved reason -> reason
      RecoverySafeToRetry -> "a retry is safe but the effect is not proved absent"
      other -> T.pack (show other)

requireSameBefore :: KubernetesMutation -> KubernetesState -> Either Text ()
requireSameBefore mutation current =
  if mutationAction mutation == RunDeclaredOperation
    then case current of
      KubernetesPresent _ _ (Just owner) digest
        | owner == mutationResource mutation && digest == mutationNativeDigest mutation -> Right ()
      _ -> Left "declared Kubernetes Job is not complete at the reviewed digest"
    else
      if mutationAction mutation == VerifyResource
        then case (mutationBefore mutation, current) of
          ( KubernetesPresent expectedPhysical _ (Just expectedOwner) expectedDigest
            , KubernetesPresent physical _ (Just owner) digest
            )
              | expectedPhysical == physical && expectedOwner == owner
              , owner == mutationResource mutation
              , expectedDigest == digest && digest == mutationNativeDigest mutation ->
                  Right ()
          ( KubernetesNotReady expectedPhysical _ (Just expectedOwner) expectedDigest
            , KubernetesPresent physical _ (Just owner) digest
            )
              | Kubernetes _ "serving.knative.dev" kind (Just _) _ <- mutationAddress mutation
              , nameText kind == "domainmapping"
              , expectedPhysical == physical && expectedOwner == owner
              , owner == mutationResource mutation
              , expectedDigest == digest && digest == mutationNativeDigest mutation ->
                  Right ()
          _ -> Left "Kubernetes object identity or desired fields changed since review"
        else
          if current == mutationBefore mutation
            then Right ()
            else Left "Kubernetes object changed since review; replan before mutation"

knativeServiceAddress :: ProviderAddress -> Bool
knativeServiceAddress (Kubernetes _ "serving.knative.dev" kind (Just _) _) = nameText kind == "service"
knativeServiceAddress _ = False

statefulSetAddress :: ProviderAddress -> Bool
statefulSetAddress (Kubernetes _ "apps" kind (Just _) _) = nameText kind == "statefulset"
statefulSetAddress _ = False

deploymentAddress :: ProviderAddress -> Bool
deploymentAddress (Kubernetes _ "apps" kind (Just _) _) = nameText kind == "deployment"
deploymentAddress _ = False

domainMappingAddress :: ProviderAddress -> Bool
domainMappingAddress (Kubernetes _ "serving.knative.dev" kind (Just _) _) = nameText kind == "domainmapping"
domainMappingAddress _ = False

completionProof :: KubernetesMutation -> KubernetesState -> Either Text ContentDigest
completionProof mutation state
  | mutationAction mutation == VerifyResource
  , Left reason <- requireSameBefore mutation state =
      Left reason
  | mutationAction mutation == RetireResource = case state of
      KubernetesAbsent absence -> case mutationBefore mutation of
        KubernetesPresent physical _ _ _ ->
          contentDigest
            <$> canonicalValue
              ( object
                  [ "operation" .= mutationOperation mutation
                  , "resource" .= mutationResource mutation
                  , "removedPhysical" .= physical
                  , "absence" .= absence
                  ]
              )
        KubernetesNotReady physical _ _ _ ->
          contentDigest
            <$> canonicalValue
              ( object
                  [ "operation" .= mutationOperation mutation
                  , "resource" .= mutationResource mutation
                  , "removedPhysical" .= physical
                  , "absence" .= absence
                  ]
              )
        KubernetesFailed physical _ _ _ ->
          contentDigest
            <$> canonicalValue
              ( object
                  [ "operation" .= mutationOperation mutation
                  , "resource" .= mutationResource mutation
                  , "removedPhysical" .= physical
                  , "absence" .= absence
                  ]
              )
        _ -> Left "collection lacks a present historical precondition"
      KubernetesUnknown reason -> Left ("Kubernetes observation unavailable: " <> reason)
      KubernetesNotReady {} -> Left "Kubernetes object remains present but is not ready"
      KubernetesFailed {} -> Left "Kubernetes Job has a terminal failure"
      _ -> Left "collected Kubernetes object remains present or was replaced"
  -- ADR 27 (N9): an update or adoption writes the reviewed object in place,
  -- so only that object proves it; a same-stamp replacement does not.
  | mutationAction mutation `elem` [UpdateResource, AdoptResource]
  , Just reviewed <- statePhysical (mutationBefore mutation)
  , Just live <- statePhysical state
  , live /= reviewed =
      Left "Kubernetes object was replaced; it is not the reviewed object the operation wrote"
  | otherwise = case state of
      KubernetesPresent physical _ (Just owner) digest
        | owner == mutationResource mutation && digest == mutationNativeDigest mutation ->
            contentDigest <$> canonicalValue (object ["operation" .= mutationOperation mutation, "resource" .= owner, "physicalIdentity" .= physical, "desiredDigest" .= digest])
      KubernetesUnknown reason -> Left ("Kubernetes observation unavailable: " <> reason)
      KubernetesNotReady {} -> Left "Kubernetes object remains present but is not ready"
      KubernetesFailed {} -> Left "Kubernetes Job has a terminal failure"
      _ -> Left "Kubernetes object is absent, foreign, or differs from the reviewed native object"

-- | The identity of an observed object, when one is present.
statePhysical :: KubernetesState -> Maybe PhysicalIdentity
statePhysical = \case
  KubernetesPresent physical _ _ _ -> Just physical
  KubernetesNotReady physical _ _ _ -> Just physical
  KubernetesFailed physical _ _ _ -> Just physical
  KubernetesReplacementRequired physical _ _ _ -> Just physical
  _ -> Nothing

instance ToJSON KubernetesState where
  toJSON = \case
    KubernetesAbsent proof -> object ["kind" .= ("absent" :: Text), "proof" .= proof]
    KubernetesPresent physical revision owner digest -> object ["kind" .= ("present" :: Text), "physical" .= physical, "resourceVersion" .= revision, "owner" .= owner, "digest" .= digest]
    KubernetesNotReady physical revision owner digest -> object ["kind" .= ("not-ready" :: Text), "physical" .= physical, "resourceVersion" .= revision, "owner" .= owner, "digest" .= digest]
    KubernetesFailed physical revision owner digest -> object ["kind" .= ("failed" :: Text), "physical" .= physical, "resourceVersion" .= revision, "owner" .= owner, "digest" .= digest]
    KubernetesReplacementRequired physical revision owner digest -> object ["kind" .= ("replacement-required" :: Text), "physical" .= physical, "resourceVersion" .= revision, "owner" .= owner, "digest" .= digest]
    KubernetesTerminating physical revision owner digest -> object ["kind" .= ("terminating" :: Text), "physical" .= physical, "resourceVersion" .= revision, "owner" .= owner, "digest" .= digest]
    KubernetesUnknown reason -> object ["kind" .= ("unknown" :: Text), "reason" .= reason]

instance FromJSON KubernetesState where
  parseJSON = withObject "Kubernetes state" $ \o -> do
    kind <- o .: "kind" :: Parser Text
    case kind of
      "absent" -> KubernetesAbsent <$> o .: "proof"
      "present" -> KubernetesPresent <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "owner" <*> o .: "digest"
      "not-ready" -> KubernetesNotReady <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "owner" <*> o .: "digest"
      "failed" -> KubernetesFailed <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "owner" <*> o .: "digest"
      "replacement-required" -> KubernetesReplacementRequired <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "owner" <*> o .: "digest"
      "terminating" -> KubernetesTerminating <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "owner" <*> o .: "digest"
      "unknown" -> KubernetesUnknown <$> o .: "reason"
      _ -> fail "unknown Kubernetes state"

instance ToJSON KubernetesMutation where
  toJSON mutation =
    object
      ( [ "version" .= mutationVersion mutation
        , "operation" .= mutationOperation mutation
        , "inputDigest" .= mutationInputDigest mutation
        , "action" .= mutationAction mutation
        , "resource" .= mutationResource mutation
        , "address" .= mutationAddress mutation
        , "nativeJson" .= mutationNativeJson mutation
        , "nativeDigest" .= mutationNativeDigest mutation
        , "before" .= mutationBefore mutation
        ]
          -- Versions 1 and 2 keep their exact earlier bytes.
          <> maybe [] (\takeover -> ["takeover" .= takeover]) (mutationTakeover mutation)
          <> ["beforeStamp" .= mutationBeforeStamp mutation | mutationAction mutation == UpdateResource]
      )

instance FromJSON KubernetesMutation where
  parseJSON = withObject "Kubernetes mutation" $ \o -> do
    action <- o .: "action"
    -- An update records its before-state stamp, even when it is null.
    stamp <-
      if action == UpdateResource
        then maybe (fail "a Kubernetes update mutation lacks its before-state stamp") parseJSON (KM.lookup "beforeStamp" o)
        else pure Nothing
    KubernetesMutation <$> o .: "version" <*> o .: "operation" <*> o .: "inputDigest" <*> pure action <*> o .: "resource" <*> o .: "address" <*> o .: "nativeJson" <*> o .: "nativeDigest" <*> o .: "before" <*> o .:? "takeover" <*> pure stamp

instance ToJSON FieldTakeover where
  toJSON takeover =
    object
      [ "physical" .= takeoverPhysical takeover
      , "resourceVersion" .= takeoverResourceVersion takeover
      , "managers" .= takeoverManagers takeover
      ]

instance FromJSON FieldTakeover where
  parseJSON = withObject "Kubernetes field takeover" $ \o ->
    FieldTakeover <$> o .: "physical" <*> o .: "resourceVersion" <*> o .: "managers"

-- | G4, RES-4 U4 (E1, E3, E8, E13): every 4xx answer from the API server left
-- the object unchanged, so a write kubectl reports refused that way had no
-- effect. A server-side apply field conflict is a 409. Only a missing answer
-- (transport failure, timeout) or a 5xx can hide a committed write.
kubectlRefusal :: Text -> Maybe Text
kubectlRefusal errors = listToMaybe [line | line <- map T.strip (T.lines errors), any (`T.isPrefixOf` line) refusals]
  where
    refusals =
      ["Error from server (" <> code <> ")" | code <- ["Conflict", "Invalid", "AlreadyExists", "NotFound", "Forbidden", "BadRequest"]]
        <> ["error: Operation cannot be fulfilled", "error: Apply failed with"]

-- | F67, G6: whether an update's before stamp can tell the reviewed write from
-- its before-state, for settlement and for the write guard alike. It must
-- exist and differ from the reviewed digest: a drift repair's before stamp
-- already is the reviewed digest, so it proves nothing either way.
stampDistinguishes :: KubernetesMutation -> Bool
stampDistinguishes mutation =
  mutationAction mutation == UpdateResource && maybe False (/= mutationNativeDigest mutation) (mutationBeforeStamp mutation)

-- | G6, RES-4 U10: the guard before an update writes. It needs the reviewed
-- UID, this member's ownership and the before-state stamp, not the
-- resourceVersion: the write carries the fresh one, and the runtime repeats
-- the guard on its managed-fields read. A retire needs the reviewed UID, this
-- member's ownership and the reviewed digest, and deletes with the fresh
-- resourceVersion: an accepted, finalizer-held DELETE is terminating (G5,
-- RES-4 U6), never an owned live object, so it is not deleted twice. Other
-- actions keep the exact before-state.
requireWriteTarget :: KubernetesMutation -> KubernetesState -> Maybe ContentDigest -> Either Text ()
requireWriteTarget mutation current stamp = case mutationAction mutation of
  -- Only a before stamp other than the reviewed digest can tell the reviewed
  -- write from the before-state (F67). Without one, a drift repair keeps the
  -- exact before-state: the operator reviewed overwriting that object. An
  -- update whose before-state already carried the desired fields (F88: a
  -- declaration change with unchanged native bytes) is guarded by the
  -- reviewed object, this member's ownership and that digest, so a
  -- controller's status write, such as every CronJob run, does not refuse it.
  UpdateResource
    | not (stampDistinguishes mutation) ->
        if inSync && sameObject && digestOf current == digestOf (mutationBefore mutation)
          then Right ()
          else requireSameBefore mutation current
    | not sameObject -> Left "Kubernetes object changed since review; replan before mutation"
    | stamp /= mutationBeforeStamp mutation -> Left "Kubernetes object's stamp changed since review; replan before mutation"
    | otherwise -> Right ()
  RetireResource
    | sameObject && digestOf current == digestOf (mutationBefore mutation) -> Right ()
    | otherwise -> Left "Kubernetes object changed since review; replan before mutation"
  _ -> requireSameBefore mutation current
  where
    owned state = case state of
      KubernetesPresent uid _ (Just owner) _ | owner == mutationResource mutation -> Just uid
      KubernetesNotReady uid _ (Just owner) _ | owner == mutationResource mutation -> Just uid
      KubernetesFailed uid _ (Just owner) _ | mutationAction mutation == RetireResource, owner == mutationResource mutation -> Just uid
      _ -> Nothing
    sameObject = isJust (owned (mutationBefore mutation)) && owned current == owned (mutationBefore mutation)
    inSync = digestOf (mutationBefore mutation) == Just (mutationNativeDigest mutation)
    digestOf state = case state of
      KubernetesPresent _ _ _ digest -> Just digest
      KubernetesNotReady _ _ _ digest -> Just digest
      KubernetesFailed _ _ _ digest | mutationAction mutation == RetireResource -> Just digest
      _ -> Nothing

-- | G6, RES-4 U10: a write refused because the object moved after the read
-- that guarded it (its resourceVersion precondition failed). The write step
-- re-reads and retries it; only then does the refusal stand.
resourceVersionConflict :: Text -> Bool
resourceVersionConflict = T.isInfixOf "the object has been modified"

-- | Only a version-3 update carries a takeover, bound to its own exact
-- precondition; no other version may carry one.
orTakeover :: Either Text () -> KubernetesMutation -> Either Text ()
orTakeover versionCheck mutation = case (mutationVersion mutation, mutationTakeover mutation, mutationBefore mutation) of
  (3, Just takeover, before)
    | mutationAction mutation == UpdateResource
    , not (null (takeoverManagers takeover))
    , Just (physical, revision) <- presentIdentity before
    , physical == takeoverPhysical takeover && revision == takeoverResourceVersion takeover ->
        Right ()
  (3, _, _) -> Left "Kubernetes field takeover is not bound to its reviewed update precondition"
  (_, Just _, _) -> Left "only a version-3 Kubernetes update may carry a field takeover"
  _ -> versionCheck
  where
    presentIdentity (KubernetesPresent physical revision _ _) = Just (physical, revision)
    presentIdentity (KubernetesNotReady physical revision _ _) = Just (physical, revision)
    presentIdentity _ = Nothing
