-- | Explicit-context kubectl transport for reviewed Kubernetes objects.
-- Create is a server-side create-only request. Ordinary updates are server-side
-- apply; an unnamed Service port transition uses a guarded JSON Patch.
-- Both include UID and resourceVersion checks. A forced transfer from the
-- create operation is allowed only after a live managed-fields check proves
-- there is no foreign owner of the object's non-status fields. A
-- transport failure is ambiguous until a new observation proves its outcome.
module Nagare.Inventory.Adapters.KubernetesRuntime
  ( KubernetesRuntimeConfig (..)
  , identified
  , mkKubernetesRuntimeOps
  , mkKubernetesRuntimeOpsWithCacheKey
  , mkKubernetesRuntimeOpsAndBatchWithCacheKey
  , observeKubernetesBatchWithGuard
  , desiredFieldsMatch
  , deploymentSelectorReplacement
  , statefulSetImmutableReplacement
  , parseObserved
  , confirmInventoryFieldOwnership
  , confirmInventoryFieldOwnershipFor
  , readLiveManagedObject
  , waitForReadiness
  , jobCompleted
  , readBackupReceiptFromCompletedPod
  , readCompletedJobContainerMessage
  , backupReceiptFromPodList
  , completedJobContainerMessageFromPodList
  , crdEstablished
  , certificateReady
  , knativeReady
  , domainMappingReady
  , materializeCredential
  , materializeLocalObjectStoreCredential
  , materializeLocalObjectStoreCredentialWith
  , minioSourceData
  , supportedUpdateAddress
  , supportedUpdateKinds
  , readinessKinds
  , supportsReadiness
  , credentialDataMatches
  , generatedCredentialTemplate
  , databaseCredentialKind
  , deploymentAvailable
  , statefulSetReady
  , readinessForAddress
  , observeKubernetesHealth
  , objectReadArguments
  , materializeCacheKey
  , cacheClientDataMatches
  , withoutCacheClientData
  , observeCacheClientOutput
  , collectionDeleteRequest
  )
where

import Control.Concurrent (threadDelay)
import Data.Aeson
import Data.Aeson.Key (Key)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter (AdapterExecution (..), OperationAction (..))
import Nagare.Inventory.Adapters.CredentialTemplate
import Nagare.Inventory.Adapters.Kubernetes
import Nagare.Inventory.Adapters.KubernetesCollection (collectionDeleteRequest)
import Nagare.Inventory.Adapters.KubernetesFields (desiredFieldsMatch)
import Nagare.Inventory.Adapters.KubernetesKinds (readinessKinds, supportedUpdateKinds)
import Nagare.Inventory.Adapters.KubernetesProof (kubectlRefusal, resourceVersionConflict)
import Nagare.Inventory.Adapters.KubernetesReadiness
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect))
import Nagare.Inventory.KubernetesConfiguration (confirmInventoryFieldOwnership, confirmInventoryFieldOwnershipFor, confirmReviewedFieldTakeover, confirmTakeoverSettled, confirmUpdateTarget, inventoryFieldHandoverPatch, liveStamp, takeoverSettlementPatch)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (..), invokeKubectl)
import Nagare.Inventory.Migration.PostgresRename (migrationFenced, scaledToZero)
import Nagare.Ops.CertificateChain (withCertificateDiagnosis)
import Nagare.Resource.Inventory (ManagedResource (..))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import System.Exit (ExitCode (..))

mkKubernetesRuntimeOps ::
  KubernetesRuntimeConfig ->
  Map ResourceId (ManagedResource, ByteString) ->
  KubernetesAdapterOps
mkKubernetesRuntimeOps config = mkKubernetesRuntimeOpsWithCacheKey config (\_ -> pure (Left "cache public-key resolver is not installed"))

mkKubernetesRuntimeOpsWithCacheKey ::
  KubernetesRuntimeConfig ->
  (ResourceId -> IO (Either Text Text)) ->
  Map ResourceId (ManagedResource, ByteString) ->
  KubernetesAdapterOps
mkKubernetesRuntimeOpsWithCacheKey config resolveCacheKey specs =
  fst (mkKubernetesRuntimeOpsAndBatchWithCacheKey config resolveCacheKey specs)

mkKubernetesRuntimeOpsAndBatchWithCacheKey ::
  KubernetesRuntimeConfig ->
  (ResourceId -> IO (Either Text Text)) ->
  Map ResourceId (ManagedResource, ByteString) ->
  (KubernetesAdapterOps, [ResourceId] -> IO [KubernetesState])
