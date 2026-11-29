-- | Production subprocess boundary for digest-addressed artifact publication.
--
-- The transport receives one canonical JSON document on stdin and emits one
-- canonical observation document on stdout. It cannot choose resource
-- identity, destination, or expected content independently of the reviewed
-- native plan.
module Nagare.Inventory.Adapters.ArtifactRuntime
  ( ArtifactRuntimeConfig (..)
  , mkArtifactRuntimeOps
  , observeKubeconfigProjectionAt
  )
where

import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (IOException, try)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.Artifact
import Nagare.Inventory.Artifact
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.Process (CreateProcess (env), proc, readCreateProcessWithExitCode)

data ArtifactRuntimeConfig = ArtifactRuntimeConfig
  { runtimeArtifactExecutable :: !FilePath
  , runtimeArtifactEnvironment :: ![(String, String)]
  , runtimeArtifactSpecs :: !(Map ResourceId ArtifactExecutionSpec)
  }
  deriving stock (Eq, Show)

data TransportRequest = TransportRequest
  { requestVersion :: !Int
  , requestResource :: !ResourceId
  , requestKind :: !ArtifactKind
  , requestDestination :: !Text
  , requestExpectedDigest :: !ContentDigest
  , requestSpecDigest :: !ContentDigest
  , requestArchive :: !(Maybe FilePath)
  , requestPlan :: !(Maybe ArtifactMutationPlan)
  }
  deriving stock (Eq, Show, Generic)

data TransportObservation
  = TransportMissing !ContentDigest
  | TransportPresent !PhysicalIdentity !ContentDigest
  | TransportOwnershipMismatch !PhysicalIdentity !Text
  deriving stock (Eq, Show, Generic)

mkArtifactRuntimeOps :: ArtifactRuntimeConfig -> ArtifactAdapterOps
mkArtifactRuntimeOps config =
  ArtifactAdapterOps
    { artifactObserveResources = observeResources config
    , artifactPrepareMutation = prepareMutation config
    , artifactInspectRemote = inspectRemote config
    , artifactPublish = publishArtifact config
    }

-- | Observe an explicitly materialized workstation projection without
-- relocating the immutable specification used by prepare/preflight/effect.
observeKubeconfigProjectionAt :: FilePath -> ArtifactExecutionSpec -> IO (Either Text ResourceObservation)
observeKubeconfigProjectionAt destination spec
  | executionArtifactKind spec /= KubeconfigArtifact = pure (Left "projection is not an accepted kubeconfig")
  | otherwise = do
      -- F127: an operator-linked kubeconfig is read through its link.
      observed <- try (BS.readFile destination)
      pure $ case observed of
        Left (_ :: IOException) -> Left "accepted current-root kubeconfig is unavailable; run nagarectl kubeconfig recover"
        Right bytes
          | contentDigest bytes /= executionArtifactContentDigest spec ->
              Left "current-root kubeconfig differs from the accepted content digest"
          | otherwise -> ObservedPresent <$> mkPhysicalIdentity ("kubeconfig://" <> T.pack destination)

-- | At most this many artifact transports observe at once (EP-272), as
-- 'Nagare.Inventory.Store.readImmutableObjectsEach' bounds its reads (EP-218).
artifactObserveWidth :: Int
artifactObserveWidth = 8

-- | Observe every resource through at most 'artifactObserveWidth' concurrent
-- @observe-batch@ transports, each over a contiguous run of the requests, so
-- each process runs the project guard and the registry login once (EP-272).
-- A resource without a specification fails first, in input order; otherwise
-- the first failing batch, in input order, names its first failing member.
observeResources :: ArtifactRuntimeConfig -> [ResourceId] -> IO (Either Text ObservationSet)
observeResources config resources = case traverse withSpec resources of
  Left err -> pure (Left err)
  Right [] -> pure (observationSet [])
  Right members -> do
    batches <- mapConcurrently observeBatch (contiguousChunks artifactObserveWidth members)
    pure (sequence batches >>= observationSet . concat)
  where
    withSpec resource = case Map.lookup resource (runtimeArtifactSpecs config) of
      Nothing -> Left ("artifact resource is absent from the execution specification: " <> resourceIdText resource)
      Just spec -> Right (resource, spec)
    observeBatch batch = do
      result <- runTransportBatch config [requestFor resource spec Nothing | (resource, spec) <- batch]
      pure (zipWith (\(resource, _) observation -> (resource, toResourceObservation observation)) batch <$> result)

