-- | Compile one verified scheduled backup into an independently reviewed
-- ingestion Job. The Job rereads the two fixed provider versions at apply,
-- checks the stored bytes and HMAC, and records a terminal proof. Its accepted
-- scope is the durable reference that later restore and pruning can consume.
module Nagare.Inventory.ScheduledIngest
  ( ScheduledIngestRequest (..)
  , ScheduledIngestSource (..)
  , scheduledIngestScheduleName
  , ScheduledIngestSourceProof (..)
  , scheduledIngestSourceProof
  , scheduledIngestEvidenceMatches
  , compileScheduledIngestScope
  , compileScheduledIngestScopeWithHistory
  , pendingScheduledRuns
  , compileScheduledIngestBatch
  , compileScheduledIngestBatchWithHistory
  , compileScheduledIngestBatchWithChain
  , compileScheduledIngestScopeWithChain
  , ChainBases
  , acceptedChainBases
  , chainLinkValue
  , scheduledIngestJobSourcePins
  , ingestScriptFor
  , volumeIngestScriptFor
  )
where

import Data.Aeson (Value (..), eitherDecodeStrict, object, toJSON, (.=))
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Foldable (forM_, toList)
import Data.Generics.Labels ()
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time.Format (defaultTimeLocale, formatTime)
import Nagare.Cluster.GcsJob (MinioRef (..), StoreBackend (..), storeEnv, storeHostAliases, storeImage, storeObjectUrl)
import Nagare.Database.AppDatabase.Backup (appDatabaseBackupScheduleName)
import Nagare.Dsl.Database.Render (dbPvcName)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..), ScheduledReceiptExpectation (..), scheduledReceiptExpectationFromCronJob, scheduledVolumeReceiptExpectationFromCronJob)
import Nagare.Inventory.BackupChain (ChainLink (..))
import Nagare.Inventory.BackupReceipt (scheduledAppDatabaseReceiptExpectationFromCronJob, scheduledReceiptDatabases)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Identity (checkedPhysical, requireAccepted)
import Nagare.Inventory.Kubernetes (bindKubernetesObject)
import Nagare.Inventory.ScheduledReceipt (ScheduledReceiptEvidence (..))
import Nagare.Inventory.Store (ScopeRevision (..))
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (KubernetesInput (..))
import Nagare.Resource.Policy
  ( DataPolicy (Stateless)
  , LifecyclePolicy (DeleteWhenUnreferenced)
  , RecoveryClass (VerifyBeforeRetry)
  , Sensitivity (Private)
  )
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

-- | What one scheduled run backs up. A database pins its StatefulSet as well
-- as its claim; a volume (EP-183 M3) is named by its schedule, and its only
-- source is the claim the accepted CronJob is ordered after. Verification,
-- acceptance and restore authority are otherwise identical.
data ScheduledIngestSource
  = -- | database name, observed StatefulSet incarnation
    IngestDatabase !Text !PhysicalIdentity
  | -- | the volume schedule's CronJob name
    IngestVolume !Text
  | -- | EP-202: an app database, its server, the server's accepted scope
    -- (which owns the StatefulSet and claim), and the observed StatefulSet
    -- incarnation. The schedule and signing key are the app database's own.
    IngestAppDatabase !Text !Text !ScopeDeclaration !PhysicalIdentity
  deriving stock (Eq, Show)

scheduledIngestScheduleName :: ScheduledIngestSource -> Text
scheduledIngestScheduleName = \case
  IngestDatabase database _ -> "nagare-dbbackup-" <> database
  IngestVolume schedule -> schedule
  IngestAppDatabase appDatabase _ _ _ -> appDatabaseBackupScheduleName appDatabase

data ScheduledIngestRequest = ScheduledIngestRequest
  { ingestSourceKind :: !ScheduledIngestSource
  , ingestNamespace :: !Text
  , ingestBackupId :: !Text
  , ingestSourceRevision :: !ScopeRevision
  , ingestPvcUid :: !PhysicalIdentity
  , ingestScheduleUid :: !PhysicalIdentity
  , ingestSigningUid :: !PhysicalIdentity
  , ingestEvidence :: !ScheduledReceiptEvidence
  , ingestBackend :: !StoreBackend
  , ingestSource :: !SourceLocation
  , ingestAcceptedIncarnations :: !(Map ResourceId PhysicalIdentity)
  -- ^ Accepted incarnations recorded in the head (F49); the live source must be them.
  }
  deriving stock (Eq, Show)

data ScheduledIngestSourceProof = ScheduledIngestSourceProof
  { scheduledSourceScopeName :: !Text
  , scheduledSourceGeneration :: !Integer
  , scheduledSourceDigest :: !ContentDigest
  , scheduledSourceStatefulId :: !(Maybe ResourceId)
  -- ^ 'Nothing' for a volume's run, which has no StatefulSet (EP-183 M3)
  , scheduledSourcePvcId :: !ResourceId
  , scheduledSourceScheduleId :: !ResourceId
  , scheduledSourceSigningId :: !ResourceId
  }
  deriving stock (Eq, Show)

scheduledIngestSourceProof ::
  ScopeDeclaration -> Either Text (Maybe ScheduledIngestSourceProof)