mkKubernetesRuntimeOpsAndBatchWithCacheKey config resolveCacheKey specs =
  ( KubernetesAdapterOps
      { kubernetesContext = runtimeContext config
      , kubernetesObserveStamped = observe
      , kubernetesMutateConditional = mutate (1 :: Int)
      }
  , observeKubernetesBatchWithGuard (runtimeGuard config) (fmap fst . observeWithoutGuard)
  )
  where
    observe resource = do
      guarded <- runtimeGuard config
      case guarded of
        Left reason -> pure (KubernetesUnknown ("cluster guard refused: " <> reason), Nothing)
        Right () -> observeWithoutGuard resource
    observeWithoutGuard resource = case Map.lookup resource specs of
      Nothing -> pure (KubernetesUnknown "Kubernetes resource has no native binding", Nothing)
      Just (declaration, native) -> case address declaration of
        Kubernetes _ group kind namespace name -> do
          result <- invoke config (objectRead group kind namespace name) ""
          case result of
            Left reason -> pure (KubernetesUnknown reason, Nothing)
            -- Before bootstrap installs a CRD, the API server can prove
            -- that no instance of its kind is currently addressable.
            -- Other get failures remain unknown, including authorization
            -- and transport failures.
            Right (ExitFailure _, _, errors)
              | "the server doesn't have a resource type" `T.isInfixOf` T.pack errors ->
                  pure (KubernetesAbsent (contentDigest (TE.encodeUtf8 (resourceIdText resource <> ":absent"))), Nothing)
              | otherwise -> pure (KubernetesUnknown "kubectl get failed", Nothing)
            Right (ExitSuccess, output, _)
              | null output -> pure (KubernetesAbsent (contentDigest (TE.encodeUtf8 (resourceIdText resource <> ":absent"))), Nothing)
              | otherwise -> case parseObserved config resource native (T.pack output) of
                  Left reason -> pure (KubernetesUnknown reason, Nothing)
                  Right state -> (,liveStamp (T.pack output)) <$> observeCacheClientOutput resolveCacheKey native (T.pack output) state
        _ -> pure (KubernetesUnknown "bound resource has no Kubernetes address", Nothing)
    mutate attempt mutation = do
      guarded <- runtimeGuard config
      case guarded of
        Left reason -> pure (AdapterEffectAmbiguous ("cluster guard refused before Kubernetes write: " <> reason))
        Right () -> do
          materialized <- case mutationAction mutation of
            CreateResource -> materializeLocalObjectStoreCredential config (mutationNativeJson mutation)
            _ -> pure (Right (mutationNativeJson mutation))
          resolved <-
            if mutationAction mutation == RetireResource
              then pure (Right "")
              else case materialized of
                Left reason -> pure (Left reason)
                Right native -> materializeCacheKey resolveCacheKey native
          -- F72: an update of an unready object (a correction) is written like
          -- any other; the guard is its UID, stamp and field owners, read live,
          -- and the transport still waits for readiness after the write.
          let updateBefore = case (mutationAction mutation, mutationBefore mutation) of
                (UpdateResource, KubernetesNotReady uid revision owner digest) -> KubernetesPresent uid revision owner digest
                _ -> mutationBefore mutation
          request <- case (mutationAction mutation, updateBefore) of
            (CreateResource, KubernetesAbsent _) ->
              pure ((["create", "--field-manager=nagare-inventory", "-f", "-"],) <$> resolved)
            (AdoptResource, KubernetesPresent uid revision Nothing digest)
              | digest == mutationNativeDigest mutation ->
                  adoptionPatch config mutation uid revision
            (RetireResource, KubernetesPresent uid revision (Just owner) digest)
              | owner == mutationResource mutation
              , digest == mutationNativeDigest mutation ->
                  pure (collectionDeleteRequest (mutationAddress mutation) uid revision)
            -- A retained StatefulSet is usually scaled down or unready; the
            -- server preconditions still bind its exact UID and version.
            (RetireResource, KubernetesNotReady uid revision (Just owner) digest)
              | owner == mutationResource mutation
              , digest == mutationNativeDigest mutation ->
                  pure (collectionDeleteRequest (mutationAddress mutation) uid revision)
            (RetireResource, KubernetesFailed uid revision (Just owner) digest)
              | owner == mutationResource mutation
              , digest == mutationNativeDigest mutation ->
                  pure (collectionDeleteRequest (mutationAddress mutation) uid revision)
            (UpdateResource, KubernetesPresent _ _ _ _)
              | not (supportedUpdateAddress (mutationAddress mutation)) ->
                  pure (Left "Kubernetes update kind lacks a proved conditional mutation policy")
            (UpdateResource, KubernetesPresent uid _ _ _) -> do
              case generatedCredentialTemplate (mutationNativeJson mutation) of
                Left reason -> pure (Left reason)
                Right True -> pure (Left "generated credential updates require a dedicated data-preserving operation")
                Right False -> do
                  ownership <- verifyLiveOwnership config (mutationAddress mutation) uid (mutationBeforeStamp mutation) (mutationTakeover mutation)
                  handed <- case ownership of
                    Left reason -> pure (Left reason)
                    Right (observed, revision) -> fmap (observed,) <$> handOverInventoryFields config (mutationAddress mutation) uid revision observed
                  pure $ do
                    (observed, fresh) <- handed
                    native <- resolved
                    case mutationAddress mutation of
                      Kubernetes _ "" kind namespace name | nameText kind == "service" ->
                        case servicePortPatch uid fresh native observed of
                          Left reason -> Left reason
                          Right (Just patch) ->
                            Right
                              ( ["patch", "service", T.unpack (nameText name)]
                                  <> namespaceArgs namespace
                                  <> ["--type=json", "--field-manager=nagare-inventory", "-p", T.unpack patch]
                              , ""
                              )
                          Right Nothing -> applyRequest uid fresh native
                      _ -> applyRequest uid fresh native
            _ -> pure (Left "Kubernetes transport received an unsupported action or precondition")
          case request of
            -- The handover read a live resourceVersion; a controller may have moved it.
            Left reason | mutationAction mutation == UpdateResource, attempt < 3, handoverFailure `T.isPrefixOf` reason -> mutate (attempt + 1) mutation
            Left reason -> pure (AdapterEffectFailed (KnownNoEffect reason))
            Right (arguments, body) -> do
              -- ADR 27: a write returns the object it wrote; its UID is the
              -- identity the journal records, whatever happens afterwards.
              let writes = mutationAction mutation /= RetireResource
              result <- invoke config (arguments <> (if writes then ["-o", "json"] else [])) (T.unpack body)
              case result of
                Right (ExitSuccess, _, _)
                  | not writes ->
                      waitForCollection config (mutationAddress mutation)
                Right (ExitSuccess, output, _)
                  | Just takeover <- mutationTakeover mutation -> do
                      live <- settleTakeover config (mutationAddress mutation) takeover (3 :: Int)
                      identified output <$> case live >>= confirmTakeoverSettled (Just (mutationAddress mutation)) (takeoverPhysical takeover) of
                        Left reason -> pure (AdapterEffectAmbiguous reason)
                        Right () -> waitForReadiness config (mutationAddress mutation)
                  | otherwise -> identified output <$> waitForReadiness config (mutationAddress mutation)
                Right (ExitFailure _, _, errors) | mutationAction mutation == UpdateResource, attempt < 3, resourceVersionConflict (T.pack errors) -> mutate (attempt + 1) mutation
                Right (ExitFailure _, _, errors) | Just refusal <- kubectlRefusal (T.pack errors) -> pure (AdapterEffectFailed (KnownNoEffect refusal))
                _ -> pure (AdapterEffectAmbiguous "Kubernetes write did not return success; reobserve before retry")