-- | Split a list into at most @width@ contiguous runs of near-equal length,
-- the longer runs first.
contiguousChunks :: Int -> [a] -> [[a]]
contiguousChunks width values = go 0 values
  where
    count = max 1 (min width (length values))
    (base, extra) = length values `divMod` count
    go index remaining
      | index >= count = []
      | otherwise =
          let (chunk, after) = splitAt (base + fromEnum (index < extra)) remaining
           in chunk : go (index + 1) after

prepareMutation :: ArtifactRuntimeConfig -> PlannedOperation -> IO (Either Text ArtifactMutationPlan)
prepareMutation config operation = pure $ do
  resource <- soleResource operation
  spec <- maybe (Left ("artifact operation names an unknown resource: " <> resourceIdText resource)) Right (Map.lookup resource (runtimeArtifactSpecs config))
  unless
    (plannedAction operation `elem` [CreateResource, UpdateResource, RunDeclaredOperation, VerifyResource])
    (Left "artifact runtime only executes reviewed creation, update, publication, or verification operations")
  pure
    ArtifactMutationPlan
      { artifactPlanVersion = 1
      , artifactPlanOperation = plannedOperationId operation
      , artifactPlanInputDigest = plannedInputDigest operation
      , artifactPlanResource = resource
      , artifactPlanKind = executionArtifactKind spec
      , artifactPlanDestination = executionArtifactDestination spec
      , artifactPlanExpectedDigest = executionArtifactContentDigest spec
      , artifactPlanSourceDigest = executionArtifactSpecDigest spec
      , artifactPlanConfigurationDigest = Nothing
      }

inspectRemote :: ArtifactRuntimeConfig -> ArtifactMutationPlan -> IO ArtifactObservation
inspectRemote config plan = case Map.lookup (artifactPlanResource plan) (runtimeArtifactSpecs config) of
  Nothing -> pure (ArtifactObservationUnavailable "artifact resource is absent from the execution specification")
  Just spec -> do
    result <- runTransport config "observe" (requestFor (artifactPlanResource plan) spec (Just plan))
    pure $ case result of
      Left err -> ArtifactObservationUnavailable err
      Right observation -> toArtifactObservation observation

publishArtifact :: ArtifactRuntimeConfig -> ArtifactMutationPlan -> IO AdapterExecution
publishArtifact config plan = case Map.lookup (artifactPlanResource plan) (runtimeArtifactSpecs config) of
  Nothing -> pure (AdapterEffectFailed (KnownNoEffect "artifact resource is absent from the execution specification"))
  Just spec -> do
    result <- runTransportClassified config "publish" (requestFor (artifactPlanResource plan) spec (Just plan))
    pure $ case result of
      Left (TransportRefused err) -> AdapterEffectFailed (KnownNoEffect err)
      Left (TransportUnknown err) -> AdapterEffectAmbiguous err
      Right (TransportPresent physical digest)
        | digest == artifactPlanExpectedDigest plan
        , physicalIdentityText physical == expectedPhysical spec ->
            AdapterEffectCompleted
        | otherwise -> AdapterEffectAmbiguous "artifact transport returned an identity or digest outside the reviewed plan"
      Right TransportMissing {} -> AdapterEffectAmbiguous "artifact transport returned success but the publication is absent"
      Right TransportOwnershipMismatch {} -> AdapterEffectAmbiguous "artifact transport returned success with an ownership mismatch"

requestFor :: ResourceId -> ArtifactExecutionSpec -> Maybe ArtifactMutationPlan -> TransportRequest
requestFor resource spec plan =
  TransportRequest
    { requestVersion = if executionArtifactKind spec == BuildJobArtifact then 2 else 1
    , requestResource = resource
    , requestKind = executionArtifactKind spec
    , requestDestination = executionArtifactDestination spec
    , requestExpectedDigest = executionArtifactContentDigest spec
    , requestSpecDigest = executionArtifactSpecDigest spec
    , requestArchive = executionArtifactArchive spec
    , requestPlan = plan
    }

-- | How a transport run failed. Exit 3 is the transport's statement that it
-- stopped before any registry mutation (a release image the cache lacks, or a
-- layout that is not the reviewed digest); anything else may have had an effect.
data TransportFailure
  = TransportRefused !Text
  | TransportUnknown !Text

transportRefusedExit :: Int
transportRefusedExit = 3

runTransport :: ArtifactRuntimeConfig -> String -> TransportRequest -> IO (Either Text TransportObservation)
runTransport config action request =
  first renderTransportFailure <$> runTransportClassified config action request

runTransportClassified :: ArtifactRuntimeConfig -> String -> TransportRequest -> IO (Either TransportFailure TransportObservation)
runTransportClassified config action request = do
  result <- runTransportProcess config action (toJSON request)
  pure (result >>= decodeTransportOutput)