scheduledIngestSourceProof scope
  | Map.notMember "scheduled.backup.id" values = Right Nothing
  | otherwise =
      Just <$> do
        generationText <- required "scheduled.backup.source.generation"
        generation <- case reads (T.unpack generationText) of
          [(number, "")] | number > 0 -> Right number
          _ -> Left "scheduled ingestion source generation is invalid"
        ScheduledIngestSourceProof
          <$> required "scheduled.backup.source.scope"
          <*> pure generation
          <*> (required "scheduled.backup.source.revision" >>= mkContentDigest)
          <*> ( if Map.lookup "scheduled.backup.source.kind" values == Just "volume"
                  then
                    if Map.member "scheduled.backup.source.statefulset" values
                      then Left "scheduled volume ingestion names a StatefulSet"
                      else Right Nothing
                  else Just <$> (required "scheduled.backup.source.statefulset" >>= mkResourceId)
              )
          <*> (required "scheduled.backup.source.pvc" >>= mkResourceId)
          <*> (required "scheduled.backup.schedule" >>= mkResourceId)
          <*> (required "scheduled.backup.signing" >>= mkResourceId)
  where
    values = scopeOverrides scope
    required key =
      maybe
        (Left ("scheduled ingestion lacks " <> key))
        Right
        (Map.lookup key values)