-- | Attach the UID of the object a write returned. Output that names no UID
-- leaves the effect unidentified, so the member stays unrecorded.
identified :: String -> AdapterExecution -> AdapterExecution
identified output outcome = maybe outcome (`AdapterEffectIdentified` outcome) returned
  where
    returned = either (const Nothing) Just $ do
      value <- first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 (T.pack output)) :: Either String Value)
      metadataOf value >>= fieldText "uid" >>= mkPhysicalIdentity

handoverFailure :: Text
handoverFailure = "Kubernetes managed-field handover failed"

-- | Give Nagare's create-time field ownership to its server-side apply before
-- an update, returning the resourceVersion the apply must name. It changes
-- ownership only, so landing it without the update is harmless (EP-256).
handOverInventoryFields :: KubernetesRuntimeConfig -> ProviderAddress -> PhysicalIdentity -> Text -> Value -> IO (Either Text Text)
handOverInventoryFields config address uid revision observed = case inventoryFieldHandoverPatch uid revision observed of
  Left reason -> pure (Left reason)
  Right Nothing -> pure (Right revision)
  Right (Just patch) -> (>>= (\value -> metadataOf value >>= fieldText "resourceVersion")) <$> patchManagedFields config address patch

-- | Apply a JSON Patch that rewrites only managed-field ownership, returning the patched object.
patchManagedFields :: KubernetesRuntimeConfig -> ProviderAddress -> Text -> IO (Either Text Value)
patchManagedFields config address patch = case address of
  Kubernetes _ group kind namespace name -> do
    result <-
      invoke
        config
        ( ["patch", kindToken group kind, T.unpack (nameText name)]
            <> namespaceArgs namespace
            <> ["--type=json", "--field-manager=nagare-inventory", "-p", T.unpack patch, "-o", "json"]
        )
        ""
    pure $ case result of
      Right (ExitSuccess, output, _) -> first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 (T.pack output)) :: Either String Value)
      _ -> Left handoverFailure
  _ -> pure (Left "Kubernetes managed-field handover needs a Kubernetes address")

-- | The live object after a takeover's forced apply, with the reviewed writers' shared ownership
-- of Nagare's fields ended ('takeoverSettlementPatch'). A controller's status write may move the
-- resourceVersion under the patch, so it is retried from a fresh read.
settleTakeover :: KubernetesRuntimeConfig -> ProviderAddress -> FieldTakeover -> Int -> IO (Either Text Value)
settleTakeover config address takeover attempts = do
  live <- readLiveManagedObject config address
  case live >>= takeoverSettlementPatch (Just address) (takeoverManagers takeover) (takeoverPhysical takeover) of
    Left reason -> pure (Left reason)
    Right Nothing -> pure live
    Right (Just patch) ->
      patchManagedFields config address patch >>= \case
        Left _ | attempts > 1 -> settleTakeover config address takeover (attempts - 1)
        Left reason -> pure (Left reason)
        Right _ -> readLiveManagedObject config address

-- | A review observes one explicit Kubernetes context. Validate the ambient
-- context and server node before and after the read-only scan; discard every
-- observation if either check fails. Individual effect paths retain their own
-- fresh guard calls through 'kubernetesObserve' and 'kubernetesMutateConditional'.
observeKubernetesBatchWithGuard ::
  IO (Either Text ()) ->
  (ResourceId -> IO KubernetesState) ->
  [ResourceId] ->
  IO [KubernetesState]
observeKubernetesBatchWithGuard checkGuard observe resources
  | null resources = pure []
  | otherwise = do
      before <- checkGuard
      case before of
        Left reason -> pure (refused reason)
        Right () -> do
          states <- traverse observe resources
          after <- checkGuard
          pure (either refused (const states) after)
  where
    refused reason =
      replicate
        (length resources)
        (KubernetesUnknown ("cluster guard refused: " <> reason))

-- | A successful DELETE can precede actual removal, especially for controllers.
-- Keep the effect ambiguous until the API confirms the address is absent; the
-- adapter's final verification also checks for a replacement incarnation.
waitForCollection :: KubernetesRuntimeConfig -> ProviderAddress -> IO AdapterExecution
waitForCollection config address = case address of
  Kubernetes _ group kind namespace name -> do
    let token = kindToken group kind <> "/" <> T.unpack (nameText name)
    waited <- invoke config (["wait", "--for=delete", token, "--timeout=30s"] <> namespaceArgs namespace) ""
    pure $ case waited of
      Right (ExitSuccess, _, _) -> AdapterEffectCompleted
      _ -> AdapterEffectAmbiguous "Kubernetes delete returned success but removal is not yet confirmed"
  _ -> pure (AdapterEffectAmbiguous "Kubernetes collection has no native address")

-- | Each admitted kind has disposable-cluster evidence for ownership checks,
-- UID/resourceVersion handling, and its normal update form. New kinds require
-- their own update proof before they can enter this list.
supportedUpdateAddress :: ProviderAddress -> Bool
supportedUpdateAddress (Kubernetes _ group kind _ _) = (group, nameText kind) `elem` supportedUpdateKinds
supportedUpdateAddress _ = False