-- | One @observe-batch@ run: a JSON array of requests in, the same number of
-- observations out, in the same order.
runTransportBatch :: ArtifactRuntimeConfig -> [TransportRequest] -> IO (Either Text [TransportObservation])
runTransportBatch config requests = do
  result <- runTransportProcess config "observe-batch" (toJSON requests)
  pure $ case first renderTransportFailure (result >>= decodeTransportOutput) of
    Left err -> Left err
    Right observations
      | length observations /= length requests ->
          Left ("artifact transport returned " <> T.pack (show (length observations)) <> " observations for " <> T.pack (show (length requests)) <> " requests")
      | otherwise -> Right observations

renderTransportFailure :: TransportFailure -> Text
renderTransportFailure = \case
  TransportRefused err -> err
  TransportUnknown err -> err

decodeTransportOutput :: (FromJSON a) => String -> Either TransportFailure a
decodeTransportOutput output =
  first (TransportUnknown . ("invalid artifact transport response: " <>) . T.pack) (eitherDecodeStrict (TE.encodeUtf8 (T.strip (T.pack output))))

-- | Run the transport with one canonical document on stdin and return its
-- stdout on success.
runTransportProcess :: ArtifactRuntimeConfig -> String -> Value -> IO (Either TransportFailure String)
runTransportProcess config action document = do
  environment <- getEnvironment
  let marker = ("NAGARE_INVENTORY_ADAPTER_CHILD", "artifact")
      additions = filter ((/= fst marker) . fst) (runtimeArtifactEnvironment config)
      names = map fst (marker : additions)
      childEnvironment = marker : additions <> filter ((`notElem` names) . fst) environment
      -- Through bash on PATH, not the script's #!/usr/bin/env line: a hosted
      -- deployer's image has no /usr/bin/env (EP-248).
      command = (proc "bash" [runtimeArtifactExecutable config, action]) {env = Just childEnvironment}
  case canonicalValue document of
    Left err -> pure (Left (TransportUnknown err))
    Right bytes -> do
      result <- try (readCreateProcessWithExitCode command (T.unpack (TE.decodeUtf8 bytes)))
      pure $ case result of
        Left (err :: IOException) -> Left (TransportUnknown ("could not run artifact transport: " <> T.pack (show err)))
        Right (ExitFailure code, output, errors)
          | code == transportRefusedExit -> Left (TransportRefused (T.strip (T.pack errors)))
          | otherwise -> Left (TransportUnknown ("artifact transport exited " <> T.pack (show code) <> ": " <> T.strip (T.pack (errors <> "\n" <> output))))
        Right (ExitSuccess, output, _) -> Right output

toResourceObservation :: TransportObservation -> ResourceObservation
toResourceObservation = \case
  TransportMissing proof -> ConfirmedAbsent proof
  TransportPresent physical _ -> ObservedPresent physical
  TransportOwnershipMismatch _ reason -> ObservationUnavailable (artifactOwnershipCode <> reason)

toArtifactObservation :: TransportObservation -> ArtifactObservation
toArtifactObservation = \case
  TransportMissing proof -> ArtifactMissing proof
  TransportPresent physical digest -> ArtifactPresent physical digest
  TransportOwnershipMismatch physical reason -> ArtifactOwnershipMismatch physical reason

expectedPhysical :: ArtifactExecutionSpec -> Text
expectedPhysical spec = case executionArtifactKind spec of
  GcsImageObjectArtifact -> "gcs://" <> fromMaybe (executionArtifactDestination spec) (T.stripPrefix "gs://" (executionArtifactDestination spec))
  kind -> physicalPrefix kind <> executionArtifactDestination spec
  where
    physicalPrefix = \case
      OciImageArtifact -> "oci://"
      OciImageReferenceArtifact -> "oci://"
      GcsImageObjectArtifact -> "gcs://"
      GceImageArtifact -> "gce://"
      KubeconfigArtifact -> "kubeconfig://"
      BuildJobArtifact -> "build-job://"
      LocalRegistryArtifact -> "k3d-registry://"
      LocalClusterArtifact -> "k3d-cluster://"
      TemporaryBuilderArtifact -> "builder://"
      ReleasePayloadArtifact -> "release://"
      ControlMetadataArtifact -> "control://"

instance ToJSON TransportRequest where
  toJSON request =
    object
      [ "version" .= requestVersion request
      , "resource" .= requestResource request
      , "kind" .= requestKind request
      , "destination" .= requestDestination request
      , "expectedDigest" .= requestExpectedDigest request
      , "specDigest" .= requestSpecDigest request
      , "archive" .= requestArchive request
      , "plan" .= requestPlan request
      ]

instance FromJSON TransportObservation where
  parseJSON = genericParseJSON defaultOptions