-- | A current provider observation must match the exact accepted receipt pins
-- before a read-only listing may call that backup accepted.
scheduledIngestEvidenceMatches :: ScopeDeclaration -> ScheduledReceiptEvidence -> Bool
scheduledIngestEvidenceMatches scope evidence =
  Map.lookup "scheduled.backup.recovery.point" (scopeOverrides scope)
    == (T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" <$> scheduledRecoveryPoint receipt)
    && all
      (\(key, value) -> Map.lookup key (scopeOverrides scope) == Just value)
      [ ("scheduled.backup.id", physicalIdentityText (scheduledJobUid receipt))
      , ("scheduled.backup.object", scheduledObjectAddress receipt)
      , ("scheduled.backup.object.version", scheduledObjectVersion evidence)
      , ("scheduled.backup.object.length", T.pack (show (scheduledObjectLength evidence)))
      , ("scheduled.backup.object.sha256", scheduledSha256 receipt)
      , ("scheduled.backup.receipt", scheduledObjectAddress receipt <> ".receipt.json")
      , ("scheduled.backup.receipt.version", scheduledReceiptVersion evidence)
      , ("scheduled.backup.receipt.length", T.pack (show (scheduledReceiptLength evidence)))
      , ("scheduled.backup.receipt.digest", digestText (scheduledReceiptDigest evidence))
      , ("scheduled.backup.schedule.revision", digestText (scheduledScheduleRevision receipt))
      ]
    && Map.lookup "scheduled.backup.chain.full" (scopeOverrides scope) == fmap (^. #full) chained
    && Map.lookup "scheduled.backup.chain.base" (scopeOverrides scope) == (chained >>= (^. #base))
  where
    receipt = scheduledReceipt evidence
    chained = scheduledChain receipt

-- | EP-183 M2 (ADR 22 amendment): the runs one batch review may ingest. Both
-- the archive and its receipt are listed under the schedule's prefix, and no
-- accepted scope names the run. Accepted and pruned runs, and half-written
-- pairs, are never candidates; each candidate is still verified on its own
-- before it is compiled.
pendingScheduledRuns :: Map Text ScopeDeclaration -> [(Text, Bool)] -> [Text]
pendingScheduledRuns accepted recognized =
  [ run
  | run <- sort (Map.keys (Map.fromList [(selected, ()) | (selected, _) <- recognized]))
  , Map.notMember run accepted
  , (run, True) `elem` recognized
  , (run, False) `elem` recognized
  ]

-- | EP-183 M2 (ADR 22 amendment): one reviewed transaction that ingests every
-- verified run of one source. Each run compiles exactly as a single ingestion
-- does, into its own scope, Job and proof, so per-receipt verification, ADR 26
-- per-operation proof and restore authority are unchanged. The batch only
-- refuses requests that are not one source at one accepted revision, or that
-- name a run twice.
compileScheduledIngestBatch ::
  NonEmpty ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (NonEmpty (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString)))
compileScheduledIngestBatch = compileScheduledIngestBatchWithHistory []

-- | As 'compileScheduledIngestBatch', also accepting runs signed under the
-- given earlier converged revisions of the schedule (EP-207).
compileScheduledIngestBatchWithHistory ::
  [ByteString] ->
  NonEmpty ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (NonEmpty (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString)))
compileScheduledIngestBatchWithHistory history = compileScheduledIngestBatchWithChain history Map.empty

-- | The runs a chained run may name as its base (EP-288): run id to the base's
-- ingestion Job and the SHA-256 of its accepted receipt bytes.
type ChainBases = Map Text (ResourceId, ContentDigest)

-- | The accepted, unpruned runs among @scopes@ that a later run of the same
-- schedule may name as its base.
acceptedChainBases :: [ScopeDeclaration] -> ChainBases
acceptedChainBases scopes =
  Map.fromList
    [ (run, (job ^. #identity, receiptDigest))
    | scope <- scopes
    , scopeIdText (scopeId scope) `notElem` pruned
    , let fields = scopeOverrides scope
    , Just run <- [Map.lookup "scheduled.backup.id" fields]
    , Just (Right receiptDigest) <- [mkContentDigest <$> Map.lookup "scheduled.backup.receipt.digest" fields]
    , [job] <- [[member | bundle <- scopeBundles scope, Managed member <- declarations bundle]]
    ]
  where
    pruned = [name | scope <- scopes, Just name <- [Map.lookup "scheduled.prune.backup.scope" (scopeOverrides scope)]]

-- | As 'compileScheduledIngestBatchWithHistory', also accepting chained runs
-- (EP-288) whose base is among @accepted@ or in the same batch. Each chained
-- run's Job is ordered after its base's, so a base is ingested first.
compileScheduledIngestBatchWithChain ::
  [ByteString] ->
  ChainBases ->
  NonEmpty ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (NonEmpty (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString)))
compileScheduledIngestBatchWithChain history acceptedBases requests@(first' :| _) accepted native = do
  let invalid message =
        inventoryError "invalid-scheduled-ingest" message
          & #scopes
          .~ [scopeId accepted]
          & #sources
          .~ [ingestSource first']
          & (:| [])
      source request =
        ( ingestSourceKind request
        , ingestNamespace request
        , ingestSourceRevision request
        , [ingestPvcUid request, ingestScheduleUid request, ingestSigningUid request]
        , ingestBackend request
        , ingestAcceptedIncarnations request
        )
      runs = map ingestBackupId (toList requests)
  unless
    (all ((== source first') . source) requests)
    (Left (invalid "a batch ingestion mixes sources, revisions or incarnations"))
  unless
    (length (Map.keys (Map.fromList [(run, ()) | run <- runs])) == length runs)
    (Left (invalid "a batch ingestion names a run twice"))
  batchBases <-
    traverse
      ( \request -> do
          (_, job) <- first invalid (ingestOwnerAndJob request)
          pure (ingestBackupId request, (job, scheduledReceiptDigest (ingestEvidence request)))
      )
      (toList requests)
  let bases = Map.union (Map.fromList batchBases) acceptedBases
  traverse (\request -> compileScheduledIngestScopeWithChain history bases request accepted native) requests

compileScheduledIngestScope ::
  ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileScheduledIngestScope = compileScheduledIngestScopeWithHistory []

-- | One run's ingestion. @history@ is the CronJob bytes of the schedule's
-- earlier converged revisions, read from converged reviews by the caller
-- (EP-207): a run signed under one of them is a run Nagare accepted, so it is
-- verified against that revision's expectation, its key space and source
-- checks unchanged. Retention stays the current revision's.
compileScheduledIngestScopeWithHistory ::
  [ByteString] ->
  ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileScheduledIngestScopeWithHistory history = compileScheduledIngestScopeWithChain history Map.empty

-- | One run's ingestion scope id and its Job's resource id.
ingestOwnerAndJob :: ScheduledIngestRequest -> Either Text (ScopeId, ResourceId)
ingestOwnerAndJob request = do
  let namespaceName = ingestNamespace request
  owner <-
    mkScopeId
      Standalone
      ( ( case ingestSourceKind request of
            IngestDatabase database _ -> "database-scheduled-receipt-" <> namespaceName <> "-" <> database
            IngestVolume schedule -> "volume-scheduled-receipt-" <> namespaceName <> "-" <> schedule
            IngestAppDatabase appDatabase _ _ _ -> "appdb-scheduled-receipt-" <> namespaceName <> "-" <> appDatabase
        )
          <> "-"
          <> ingestBackupId request
      )
  key <- mkLogicalKey (ingestBackupId request)
  role <- mkName "job"
  pure (owner, mintResourceId owner key role)

-- | The @chain@ object exactly as a version 6 payload carries it.
chainLinkValue :: ChainLink -> Value
chainLinkValue chained =
  object
    [ "full" .= (chained ^. #full)
    , "base" .= (chained ^. #base)
    , "baseReceipt" .= fmap digestText (chained ^. #baseReceipt)
    , "state" .= fmap digestText (chained ^. #state)
    ]

-- | As 'compileScheduledIngestScopeWithHistory'. A chained run (EP-288) is
-- compiled only when its base is in @bases@ with the receipt digest the run
-- signed; its Job is ordered after the base's ingestion Job, and its scope
-- records the chain.
compileScheduledIngestScopeWithChain ::
  [ByteString] ->
  ChainBases ->
  ScheduledIngestRequest ->
  ScopeDeclaration ->
  Map ResourceId (ManagedResource, ByteString) ->
  Either
    (NonEmpty InventoryError)
    (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
compileScheduledIngestScopeWithChain history bases request accepted native = do
  let invalid message =
        inventoryError "invalid-scheduled-ingest" message
          & #scopes
          .~ [scopeId accepted]
          & #sources
          .~ [ingestSource request]
          & (:| [])
      namespaceName = ingestNamespace request
      scheduleName = scheduledIngestScheduleName (ingestSourceKind request)
      select = selectIn accepted
      selectIn scope kind name =
        [ member
        | bundle <- scopeBundles scope
        , Managed member <- declarations bundle
        , case member ^. #address of
            Kubernetes _ group nativeKind (Just nativeNamespace) nativeName ->
              group == (if kind == "CronJob" then "batch" else if kind == "StatefulSet" then "apps" else "")
                && nameText nativeKind == T.toLower kind
                && nameText nativeNamespace == namespaceName
                && nameText nativeName == name
            _ -> False
        ]
      unique kind name = case select kind name of
        [member] -> Right member
        _ -> Left (invalid ("accepted source lacks one " <> kind <> " " <> name))
      acceptedBytes member = case Map.lookup (member ^. #identity) native of
        Just (bound, bytes) | bound == member -> Right bytes
        _ -> Left (invalid "scheduled ingestion lacks matching accepted native bytes")
  cron <- unique "CronJob" scheduleName
  signing <- unique "Secret" (scheduleName <> "-signing")
  -- A database's sources are its StatefulSet and claim by name; a volume's only
  -- source is the one claim the accepted CronJob is ordered after (EP-183 M3).
  (statefulSource, pvc) <- case ingestSourceKind request of
    IngestDatabase database statefulUid -> do
      stateful <- unique "StatefulSet" database
      claim <- unique "PersistentVolumeClaim" (dbPvcName database)
      pure (Just (stateful, statefulUid), claim)
    -- EP-202: the server's StatefulSet and claim live in the server's scope.
    IngestAppDatabase _ server serverScope statefulUid -> do
      let uniqueIn kind name = case selectIn serverScope kind name of
            [member] -> Right member
            _ -> Left (invalid ("accepted server lacks one " <> kind <> " " <> name))
      stateful <- uniqueIn "StatefulSet" server
      claim <- uniqueIn "PersistentVolumeClaim" (dbPvcName server)
      pure (Just (stateful, statefulUid), claim)
    IngestVolume _ -> case [ member
                           | bundle <- scopeBundles accepted
                           , Managed member <- declarations bundle
                           , OrderedAfter (member ^. #identity) `elem` (cron ^. #dependencies)
                           , Kubernetes _ "" nativeKind (Just nativeNamespace) _ <- [member ^. #address]
                           , nameText nativeKind == "persistentvolumeclaim"
                           , nameText nativeNamespace == namespaceName
                           ] of
      [claim] -> pure (Nothing, claim)
      _ -> Left (invalid "accepted volume schedule is not ordered after exactly one claim")
  -- A receipt from an object that replaced the accepted incarnation outside
  -- Nagare must not become a recovery point (F49).
  -- ADR 27: an unrecorded source is refused too, never read as a match.
  let acceptedSource what member uid = first (\reason -> invalid ("scheduled receipt source is not the accepted database incarnation: " <> reason)) (requireAccepted what (checkedPhysical (ingestAcceptedIncarnations request) (member ^. #identity) uid))
  forM_ statefulSource $ \(stateful, statefulUid) -> acceptedSource "the StatefulSet" stateful statefulUid
  _ <- acceptedSource "the PersistentVolumeClaim" pvc (ingestPvcUid request)
  -- N5: the HMAC key that authenticates the receipt is the accepted Secret's.
  _ <- acceptedSource "the signing Secret" signing (ingestSigningUid request)
  cronBytes <- acceptedBytes cron
  forM_ statefulSource (acceptedBytes . fst)
  _ <- acceptedBytes pvc
  _ <- acceptedBytes signing
  let expectationFor bytes' = case ingestSourceKind request of
        IngestDatabase database statefulUid ->
          scheduledReceiptExpectationFromCronJob
            (ingestBackend request)
            namespaceName
            database
            statefulUid
            (ingestPvcUid request)
            bytes'
        IngestVolume schedule ->
          scheduledVolumeReceiptExpectationFromCronJob
            (ingestBackend request)
            namespaceName
            schedule
            (ingestPvcUid request)
            bytes'
        IngestAppDatabase appDatabase _ _ statefulUid ->
          scheduledAppDatabaseReceiptExpectationFromCronJob
            (ingestBackend request)
            namespaceName
            appDatabase
            statefulUid
            (ingestPvcUid request)
            bytes'
      signedRevision = scheduledScheduleRevision (scheduledReceipt (ingestEvidence request))
  current <- first invalid (expectationFor cronBytes)
  -- EP-207: the revision the run was signed under, current or converged earlier.
  (expectation, scheduleBytes) <-
    case [(found, bytes') | bytes' <- history, Right found <- [expectationFor bytes'], scheduledPolicyRevision found == signedRevision] of
      _ | scheduledPolicyRevision current == signedRevision -> Right (current, cronBytes)
      [] -> Right (current, cronBytes)
      matched@((found, bytes') : _)
        | all ((== scheduledMetadataDigest found) . scheduledMetadataDigest . fst) matched -> Right (found, bytes')
        | otherwise -> Left (invalid "scheduled receipt's schedule revision names two converged schedules with different metadata")
  runDatabases <- case ingestSourceKind request of
    IngestAppDatabase {} -> first invalid (Just <$> scheduledReceiptDatabases scheduleBytes)
    _ -> Right Nothing
  let evidence = ingestEvidence request
      receipt = scheduledReceipt evidence
      objectAddress = scheduledObjectAddress receipt
      receiptAddress = objectAddress <> ".receipt.json"
      expectedObject =
        scheduledObjectPrefix expectation
          <> ingestBackupId request
          <> "."
          <> scheduledFormat expectation
  unless
    ( objectAddress == expectedObject
        && physicalIdentityText (scheduledJobUid receipt) == ingestBackupId request
    )
    (Left (invalid "scheduled receipt identifies another run or object key"))
  unless
    ( all
        (not . T.null)
        [scheduledObjectVersion evidence, scheduledReceiptVersion evidence]
        && scheduledObjectLength evidence > 0
        && scheduledReceiptLength evidence > 0
    )
    (Left (invalid "scheduled receipt lacks exact provider versions and lengths"))
  let anchor = maybe cron fst statefulSource
  cluster <- case anchor ^. #address of
    Kubernetes clusterId _ _ _ _ -> Right clusterId
    _ -> Left (invalid "accepted scheduled source has no Kubernetes address")
  unless
    (all (sameCluster cluster) [pvc, cron, signing])
    (Left (invalid "scheduled receipt sources use different clusters"))
  (owner, jobId) <- first invalid (ingestOwnerAndJob request)
  key <- first invalid (mkLogicalKey (ingestBackupId request))
  proofRole <- first invalid (mkName "ingest")
  -- EP-288: a chained run's base must be accepted or in this review, with the
  -- exact receipt the run signed.
  baseJob <- case scheduledChain receipt >>= (\chained -> (,) <$> chained ^. #base <*> chained ^. #baseReceipt) of
    Nothing -> Right Nothing
    Just (baseRun, signed) -> case Map.lookup baseRun bases of
      Nothing -> Left (invalid ("scheduled run's base " <> baseRun <> " is neither accepted nor in this review"))
      Just (job, acceptedDigest)
        | acceptedDigest /= signed -> Left (invalid ("scheduled run's base " <> baseRun <> " has another accepted receipt than the one the run signed"))
        | otherwise -> Right (Just job)
  let proofId = mintResourceId owner key proofRole
      jobName =
        "nagare-receipt-"
          <> T.take
            40
            (digestText (contentDigest (TE.encodeUtf8 objectAddress)))
  jobValue <-
    first
      invalid
      ( renderIngestJob
          request
          expectation
          jobName
          objectAddress
          receiptAddress
          (fmap (\(stateful, statefulUid) -> (stateful ^. #identity, statefulUid)) statefulSource)
          (pvc ^. #identity, ingestPvcUid request)
          (cron ^. #identity, ingestScheduleUid request)
          (signing ^. #identity, ingestSigningUid request)
      )
  canonical <- first invalid (canonicalValue jobValue)
  (bound, bytes) <-
    first
      (:| [])
      ( bindKubernetesObject
          KubernetesInput
            { resourceId = jobId
            , ownerScope = owner
            , clusterId = cluster
            , inputObject = jobValue
            , objectDigest = contentDigest canonical
            , lifecyclePolicy = DeleteWhenUnreferenced
            , inputDataPolicy = Stateless
            , inputSensitivity = Private
            , sourceLocation = ingestSource request
            }
      )
  expectedAddress <-
    first
      invalid
      ( kubernetesAddress
          cluster
          "batch/v1"
          "Job"
          (Just namespaceName)
          jobName
      )
  unless
    (bound ^. #address == expectedAddress)
    (Left (invalid "scheduled ingestion Job has another native address"))
  let sources = maybe [] (pure . fst) statefulSource <> [pvc, cron, signing]
      member = bound {dependencies = sort (map (OrderedAfter . (^. #identity)) sources <> [OrderedAfter job | Just job <- [baseJob]])}
      proof =
        DeclaredOperation
          proofId
          (jobId :| [])
          ( sort
              [ ContentInput (contentDigest bytes)
              , ContentInput (scheduledReceiptDigest evidence)
              ]
          )
          VerifyBeforeRetry
          SnapshotData
      overrides =
        Map.fromList $
          [ ("scheduled.backup.id", ingestBackupId request)
          , ("scheduled.backup.object", objectAddress)
          , ("scheduled.backup.object.version", scheduledObjectVersion evidence)
          , ("scheduled.backup.object.length", T.pack (show (scheduledObjectLength evidence)))
          , ("scheduled.backup.object.sha256", scheduledSha256 receipt)
          , ("scheduled.backup.receipt", receiptAddress)
          , ("scheduled.backup.receipt.version", scheduledReceiptVersion evidence)
          , ("scheduled.backup.receipt.length", T.pack (show (scheduledReceiptLength evidence)))
          , ("scheduled.backup.receipt.digest", digestText (scheduledReceiptDigest evidence))
          , ("scheduled.backup.schedule.revision", digestText (scheduledScheduleRevision receipt))
          , ("scheduled.backup.schedule", resourceIdText (cron ^. #identity))
          , ("scheduled.backup.schedule.uid", physicalIdentityText (ingestScheduleUid request))
          , ("scheduled.backup.signing", resourceIdText (signing ^. #identity))
          , ("scheduled.backup.signing.uid", physicalIdentityText (ingestSigningUid request))
          , ("scheduled.backup.source.scope", scopeIdText (scopeId accepted))
          ,
            ( "scheduled.backup.source.generation"
            , T.pack
                ( show
                    ( generationNumber
                        (revisionGeneration (ingestSourceRevision request))
                    )
                )
            )
          ,
            ( "scheduled.backup.source.revision"
            , digestText
                (revisionDigest (ingestSourceRevision request))
            )
          , ("scheduled.backup.source.pvc", resourceIdText (pvc ^. #identity))
          , ("scheduled.backup.source.pvc.uid", physicalIdentityText (ingestPvcUid request))
          ]
            <> case statefulSource of
              Just (stateful, statefulUid) ->
                [ ("scheduled.backup.source.statefulset", resourceIdText (stateful ^. #identity))
                , ("scheduled.backup.source.statefulset.uid", physicalIdentityText statefulUid)
                ]
              Nothing -> [("scheduled.backup.source.kind", "volume")]
            <> [("scheduled.backup.source.kind", "app-database") | IngestAppDatabase {} <- [ingestSourceKind request]]
            -- EP-207: the databases the run holds, which a restore loads.
            <> [("scheduled.backup.databases", T.intercalate "," databases) | Just databases <- [runDatabases]]
            -- EP-288: the chain a version 6 run belongs to.
            <> concat
              [ [("scheduled.backup.chain.full", chained ^. #full)]
                  <> [("scheduled.backup.chain.base", baseRun) | Just baseRun <- [chained ^. #base]]
                  <> [("scheduled.backup.chain.base.receipt.digest", digestText signed) | Just signed <- [chained ^. #baseReceipt]]
              | Just chained <- [scheduledChain receipt]
              ]
  base <- mkScopeDeclaration owner [ResourceBundle [Managed member] [] [] [] [proof] []]
  let recoveryOverrides =
        maybe
          Map.empty
          (Map.singleton "scheduled.backup.recovery.point" . T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ")
          (scheduledRecoveryPoint receipt)
      scope = withScopeOverrides (Map.union recoveryOverrides overrides) (withScopeConfigDigest (contentDigest canonical) base)
  pure (scope, Map.singleton jobId (member, bytes))

sameCluster :: ResourceId -> ManagedResource -> Bool
sameCluster cluster member = case member ^. #address of
  Kubernetes clusterId _ _ _ _ -> clusterId == cluster
  _ -> False

renderIngestJob ::
  ScheduledIngestRequest ->
  ScheduledReceiptExpectation ->
  Text ->
  Text ->
  Text ->
  Maybe (ResourceId, PhysicalIdentity) ->
  (ResourceId, PhysicalIdentity) ->
  (ResourceId, PhysicalIdentity) ->
  (ResourceId, PhysicalIdentity) ->
  Either Text Value
renderIngestJob
  request
  expectation
  jobName
  objectAddress
  receiptAddress
  statefulPin
  pvcPin
  schedulePin
  signingPin = do
    let backend = ingestBackend request
        evidence = ingestEvidence request
        receipt = scheduledReceipt evidence
        prefix = storeObjectUrl backend ""
    chainBytes <- traverse (canonicalValue . chainLinkValue) (scheduledChain receipt)
    objectKey <-
      maybe
        (Left "scheduled backup is outside the accepted bucket")
        Right
        (T.stripPrefix prefix objectAddress)
    receiptKey <-
      maybe
        (Left "scheduled receipt is outside the accepted bucket")
        Right
        (T.stripPrefix prefix receiptAddress)
    case backend of
      GcsBackend {} ->
        unless
          ( all
              (\value -> not (T.null value) && T.all (\c -> c >= '0' && c <= '9') value && T.any (/= '0') value)
              [scheduledObjectVersion evidence, scheduledReceiptVersion evidence]
          )
          (Left "scheduled GCS receipt requires exact decimal generations")
      _ -> pure ()
    let plain :: Text -> Text -> Value
        plain name value = object ["name" .= name, "value" .= value]
        signingEnv =
          object
            [ "name" .= ("BACKUP_SIGNING_KEY" :: Text)
            , "valueFrom"
                .= object
                  [ "secretKeyRef"
                      .= object
                        [ "name" .= (scheduledIngestScheduleName (ingestSourceKind request) <> "-signing")
                        , "key" .= ("HMAC_KEY" :: Text)
                        ]
                  ]
            ]
        backendEnv = case backend of
          MinioBackend ref -> [plain "S3_ENDPOINT" (endpoint ref), plain "BUCKET" (bucket ref)]
          GcsBackend _ bucketName -> [plain "BUCKET" bucketName]
        env =
          storeEnv backend
            <> backendEnv
            <> [ plain "OBJECT_KEY" objectKey
               , plain "RECEIPT_KEY" receiptKey
               , plain "OBJECT_VERSION" (scheduledObjectVersion evidence)
               , plain "RECEIPT_VERSION" (scheduledReceiptVersion evidence)
               , plain "OBJECT_SHA256" (scheduledSha256 receipt)
               , plain "RECEIPT_SHA256" (digestText (scheduledReceiptDigest evidence))
               , plain "OBJECT_LENGTH" (T.pack (show (scheduledObjectLength evidence)))
               , plain "RECEIPT_LENGTH" (T.pack (show (scheduledReceiptLength evidence)))
               , plain "OBJECT_ADDRESS" objectAddress
               , plain "BACKUP_RUN_ID" (ingestBackupId request)
               ]
            <> [plain "STATEFUL_UID" (physicalIdentityText uid) | Just (_, uid) <- [statefulPin]]
            <> [ plain "PVC_UID" (physicalIdentityText (ingestPvcUid request))
               , plain "METADATA_SHA256" (digestText (scheduledMetadataDigest expectation))
               , plain "SCHEDULE_REVISION" (digestText (scheduledScheduleRevision receipt))
               , plain "RECOVERY_POINT" (maybe "" (T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ") (scheduledRecoveryPoint receipt))
               , signingEnv
               ]
            <> [plain "CHAIN" (TE.decodeUtf8 chain) | Just chain <- [chainBytes]]
        -- A database's Job pins its StatefulSet; a volume's Job says it has
        -- none, so the executor requires exactly three pins (EP-183 M3).
        statefulAnnotations = case statefulPin of
          Just (resource, uid) ->
            [ "nagare.dev/scheduled-receipt-source-statefulset" .= resourceIdText resource
            , "nagare.dev/scheduled-receipt-source-statefulset-uid" .= physicalIdentityText uid
            ]
          Nothing -> ["nagare.dev/scheduled-receipt-source-kind" .= ("volume" :: Text)]
        annotation =
          object $
            [ "nagare.dev/scheduled-receipt-id" .= ingestBackupId request
            ]
              <> statefulAnnotations
              <> [ "nagare.dev/scheduled-receipt-source-pvc"
                     .= resourceIdText
                       (fst pvcPin)
                 , "nagare.dev/scheduled-receipt-source-pvc-uid"
                     .= physicalIdentityText
                       (snd pvcPin)
                 , "nagare.dev/scheduled-receipt-schedule"
                     .= resourceIdText
                       (fst schedulePin)
                 , "nagare.dev/scheduled-receipt-schedule-uid"
                     .= physicalIdentityText
                       (snd schedulePin)
                 , "nagare.dev/scheduled-receipt-signing"
                     .= resourceIdText
                       (fst signingPin)
                 , "nagare.dev/scheduled-receipt-signing-uid"
                     .= physicalIdentityText
                       (snd signingPin)
                 ]
        container =
          object
            [ "name" .= ("verify" :: Text)
            , "image" .= storeImage (ingestBackend request)
            , "command" .= toJSON (["/bin/sh", "-c"] :: [Text])
            , "args"
                .= toJSON
                  [ maybe volumeIngestScriptFor (const ingestScriptFor) statefulPin backend
                  ]
            , "env" .= toJSON env
            , "volumeMounts"
                .= toJSON
                  [ object
                      ["name" .= ("scratch" :: Text), "mountPath" .= ("/work" :: Text)]
                  ]
            ]
    pure
      ( object
          [ "apiVersion" .= ("batch/v1" :: Text)
          , "kind" .= ("Job" :: Text)
          , "metadata"
              .= object
                [ "name" .= jobName
                , "namespace" .= ingestNamespace request
                , "annotations" .= annotation
                ]
          , "spec"
              .= object
                [ "backoffLimit" .= (0 :: Int)
                , "template"
                    .= object
                      [ "spec"
                          .= object
                            [ "restartPolicy" .= ("Never" :: Text)
                            , "hostAliases" .= storeHostAliases backend
                            , "containers" .= toJSON [container]
                            , "volumes"
                                .= toJSON
                                  [ object
                                      ["name" .= ("scratch" :: Text), "emptyDir" .= object []]
                                  ]
                            ]
                      ]
                ]
          ]
      )

ingestScriptFor :: StoreBackend -> Text
ingestScriptFor = ingestScriptWith "assert payload[\"source\"]=={\"statefulSetUid\":e[\"STATEFUL_UID\"],\"pvcUid\":e[\"PVC_UID\"]}"

-- | A volume run's receipt names exactly its claim (EP-183 M3); every other
-- check is the database script's.
volumeIngestScriptFor :: StoreBackend -> Text
volumeIngestScriptFor = ingestScriptWith "assert payload[\"source\"]=={\"pvcUid\":e[\"PVC_UID\"]}"

ingestScriptWith :: Text -> StoreBackend -> Text
ingestScriptWith sourceCheck backend = T.intercalate "\n" (["set -eu"] <> downloads <> verification)
  where
    downloads = case backend of
      MinioBackend {} -> minioDownloads
      GcsBackend {} -> gcsDownloads
    minioDownloads =
      [ "aws s3api get-object --bucket \"$BUCKET\" --key \"$RECEIPT_KEY\" --version-id \"$RECEIPT_VERSION\" --endpoint-url \"$S3_ENDPOINT\" /work/receipt > /work/receipt-response.json"
      , "aws s3api get-object --bucket \"$BUCKET\" --key \"$OBJECT_KEY\" --version-id \"$OBJECT_VERSION\" --endpoint-url \"$S3_ENDPOINT\" /work/object > /work/object-response.json"
      ]
    gcsDownloads =
      [ "python3 -c 'import json,os,subprocess"
      , "e=os.environ"
      , "for label in [\"RECEIPT\",\"OBJECT\"]:"
      , " address=\"gs://\"+e[\"BUCKET\"]+\"/\"+e[label+\"_KEY\"]"
      , " version=e[label+\"_VERSION\"]"
      , " selected=address+\"#\"+version"
      , " meta=json.loads(subprocess.check_output([\"gcloud\",\"storage\",\"objects\",\"describe\",selected,\"--format=json\"]))"
      , " assert meta[\"bucket\"]==e[\"BUCKET\"] and meta[\"name\"]==e[label+\"_KEY\"] and str(meta[\"generation\"])==version"
      , " assert int(meta[\"size\"])==int(e[label+\"_LENGTH\"])"
      , " subprocess.check_call([\"gcloud\",\"storage\",\"cp\",\"--do-not-decompress\",selected,\"/work/\"+label.lower()])"
      , " json.dump({\"VersionId\":version},open(\"/work/\"+label.lower()+\"-response.json\",\"w\"))'"
      ]
    verification =
      [ "python3 -c 'import hashlib,hmac,json,os,sys"
      , "e=os.environ"
      , "def digest(path):"
      , " h=hashlib.sha256()"
      , " with open(path,\"rb\") as f:"
      , "  for chunk in iter(lambda:f.read(1048576),b\"\"): h.update(chunk)"
      , " return h.hexdigest()"
      , "r=open(\"/work/receipt\",\"rb\").read()"
      , "assert len(r)==int(e[\"RECEIPT_LENGTH\"]) and hashlib.sha256(r).hexdigest()==e[\"RECEIPT_SHA256\"]"
      , "assert os.path.getsize(\"/work/object\")==int(e[\"OBJECT_LENGTH\"]) and digest(\"/work/object\")==e[\"OBJECT_SHA256\"]"
      , "assert json.load(open(\"/work/receipt-response.json\")).get(\"VersionId\")==e[\"RECEIPT_VERSION\"]"
      , "assert json.load(open(\"/work/object-response.json\")).get(\"VersionId\")==e[\"OBJECT_VERSION\"]"
      , "envelope=json.loads(r)"
      , "assert envelope.get(\"version\") in [4,5,6]"
      , "payload=envelope[\"payload\"]"
      , "assert (envelope[\"version\"]==4 and not e.get(\"RECOVERY_POINT\",\"\")) or (envelope[\"version\"] in [5,6] and payload[\"recoveryPoint\"]==e[\"RECOVERY_POINT\"])"
      , "assert (envelope[\"version\"]!=6 and not e.get(\"CHAIN\",\"\")) or (envelope[\"version\"]==6 and json.dumps(payload[\"chain\"],sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False)==e[\"CHAIN\"])"
      , "canonical=json.dumps(payload,sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False).encode(\"utf-8\")"
      , "signature=hmac.new(bytes.fromhex(e[\"BACKUP_SIGNING_KEY\"]),canonical,hashlib.sha256).hexdigest()"
      , "assert hmac.compare_digest(signature,envelope[\"hmacSha256\"])"
      , "assert payload[\"jobUid\"]==e[\"BACKUP_RUN_ID\"] and payload[\"object\"]==e[\"OBJECT_ADDRESS\"]"
      , "assert payload[\"sha256\"]==e[\"OBJECT_SHA256\"]"
      , sourceCheck
      , "metadata=json.dumps(payload[\"backup\"],sort_keys=True,separators=(\",\",\":\"),ensure_ascii=False).encode(\"utf-8\")"
      , "assert hashlib.sha256(metadata).hexdigest()==e[\"METADATA_SHA256\"]"
      , "assert payload[\"backup\"][\"scheduleRevision\"]==e[\"SCHEDULE_REVISION\"]"
      , "json.dump({\"objectVersion\":e[\"OBJECT_VERSION\"],\"receiptVersion\":e[\"RECEIPT_VERSION\"],\"sha256\":e[\"OBJECT_SHA256\"]},open(\"/dev/termination-log\",\"w\"),sort_keys=True)'"
      ]

-- | The executor must observe these exact source incarnations before
-- submitting or resuming a reviewed ingestion Job: four for a database, and
-- three for a volume's run, whose Job declares it has no StatefulSet.
scheduledIngestJobSourcePins ::
  ByteString -> Either Text (Maybe [(ResourceId, PhysicalIdentity)])
scheduledIngestJobSourcePins bytes = do
  value <- first T.pack (eitherDecodeStrict bytes)
  case value of
    Object root
      | KM.lookup "kind" root == Just (String "Job")
      , Just (Object metadata) <- KM.lookup "metadata" root
      , Just (Object annotations) <- KM.lookup "annotations" metadata
      , Just (String _) <- KM.lookup "nagare.dev/scheduled-receipt-id" annotations -> do
          let pin label = do
                resource <- case KM.lookup (K.fromText ("nagare.dev/scheduled-receipt-" <> label)) annotations of
                  Just (String field) -> mkResourceId field
                  _ -> Left ("scheduled ingestion lacks " <> label <> " resource pin")
                uid <- case KM.lookup (K.fromText ("nagare.dev/scheduled-receipt-" <> label <> "-uid")) annotations of
                  Just (String field) -> mkPhysicalIdentity field
                  _ -> Left ("scheduled ingestion lacks " <> label <> " UID pin")
                pure (resource, uid)
          labels <- case KM.lookup "nagare.dev/scheduled-receipt-source-kind" annotations of
            Nothing -> Right ["source-statefulset", "source-pvc", "schedule", "signing"]
            Just (String "volume")
              | not (KM.member "nagare.dev/scheduled-receipt-source-statefulset" annotations)
              , not (KM.member "nagare.dev/scheduled-receipt-source-statefulset-uid" annotations) ->
                  Right ["source-pvc", "schedule", "signing"]
            _ -> Left "scheduled ingestion has an invalid source kind"
          Just <$> traverse pin labels
    _ -> Right Nothing