waitForReadiness :: KubernetesRuntimeConfig -> ProviderAddress -> IO AdapterExecution
waitForReadiness config address = case address of
  Kubernetes _ "batch" kind namespace name
    | nameText kind == "job" -> waitForJob namespace name
  Kubernetes _ "apiextensions.k8s.io" kind namespace name
    | nameText kind == "customresourcedefinition" ->
        waitCondition "established" "crd" namespace name "CustomResourceDefinition"
  Kubernetes _ "cert-manager.io" kind namespace name
    | nameText kind `elem` ["certificate", "clusterissuer"] ->
        waitCondition "ready" (T.unpack (nameText kind)) namespace name "cert-manager resource"
  -- Readiness holds Knative's own Certificate to Ready as well, so it needs the same wait.
  Kubernetes _ "networking.internal.knative.dev" kind namespace name
    | nameText kind == "certificate" ->
        waitCondition "ready" "certificates.networking.internal.knative.dev" namespace name "Knative Certificate"
  -- EP-285: a content route's Kourier Ingress is ready once Kourier reports it so.
  Kubernetes _ "networking.internal.knative.dev" kind namespace name
    | nameText kind == "ingress" ->
        waitCondition "ready" "ingresses.networking.internal.knative.dev" namespace name "Kourier Ingress"
  Kubernetes _ "serving.knative.dev" kind namespace name
    | nameText kind == "service" ->
        waitForWithin "180s" "condition=ready" "ksvc" namespace name "Knative Service"
  Kubernetes _ "serving.knative.dev" kind namespace name
    | nameText kind == "domainmapping" -> do
        ready <- waitCondition "ready" "domainmapping.serving.knative.dev" namespace name "Knative DomainMapping"
        case ready of
          AdapterEffectCompleted -> waitForCertificate namespace name
          other -> pure other
  -- A Deployment's rollout ends on Kubernetes' own verdict: complete, or its
  -- progress deadline exceeded. A slow start is not a stop.
  Kubernetes _ "apps" kind namespace name | nameText kind == "deployment" -> do
    result <- invoke config (["rollout", "status", "deployment/" <> T.unpack (nameText name)] <> namespaceArgs namespace) ""
    pure $ case result of
      Right (ExitSuccess, _, _) -> AdapterEffectCompleted
      _ -> AdapterEffectAmbiguous "Kubernetes Deployment did not prove availability; reobserve before retry"
  Kubernetes _ "apps" kind namespace name | nameText kind `elem` ["statefulset", "daemonset"] -> do
    result <-
      invoke
        config
        ( ["rollout", "status", T.unpack (nameText kind) <> "/" <> T.unpack (nameText name)]
            <> namespaceArgs namespace
            <> ["--timeout=300s"]
        )
        ""
    pure $ case result of
      Right (ExitSuccess, _, _) -> AdapterEffectCompleted
      _ -> AdapterEffectAmbiguous ("Kubernetes " <> (if nameText kind == "daemonset" then "DaemonSet" else "StatefulSet") <> " did not prove readiness; reobserve before retry")
  Kubernetes _ "snapshot.storage.k8s.io" kind namespace name
    | nameText kind == "volumesnapshot" ->
        waitForWithin "300s" "jsonpath={.status.readyToUse}=true" "volumesnapshots.snapshot.storage.k8s.io" namespace name "VolumeSnapshot"
  _ -> pure AdapterEffectCompleted
  where
    waitCondition condition = waitFor ("condition=" <> condition)
    waitFor = waitForWithin "300s"
    -- A Job ends on its own verdict, Complete or Failed (its backoff limit or deadline), however
    -- long it runs: a slow migration is not a stop, and a failed hook stops its deploy at once.
    -- Past five minutes the wait goes on only while the Job has a ready pod, so a Job that never
    -- starts (an image that cannot be pulled) still stops. Any answer other than "not yet" (the
    -- Job is gone, the API refused) ends the wait unproven.
    waitForJob = waitForJobFrom (0 :: Int)
    waitForJobFrom rounds namespace name = do
      let ask condition within =
            invoke config (["wait", "--for=condition=" <> condition, "job/" <> T.unpack (nameText name)] <> namespaceArgs namespace <> ["--timeout=" <> within]) ""
          notYet message = any (`T.isInfixOf` T.pack message) ["timed out waiting for the condition", "condition not met"]
          unproven = AdapterEffectAmbiguous "Kubernetes Job did not prove readiness; reobserve before retry"
          running =
            invoke config (["get", "job", T.unpack (nameText name)] <> namespaceArgs namespace <> ["-o", "json"]) "" <&> \case
              Right (ExitSuccess, output, _)
                | Just (Object job) <- decodeStrict (TE.encodeUtf8 (T.pack output))
                , Just (Object status) <- KM.lookup "status" job
                , Just (Number ready) <- KM.lookup "ready" status ->
                    ready >= 1
              _ -> False
      ask "complete" "10s" >>= \case
        Right (ExitSuccess, _, _) -> pure AdapterEffectCompleted
        Right (_, _, message)
          | notYet message ->
              ask "failed" "0s" >>= \case
                Right (ExitSuccess, _, _) -> pure (AdapterEffectAmbiguous "Kubernetes Job failed; reobserve before retry")
                Right (_, _, message')
                  | notYet message' -> do
                      continue <- if rounds < 29 then pure True else running
                      if continue then waitForJobFrom (rounds + 1) namespace name else pure unproven
                _ -> pure unproven
        _ -> pure unproven
    waitForWithin within for kind namespace name label = do
      result <-
        invoke
          config
          ( ["wait", "--for=" <> for, kind <> "/" <> T.unpack (nameText name)]
              <> namespaceArgs namespace
              <> ["--timeout=" <> within]
          )
          ""
      pure $ case result of
        Right (ExitSuccess, _, _) -> AdapterEffectCompleted
        _ -> AdapterEffectAmbiguous ("Kubernetes " <> label <> " did not prove readiness; reobserve before retry")
    -- EP-183 M1: Ready=True can be an HTTP downgrade while the route's
    -- certificate is pending ('httpDowngraded'). Only then wait for Knative
    -- to serve the host over HTTPS; its URL turns https only with a Ready
    -- certificate. TLS off is left as it is.
    waitForCertificate namespace name =
      readLiveManagedObject config address >>= \case
        Left _ -> pure (AdapterEffectAmbiguous "Knative DomainMapping could not be read after Ready; reobserve before retry")
        Right value
          | httpDowngraded value && tlsOptedOut value -> settleOptOut (30 :: Int)
          | httpDowngraded value -> waitFor ("jsonpath={.status.url}=https://" <> T.unpack (nameText name)) "domainmapping.serving.knative.dev" namespace name "DomainMapping certificate" >>= withCertificateDiagnosis config (nameText name)
          | otherwise -> pure AdapterEffectCompleted
    -- EP-246: an annotation-only update keeps the generation, so Ready, and the downgrade it
    -- reports is stale until Knative reconciles the route's TLS opt-out.
    settleOptOut 0 = pure (AdapterEffectAmbiguous "Knative DomainMapping kept its HTTP downgrade after its TLS opt-out; reobserve before retry")
    settleOptOut remaining =
      threadDelay 1000000 >> readLiveManagedObject config address >>= \case
        Right value | not (httpDowngraded value) -> pure AdapterEffectCompleted
        _ -> settleOptOut (remaining - 1)

-- | A separate read-only condition probe. The UID check prevents a second
-- get from attaching readiness of a replacement to the first observation.
observeKubernetesHealth :: KubernetesRuntimeConfig -> ProviderAddress -> PhysicalIdentity -> IO (Maybe Bool)
observeKubernetesHealth config address physical = case address of
  Kubernetes _ group kind namespace name
    | supportsReadiness address -> do
        guarded <- runtimeGuard config
        case guarded of
          Left _ -> pure Nothing
          Right () -> do
            result <- invoke config (objectRead group kind namespace name) ""
            pure $ case result of
              Right (ExitSuccess, output, _) | not (null output) -> do
                value <- either (const Nothing) Just (eitherDecodeStrict' (TE.encodeUtf8 (T.pack output)))
                metadata <- either (const Nothing) Just (metadataOf value)
                uid <- either (const Nothing) Just (fieldText "uid" metadata)
                if uid == physicalIdentityText physical
                  then readinessForAddress address value
                  else Nothing
              _ -> Nothing
  _ -> pure Nothing

supportsReadiness :: ProviderAddress -> Bool
supportsReadiness address = maybe False (const True) (readinessForAddress address Null)

-- The client ConfigMap's data is delegated at review time, but observation
-- still compares it with the current output of the named logical cache.
observeCacheClientOutput ::
  (ResourceId -> IO (Either Text Text)) ->
  ByteString ->
  Text ->
  KubernetesState ->
  IO KubernetesState
observeCacheClientOutput resolve native response state = case eitherDecodeStrict native of
  Left (_ :: String) -> pure (KubernetesUnknown "cache client review bytes are malformed")
  Right desired -> case cacheClientTemplate desired of
    Left reason -> pure (KubernetesUnknown reason)
    Right Nothing -> pure state
    Right (Just (producer, template)) -> do
      resolved <- resolve producer
      pure $ case resolved of
        Left reason -> KubernetesUnknown reason
        Right key | not (validCachePublicKey key) -> KubernetesUnknown "cache public key is invalid"
        Right key -> case eitherDecodeStrict (TE.encodeUtf8 response) of
          Left (_ :: String) -> KubernetesUnknown "cache client observation is malformed"
          Right observed
            | observedClientText observed == Just (T.replace "${ATTIC_PUBLIC_KEY}" key template) -> state
            | otherwise -> case state of
                KubernetesPresent physical revision owner _ ->
                  KubernetesPresent physical revision owner (contentDigest (TE.encodeUtf8 response))
                _ -> state
  where
    observedClientText (Object root) = case KM.lookup "data" root of
      Just (Object entries) -> case KM.lookup "nix.conf" entries of
        Just (String value) -> Just value
        _ -> Nothing
      _ -> Nothing
    observedClientText _ = Nothing

parseObserved :: KubernetesRuntimeConfig -> ResourceId -> ByteString -> Text -> Either Text KubernetesState
parseObserved config resource native response = do
  observed <- first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 response))
  desired <- first (T.pack . show) (eitherDecodeStrict native)
  metadata <- metadataOf observed
  uid <- fieldText "uid" metadata >>= mkPhysicalIdentity
  revision <- fieldText "resourceVersion" metadata
  annotations <- case KM.lookup "annotations" metadata of
    Nothing -> Right KM.empty
    Just (Object value) -> Right value
    _ -> Left "Kubernetes annotations are malformed"
  let stampedContext = textAt "nagare.dev/context-id" annotations
      stampedOwner = textAt "nagare.dev/resource-id" annotations >>= either (const Nothing) Just . mkResourceId
      owner = if stampedContext == Just (contextIdText (runtimeContext config)) then stampedOwner else Nothing
      desiredDigest = contentDigest native
      fenced = migrationFenced desired observed
      fieldsMatch =
        desiredFieldsMatch (withoutCacheClientData (if fenced then scaledToZero desired else desired)) observed
          && credentialDataMatches desired observed
          && cacheClientDataMatches desired observed
      stampMatches = textAt "nagare.dev/spec-digest" annotations == Just (digestText desiredDigest)
      hasAnyStamp =
        any
          (`KM.member` annotations)
          ["nagare.dev/context-id", "nagare.dev/resource-id", "nagare.dev/spec-digest"]
  when
    (hasAnyStamp && (stampedContext == Nothing || stampedOwner == Nothing))
    (Left "Kubernetes inventory ownership stamp is incomplete or malformed")
  driftDigest <-
    if fieldsMatch && (not hasAnyStamp || stampMatches)
      then Right desiredDigest
      else contentDigest <$> canonicalValue observed
  -- Keep a different logical owner visible to status. A foreign context is
  -- refused below rather than being misclassified as an unstamped object.
  when
    (stampedContext /= Nothing && stampedContext /= Just (contextIdText (runtimeContext config)))
    (Left "Kubernetes object belongs to a different inventory context")
  pure $
    -- G5, RES-4 U6: a DELETE that finalizers hold leaves the object with its
    -- UID and a deletion timestamp; it is no live member, whatever its status.
    if KM.lookup "deletionTimestamp" metadata `notElem` [Nothing, Just Null]
      then KubernetesTerminating uid revision owner driftDigest
      else
        if deploymentSelectorReplacement desired observed
          || statefulSetImmutableReplacement desired observed
          then KubernetesReplacementRequired uid revision owner driftDigest
          else
            if jobFailed observed
              then KubernetesFailed uid revision owner driftDigest
              else
                if fenced || not (observedReady observed)
                  then KubernetesNotReady uid revision owner driftDigest
                  else KubernetesPresent uid revision owner driftDigest

-- A Deployment's selector is immutable at the API server. Only classify a
-- change when both sides state it explicitly; an incomplete projection must
-- remain ordinary drift or unknown rather than claiming replacement proof.
deploymentSelectorReplacement :: Value -> Value -> Bool
deploymentSelectorReplacement desired observed =
  case (selector desired, selector observed) of
    (Just before, Just after) -> before /= after
    _ -> False
  where
    selector (Object root)
      | KM.lookup "apiVersion" root == Just (String "apps/v1")
      , KM.lookup "kind" root == Just (String "Deployment") = do
          Object specValue <- KM.lookup "spec" root
          KM.lookup "selector" specValue
    selector _ = Nothing

-- A StatefulSet's identity-bearing spec fields cannot be changed by an
-- ordinary update. Require both values to be explicit so omitted/defaulted
-- fields do not manufacture a replacement finding.
statefulSetImmutableReplacement :: Value -> Value -> Bool
statefulSetImmutableReplacement desired observed =
  any changed ["selector", "serviceName", "volumeClaimTemplates", "podManagementPolicy"]
  where
    changed field = case (specField desired field, specField observed field) of
      (Just before, Just after)
        | field == "volumeClaimTemplates" -> not (desiredFieldsMatch before after)
        | otherwise -> before /= after
      _ -> False
    specField (Object root) field
      | KM.lookup "apiVersion" root == Just (String "apps/v1")
      , KM.lookup "kind" root == Just (String "StatefulSet") = do
          Object specValue <- KM.lookup "spec" root
          KM.lookup field specValue
    specField _ _ = Nothing

-- | Read the upload container's terminal copy of the object-store receipt.
-- The pod must belong to the exact completed Job UID; the caller validates
-- the receipt against the bound native Job before recording completion.
readBackupReceiptFromCompletedPod ::
  KubernetesRuntimeConfig ->
  Map ResourceId (ManagedResource, ByteString) ->
  ResourceId ->
  PhysicalIdentity ->
  IO (Either Text ByteString)
readBackupReceiptFromCompletedPod config specs resource physical =
  readCompletedJobContainerMessage config specs resource physical "upload"

readCompletedJobContainerMessage ::
  KubernetesRuntimeConfig ->
  Map ResourceId (ManagedResource, ByteString) ->
  ResourceId ->
  PhysicalIdentity ->
  Text ->
  IO (Either Text ByteString)
readCompletedJobContainerMessage config specs resource physical containerName =
  case Map.lookup resource specs of
    Just (declaration, _) -> case address declaration of
      Kubernetes _ "batch" kind (Just namespace) name | nameText kind == "job" -> do
        guarded <- runtimeGuard config
        case guarded of
          Left reason -> pure (Left ("cluster guard refused backup receipt read: " <> reason))
          Right () -> do
            result <-
              invoke
                config
                [ "get"
                , "pods"
                , "--namespace"
                , T.unpack (nameText namespace)
                , "-l"
                , "batch.kubernetes.io/job-name=" <> T.unpack (nameText name)
                , "-o"
                , "json"
                ]
                ""
            pure $ do
              (code, output, _) <- result
              unless (code == ExitSuccess) (Left "Kubernetes backup Pod receipt read failed")
              pods <- first T.pack (eitherDecodeStrict' (TE.encodeUtf8 (T.pack output)))
              completedJobContainerMessageFromPodList physical containerName pods
      _ -> pure (Left "backup receipt resource is not a namespaced Job")
    Nothing -> pure (Left "backup receipt Job lacks its bound native object")

backupReceiptFromPodList :: PhysicalIdentity -> Value -> Either Text ByteString
backupReceiptFromPodList physical =
  completedJobContainerMessageFromPodList physical "upload"

completedJobContainerMessageFromPodList ::
  PhysicalIdentity -> Text -> Value -> Either Text ByteString
completedJobContainerMessageFromPodList physical containerName (Object root) = case KM.lookup "items" root of
  Just (Array items) -> case mapMaybe matchingReceipt (V.toList items) of
    [receipt] -> Right (TE.encodeUtf8 receipt)
    [] -> Left "completed backup Job has no matching upload Pod receipt"
    _ -> Left "completed backup Job has multiple matching upload Pod receipts"
  _ -> Left "Kubernetes Pod list lacks items"
  where
    matchingReceipt (Object pod) = do
      Object metadata <- KM.lookup "metadata" pod
      Array owners <- KM.lookup "ownerReferences" metadata
      guard (any ownedByJob (V.toList owners))
      Object status <- KM.lookup "status" pod
      guard (KM.lookup "phase" status == Just (String "Succeeded"))
      Array containers <- KM.lookup "containerStatuses" status
      container <- findSelected (V.toList containers)
      Object state <- KM.lookup "state" container
      Object terminated <- KM.lookup "terminated" state
      guard (KM.lookup "exitCode" terminated == Just (Number 0))
      String message <- KM.lookup "message" terminated
      guard (not (T.null message))
      pure message
    matchingReceipt _ = Nothing
    ownedByJob (Object owner) =
      KM.lookup "kind" owner == Just (String "Job")
        && KM.lookup "uid" owner == Just (String (physicalIdentityText physical))
        && KM.lookup "controller" owner == Just (Bool True)
    ownedByJob _ = False
    findSelected =
      foldr
        ( \candidate rest -> case candidate of
            Object container | KM.lookup "name" container == Just (String containerName) -> Just container
            _ -> rest
        )
        Nothing
completedJobContainerMessageFromPodList _ _ _ = Left "Kubernetes Pod list is not an object"

-- | The local object's first Secret gets fresh values only at create time.
-- The second namespace receives those exact values after its reviewed
-- prerequisite, without storing them in the review or a fixed manifest.
materializeLocalObjectStoreCredential :: KubernetesRuntimeConfig -> Text -> IO (Either Text Text)
materializeLocalObjectStoreCredential config native =
  -- EP-283: a workload's copy of a store user's credential is read by user name.
  materializeMinioUserCopyWith (\user -> invoke config ["get", "secret", T.unpack user, "-n", "nagare-system", "-o", "json"] "") config native >>= \case
    Left reason -> pure (Left reason)
    Right (Just filled) -> pure (Right filled)
    Right Nothing ->
      materializeLocalObjectStoreCredentialWith
        (invoke config ["get", "secret", "nagare-minio-credentials", "-n", "nagare-system", "-o", "json"] "")
        config
        native

addPreconditions :: PhysicalIdentity -> Text -> Text -> Either Text Text
addPreconditions uid revision native = do
  value <- first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 native))
  metadata <- metadataOf value
  let guarded =
        KM.insert
          "uid"
          (String (physicalIdentityText uid))
          (KM.insert "resourceVersion" (String revision) metadata)
  case value of
    Object root -> TE.decodeUtf8 <$> canonicalValue (Object (KM.insert "metadata" (Object guarded) root))
    _ -> Left "Kubernetes native object is not an object"

applyRequest :: PhysicalIdentity -> Text -> Text -> Either Text ([String], Text)
applyRequest uid revision native = do
  body <- addPreconditions uid revision native
  pure (["apply", "--server-side", "--force-conflicts", "--field-manager=nagare-inventory", "-f", "-"], body)

-- | Adoption changes only Nagare's reserved annotations. The API server
-- tests UID and resourceVersion in the same JSON Patch that writes them, so a
-- replacement or concurrent mutation cannot be stamped from a stale review.
adoptionPatch :: KubernetesRuntimeConfig -> KubernetesMutation -> PhysicalIdentity -> Text -> IO (Either Text ([String], Text))
adoptionPatch config mutation uid revision = case mutationAddress mutation of
  Kubernetes _ group kind namespace name -> do
    fetched <-
      invoke
        config
        ( ["get", kindToken group kind, T.unpack (nameText name)]
            <> namespaceArgs namespace
            <> ["-o", "json"]
        )
        ""
    pure $ do
      observed <- case fetched of
        Right (ExitSuccess, output, _) ->
          first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 (T.pack output)))
        _ -> Left "could not verify the unowned Kubernetes object before adoption"
      metadata <- metadataOf observed
      liveUid <- fieldText "uid" metadata
      liveRevision <- fieldText "resourceVersion" metadata
      unless
        (liveUid == physicalIdentityText uid && liveRevision == revision)
        (Left "Kubernetes adoption identity or resourceVersion changed")
      annotations <- case KM.lookup "annotations" metadata of
        Nothing -> Right Nothing
        Just (Object values) -> Right (Just values)
        _ -> Left "Kubernetes annotations are malformed"
      let reserved =
            [ ("nagare.dev/context-id", contextIdText (runtimeContext config))
            , ("nagare.dev/resource-id", resourceIdText (mutationResource mutation))
            , ("nagare.dev/spec-digest", digestText (mutationNativeDigest mutation))
            ]
      when
        (maybe False (\values -> any (\(key, _) -> KM.member (Key.fromText key) values) reserved) annotations)
        (Left "Kubernetes object already has an inventory ownership stamp")
      let tests =
            [ object ["op" .= ("test" :: Text), "path" .= ("/metadata/uid" :: Text), "value" .= liveUid]
            , object ["op" .= ("test" :: Text), "path" .= ("/metadata/resourceVersion" :: Text), "value" .= liveRevision]
            ]
          writes = case annotations of
            Nothing ->
              [ object
                  [ "op" .= ("add" :: Text)
                  , "path" .= ("/metadata/annotations" :: Text)
                  , "value" .= object [Key.fromText key .= value | (key, value) <- reserved]
                  ]
              ]
            Just _ ->
              [ object
                  [ "op" .= ("add" :: Text)
                  , "path" .= ("/metadata/annotations/" <> T.replace "/" "~1" key)
                  , "value" .= value
                  ]
              | (key, value) <- reserved
              ]
      patch <- canonicalValue (toJSON (tests <> writes))
      pure
        ( ["patch", kindToken group kind, T.unpack (nameText name)]
            <> namespaceArgs namespace
            <> [ "--type=json"
               , "--field-manager=nagare-inventory"
               , "-p"
               , T.unpack (TE.decodeUtf8 patch)
               ]
        , ""
        )
  _ -> pure (Left "Kubernetes adoption has no Kubernetes address")

-- | Service ports use a merge key that includes the port number. SSA can
-- temporarily retain both unnamed entries while changing that number, which
-- fails Service validation. For a port-only transition, replace the entire
-- reviewed port list atomically after testing UID and resourceVersion. Refuse
-- if any other desired field differs, so the patch cannot silently omit it.
servicePortPatch :: PhysicalIdentity -> Text -> Text -> Value -> Either Text (Maybe Text)
servicePortPatch uid revision native observed = do
  desired <- first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 native))
  desiredSpec <- specOf desired
  observedSpec <- specOf observed
  ports <- maybe (Left "reviewed Service lacks spec.ports") Right (KM.lookup "ports" desiredSpec)
  oldPorts <- maybe (Left "observed Service lacks spec.ports") Right (KM.lookup "ports" observedSpec)
  if desiredFieldsMatch ports oldPorts
    then Right Nothing
    else do
      desiredMetadata <- metadataOf desired
      observedMetadata <- metadataOf observed
      desiredAnnotations <- annotationsOf desiredMetadata
      observedAnnotations <- annotationsOf observedMetadata
      newDigest <- maybe (Left "reviewed Service lacks spec digest") Right (KM.lookup "nagare.dev/spec-digest" desiredAnnotations)
      let projectedSpec = KM.insert "ports" ports observedSpec
          projectedAnnotations = KM.insert "nagare.dev/spec-digest" newDigest observedAnnotations
          projectedMetadata = KM.insert "annotations" (Object projectedAnnotations) observedMetadata
          projected = case observed of
            Object root -> Object (KM.insert "metadata" (Object projectedMetadata) (KM.insert "spec" (Object projectedSpec) root))
            _ -> observed
      unless
        (desiredFieldsMatch desired projected)
        (Left "Service port transition also changes other fields; a guarded per-kind patch is required")
      patch <-
        canonicalValue
          ( toJSON
              [ object ["op" .= ("test" :: Text), "path" .= ("/metadata/uid" :: Text), "value" .= physicalIdentityText uid]
              , object ["op" .= ("test" :: Text), "path" .= ("/metadata/resourceVersion" :: Text), "value" .= revision]
              , object ["op" .= ("replace" :: Text), "path" .= ("/spec/ports" :: Text), "value" .= ports]
              , object ["op" .= ("replace" :: Text), "path" .= ("/metadata/annotations/nagare.dev~1spec-digest" :: Text), "value" .= newDigest]
              ]
          )
      pure (Just (TE.decodeUtf8 patch))
  where
    specOf (Object root) = case KM.lookup "spec" root of
      Just (Object value) -> Right value
      _ -> Left "Service lacks spec object"
    specOf _ = Left "Service is not an object"
    annotationsOf metadata = case KM.lookup "annotations" metadata of
      Just (Object value) -> Right value
      _ -> Left "Service inventory annotations are missing"

-- | A version-3 mutation allows the exact foreign entries its review recorded.
verifyLiveOwnership :: KubernetesRuntimeConfig -> ProviderAddress -> PhysicalIdentity -> Maybe ContentDigest -> Maybe FieldTakeover -> IO (Either Text (Value, Text))
verifyLiveOwnership config target uid stamp takeover = do
  live <- readLiveManagedObject config target
  pure (live >>= \observed -> (observed,) <$> confirmUpdateTarget (Just target) (maybe [] takeoverManagers takeover) uid stamp (takeoverResourceVersion <$> takeover) observed)

readLiveManagedObject :: KubernetesRuntimeConfig -> ProviderAddress -> IO (Either Text Value)
readLiveManagedObject config target = case target of
  Kubernetes _ group kind namespace name -> do
    result <- invoke config (["get", kindToken group kind, T.unpack (nameText name)] <> namespaceArgs namespace <> ["-o", "json", "--show-managed-fields"]) ""
    pure $ case result of
      Right (ExitSuccess, output, _) -> first (T.pack . show) (eitherDecodeStrict (TE.encodeUtf8 (T.pack output)))
      _ -> Left "could not read Kubernetes field ownership"
  _ -> pure (Left "Kubernetes mutation has no Kubernetes address")

-- | The one read of a Kubernetes object that observation and the readiness
-- probe issue; a status run's snapshot answers exactly these (EP-185).
objectReadArguments :: ProviderAddress -> Maybe [String]
objectReadArguments = \case
  Kubernetes _ group kind namespace name -> Just (objectRead group kind namespace name)
  _ -> Nothing

objectRead :: Text -> Name -> Maybe Name -> Name -> [String]
objectRead group kind namespace name =
  ["get", kindToken group kind, T.unpack (nameText name)]
    <> namespaceArgs namespace
    <> ["-o", "json", "--ignore-not-found"]

kindToken :: Text -> Name -> String
kindToken group kind = T.unpack (nameText kind <> if T.null group then "" else "." <> group)

namespaceArgs :: Maybe Name -> [String]
namespaceArgs = maybe [] (\namespace -> ["--namespace", T.unpack (nameText namespace)])

invoke :: KubernetesRuntimeConfig -> [String] -> String -> IO (Either Text (ExitCode, String, String))
invoke = invokeKubectl
