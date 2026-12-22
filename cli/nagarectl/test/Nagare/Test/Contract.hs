{-# LANGUAGE DataKinds #-}

-- | The public document contract (EP-192): the golden samples in
-- @docs/api/samples@, schema conformance, and the problem catalog. The
-- OpenAPI artifact's own test is in nagare-api-server-test, beside its
-- generator.
module Nagare.Test.Contract
  ( contractTests
  )
where

import Control.Exception (try)
import Data.Aeson (FromJSON, ToJSON, Value (..), eitherDecode, eitherDecodeStrict, toJSON)
import Data.Aeson qualified as Aeson
import Data.Aeson.Encode.Pretty (Config (..), Indent (..), defConfig, encodePretty')
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (nub, sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.OpenApi (ToSchema)
import Data.OpenApi.Schema.Validation (validateToJSON)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Nagare.Contract.Delegation
import Nagare.Contract.Delivery qualified as DeliveryDocs
import Nagare.Contract.Events qualified as Events
import Nagare.Contract.Problem
import Nagare.Contract.Project
import Nagare.Contract.Recorded (imageReferenceList)
import Nagare.Contract.Rendered (RenderedConfiguration)
import Nagare.Contract.Schema (ContractVersion (..), DocumentName (..), Nullable (..), fromNullable)
import Nagare.Contract.Sink (clearContractSink, markExecuting, refuseWith, setContractSinkTo, transactionExitCode, transactionOutcome)
import Nagare.Contract.V1
import Nagare.Contract.Versions
import Nagare.Dsl.Config (encodeStaticSite)
import Nagare.Dsl.Load qualified as Load
import Nagare.Dsl.Prelude
import Nagare.Dsl.Static.Types (StaticBuild (NoBuild), mkFilePathText, mkSiteName)
import Nagare.Events.Delivery.Inspect (deliveryCursor, deliveryDocument, subscriptionDocument)
import Nagare.Events.Delivery.Store qualified as DeliveryStore
import Nagare.Events.Delivery.Transport qualified as DeliveryTransport
import Nagare.Events.Envelope (envelopeFor, mkEventId)
import Nagare.Events.Query (lifecycleEvent)
import Nagare.Events.Source (AppDeployment (..), DeploymentAction (..), DeploymentSubject (..), EventCandidate (..), EventKind (AppDeployed), EventPayload (..), Evidence (..), ResourceRef (..), mkSourceKey)
import Nagare.Events.Subscription qualified as Subscription
import Nagare.Inventory.Adapter (ReviewBarrier (..))
import Nagare.Inventory.Artifact
  ( ArtifactDeclarationBundle (..)
  , ArtifactKind (..)
  , ArtifactOwnership (..)
  , ArtifactResourceSpec (..)
  , ConsumerCoverage (..)
  , compileArtifactScope
  )
import Nagare.Inventory.Command (applyInventoryWithFactory, renderTransactionResult)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Execute (TransactionResult (..))
import Nagare.Inventory.Journal (FailureClass (..), mkOperationId, mkTransactionId, transactionIdText)
import Nagare.Inventory.Site (recordReviewedSiteInputs)
import Nagare.Inventory.Site.Recorded qualified as Recorded
import Nagare.Inventory.Store (HeadManifest (..), ScopeRevision (..))
import Nagare.Platform.Versions
import Nagare.Resource.Inventory (ScopeDeclaration, mkScopeDeclaration, withScopeConfigDigest, withScopeOverrides)
import Nagare.Resource.Policy (DataPolicy (..), LifecyclePolicy (..), Sensitivity (..))
import Nagare.Resource.Types hiding (ScopeKind (..))
import Nagare.Resource.Types qualified as Types
import Nagare.Target (ActiveTarget (..), mkContextName)
import Nagare.Test.ContractCommands (contractCommandTests)
import Nagare.Test.EventData (eventDataTests, eventTypesSample)
import Nagare.Test.Support.Profiles (initProfile)
import Nagare.Test.Support.Site (baseSite)
import Nagare.Version (BuildVersion (..))
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.Golden (goldenVsString)
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure, testCase, (@?=))

-- | The repository root, relative to @cli/nagarectl@ (the Nix build
-- substitutes its copy of the published artifacts).
repositoryRoot :: FilePath
repositoryRoot = "../.."

contractTests :: TestTree
contractTests =
  testGroup
    "Contract"
    [ testGroup "samples" (concatMap sampleTests samples)
    , contractCommandTests
    , eventDataTests
    , testCase "a base problem has exactly the RFC 9457 members and the two extensions" $ do
        let base = problemFor unknownScope "application:nope is not accepted"
        objectKeys (toJSON base) @?= sort ["type", "title", "status", "detail", "code", "retryable"]
        let gateway = base {gatewayError = Just "unauthenticated", login = Just "https://auth.example/login"}
        objectKeys (toJSON gateway) @?= sort ["type", "title", "status", "detail", "code", "retryable", "error", "login"]
        eitherDecode (encodeSample gateway) @?= Right gateway
        validateToJSON gateway @?= []
    , testCase "every catalog code has one status and one title" $ do
        let codes = map (^. #code) problemCatalog
        assertEqual "duplicate problem codes" (nub codes) codes
        for_ problemCatalog $ \spec ->
          assertBool (Text.unpack (spec ^. #code) <> " has no status title") (not (Text.null (spec ^. #title)))
        for_ problemCatalog $ \spec ->
          lookup (spec ^. #status) statusTitles @?= Just (spec ^. #title)
    , testCase "every transaction result has its outcome document and exit code" $ do
        let transaction = ok (mkTransactionId ("tx-" <> Text.replicate 64 "a"))
            operationValue = ok (mkOperationId "op-1")
            cases =
              [ (Converged transaction, OutcomeConverged, ExitSuccess)
              , (PausedAtBarrier transaction (ReviewBarrier operationValue "operator decision" :| []), OutcomePaused, ExitFailure 3)
              , (StoppedFailed transaction operationValue (PartialOrUnknown "rollout stalled"), OutcomeStopped, ExitFailure 4)
              , (StoppedAmbiguous transaction operationValue "the timer reverted the host", OutcomeAmbiguous, ExitFailure 5)
              , (Closed transaction, OutcomeClosed, ExitFailure 6)
              ]
        for_ cases $ \(result, expected, code) -> do
          let document = transactionOutcome result
          (document ^. #outcome, transactionExitCode result) @?= (expected, code)
          validateToJSON document @?= []
        (transactionOutcome (StoppedAmbiguous transaction operationValue "the timer reverted the host") ^. #detail) @?= Nullable (Just "the timer reverted the host")
        renderTransactionResult (StoppedAmbiguous transaction operationValue "the timer reverted the host")
          @?= "ambiguous " <> transactionIdText transaction <> " at op-1: the timer reverted the host"
    , testCase "under the sink a refusal is refused before admission and interrupted after it" $ do
        printed <- newIORef []
        setContractSinkTo (\line -> modifyIORef' printed (line :))
        before <- try (refuseWith "unused" wrongContext "the review targets another project")
        markExecuting "tx-running"
        after <- try (refuseWith "unused" unclassified "the provider connection dropped")
        clearContractSink
        (before :: Either ExitCode ()) @?= Left (ExitFailure 2)
        (after :: Either ExitCode ()) @?= Left (ExitFailure 7)
        documents <- traverse (either (\failure -> assertFailure failure >> fail "json") pure . eitherDecode) . reverse =<< readIORef printed
        map (\document -> (document ^. #outcome, document ^. #transaction, fmap (^. #code) (fromNullable (document ^. #problem)))) (documents :: [TransactionOutcome])
          @?= [(OutcomeRefused, Nullable Nothing, Just "wrong_context"), (OutcomeInterrupted, Nullable (Just "tx-running"), Nothing)]
    , testCase "inventory apply without --yes is a refused outcome with exit 2" $ do
        printed <- newIORef []
        setContractSinkTo (\line -> modifyIORef' printed (line :))
        let target = ActiveTarget (ok (mkContextName "contract-fixture")) initProfile
        refused <- try (applyInventoryWithFactory (\_ _ -> fail "no registry") target "/nonexistent" False)
        clearContractSink
        (refused :: Either ExitCode ()) @?= Left (ExitFailure 2)
        documents <- traverse (either (\failure -> assertFailure failure >> fail "json") pure . eitherDecode) =<< readIORef printed
        map (\document -> (document ^. #outcome, fmap (^. #code) (fromNullable (document ^. #problem)))) (documents :: [TransactionOutcome])
          @?= [(OutcomeRefused, Just "unclassified")]
    , testCase "scope states read only the head and report the last converged revision" $
        map (\item -> (item ^. #scope, item ^. #converged)) (scopeStates sampleHead)
          @?= [("application:kizashi", False), ("publication:app-image-kizashi-v1", True)]
    ]
  where
    for_ items action = mapM_ action items

-- | The HTTP status phrases RFC 9457 @about:blank@ problems use as titles.
statusTitles :: [(Int, Text)]
statusTitles =
  [ (400, "Bad Request")
  , (401, "Unauthorized")
  , (403, "Forbidden")
  , (404, "Not Found")
  , (405, "Method Not Allowed")
  , (406, "Not Acceptable")
  , (409, "Conflict")
  , (500, "Internal Server Error")
  , (502, "Bad Gateway")
  , (503, "Service Unavailable")
  , (504, "Gateway Timeout")
  ]

objectKeys :: Value -> [Text]
objectKeys (Object fields) = sort (map Key.toText (KeyMap.keys fields))
objectKeys _ = []

data Sample = forall a. (Eq a, Show a, ToJSON a, FromJSON a, ToSchema a) => Sample !FilePath !a

-- | A golden file per sample, schema conformance and a decode round trip.
sampleTests :: Sample -> [TestTree]
sampleTests (Sample file value) =
  [ goldenVsString file (repositoryRoot </> "docs/api/samples" </> file) (pure (encodeSample value))
  , testCase (file <> " validates against its schema") $ validateToJSON value @?= []
  , testCase (file <> " decodes to the same value") $ do
      stored <- LBS.readFile (repositoryRoot </> "docs/api/samples" </> file)
      case eitherDecode stored of
        Left failure -> assertFailure failure
        Right decoded -> decoded @?= value
  ]

encodeSample :: (ToJSON a) => a -> LBS.ByteString
encodeSample value = encodePretty' defConfig {confIndent = Spaces 2, confCompare = compare} value <> "\n"

samples :: [Sample]
samples =
  [ Sample "version-info.json" (versionInfo (BuildVersion "0.6.3" (Just "0123456789abcdef")) Nothing)
  , Sample "publication-list.json" samplePublications
  , Sample "image-reference-list.json" sampleImageReferences
  , Sample "inventory-status.json" sampleStatus
  , Sample "transaction-outcome-converged.json" (outcomeSample OutcomeConverged)
  , Sample "transaction-outcome-stopped.json" stoppedSample
  , Sample "transaction-outcome-refused.json" refusedSample
  , Sample "saved-review.json" savedReviewSample
  , Sample "saved-review-retirement.json" savedReviewSample {effects = Just ["kubernetes:content:secret:nagare-bucket-publications-content-gateway: workload content-gateway in content loses read-only access to bucket publications"]}
  , Sample "image-publication-result.json" imagePublicationSample
  , Sample "site-publish-result.json" sitePublishSample
  , Sample "nix-cache-endpoint.json" nixCacheEndpointSample
  , Sample "nix-cache-push-result.json" nixCachePushSample
  , Sample "deploy-preview.json" deployPreviewSample
  , Sample "deploy-preview-site.json" deployPreviewSiteSample
  , Sample "site-list.json" (siteList sampleHead [sampleSite])
  , Sample "event-list.json" eventListSample
  , Sample "event-list-backward.json" (eventListSample & #pageInfo .~ Events.EventPageInfo False (Nullable (Just "eyJ2IjoxfQ")) (Just True) (Just "eyJ2IjoxfQ"))
  , Sample "event-types.json" eventTypesSample
  , Sample "subscription-list.json" subscriptionListSample
  , Sample "delivery-list.json" deliveryListSample
  , Sample "delivery.json" deliverySample
  , Sample "problem.json" (problemFor unknownScope "application:nope is not an accepted scope")
  , Sample "platform-versions.json" platformVersionsSample
  , Sample "delegation.json" delegationSample
  , Sample "transaction-history.json" transactionHistorySample
  , Sample "deployer-credentials.json" deployerCredentialsSample
  , Sample "rendered-application.json" (renderedSample Load.RenderedApplication "{\"kind\":\"Application\",\"name\":\"notes\"}\n")
  , Sample "rendered-worker.json" (renderedSample Load.RenderedWorker "{\"kind\":\"Worker\",\"name\":\"mailer\"}\n")
  , Sample "rendered-site.json" (renderedSample Load.RenderedStaticSite "{\"kind\":\"StaticSite\",\"name\":\"docs\"}\n")
  ]

-- | EP-249: a document exactly as @nagarectl app|worker|site render@ writes it.
renderedSample :: Load.RenderedKind -> BC.ByteString -> RenderedConfiguration
renderedSample kind stdout =
  either (error . show) id (Load.renderedDocument "0.18.0" kind stdout >>= first (Load.RenderedRefused . Text.pack) . eitherDecodeStrict)

-- | EP-247 D7: an accepted delegation for the deployer @kotei@.
delegationSample :: DelegationDocument
delegationSample =
  DelegationDocument
    { contractVersion = ContractVersion1
    , document = DocumentName
    , name = "kotei"
    , state = "active"
    , namespaces = ["team-a"]
    , hostSuffixes = ["-docs"]
    , kinds = ["web-app", "static-site"]
    , imageRepository = "registry.example.test/example-project/nagare/team-a"
    , team = "engineering"
    , buildNamespace = Nullable (Just "team-a-build")
    , quota = DelegationQuotaSummary {cpu = "4", memory = "8Gi", pods = 50}
    , baseDomain = "example.com"
    , hostShape = "nested"
    , acceptedRevision = 2
    }

-- | EP-248 D4: a rotated bundle on a local object-store context.
deployerCredentialsSample :: DeployerCredentials
deployerCredentialsSample =
  DeployerCredentials
    { contractVersion = ContractVersion1
    , document = DocumentName
    , deployer = "kotei"
    , context = "labs"
    , home = "/home/operator/deployers/kotei"
    , contextFile = ".config/nagare/contexts/labs.env"
    , kubeconfig = ".config/nagare/kubeconfigs/labs.yaml"
    , tokenExpiresAt = "2026-12-11T09:30:00Z"
    , builderKubeconfig = Nullable (Just "builder/kubeconfig.yaml")
    , builderTokenExpiresAt = Nullable (Just "2026-12-11T09:30:00Z")
    , storeCredentials = Nullable (Just ".config/nagare/credentials/labs-s3.json")
    , storeKeyId = Nullable (Just "NGR0123456789ABCDEF")
    , cloudKeyId = Nullable Nothing
    , retired = ["nagare-system/nagare-deployer-kotei-1f2e3d4c", "store-key/NGRFEDCBA9876543210", "team-a-build/nagare-builder-kotei-1f2e3d4c"]
    }

-- | EP-247 D6: a deployer's transaction with its source, then an operator's.
-- | EP-234: the sender's view of one webhook subscription, through the same
-- conversion the CLI and the admin API use.
subscriptionListSample :: DeliveryDocs.SubscriptionList
subscriptionListSample = DeliveryDocs.SubscriptionList ContractVersion1 DocumentName "context-1" [subscriptionDocument sampleDestination]

deliveryListSample :: DeliveryDocs.DeliveryList
deliveryListSample = DeliveryDocs.DeliveryList ContractVersion1 DocumentName "context-1" "deploys" [deliveryDocument sampleDelivery] (DeliveryDocs.DeliveryPageInfo False (Nullable (Just (deliveryCursor 0))))

deliverySample :: DeliveryDocs.DeliveryDocument
deliverySample = DeliveryDocs.DeliveryDocument ContractVersion1 DocumentName "context-1" (deliveryDocument sampleDelivery)

sampleSubscription :: Subscription.Subscription
sampleSubscription =
  Subscription.Subscription
    1
    (ok (Subscription.mkSubscriptionId "deploys"))
    2
    Subscription.Active
    (Subscription.SubscriptionFilter (Set.fromList [AppDeployed]) Nothing Nothing)
    41
    (Subscription.PolicyRef "webhook" 1)
    (Subscription.DestinationSpec "webhook:deploys" "webhook" 1 (Aeson.object ["url" Aeson..= ("https://hooks.example.test/events" :: Text), "allowHosts" Aeson..= ([] :: [Text]), "signing" Aeson..= ([] :: [Text])]))

sampleDestination :: DeliveryStore.DestinationHead
sampleDestination = DeliveryStore.DestinationHead 1 (ContextBinding (ok (mkContextId "context-1")) (ok (mkName "project"))) (ok (Subscription.mkSubscriptionId "deploys")) 7 sampleSubscription 43 Nothing Nothing (DeliveryStore.LogPointer 1 Nothing Nothing) Nothing Nothing

sampleDelivery :: DeliveryStore.DeliveryRecord
sampleDelivery =
  DeliveryStore.DeliveryRecord
    1
    (DeliveryStore.deliveryIdFor (ok (Subscription.mkSubscriptionId "deploys")) "webhook:deploys" (ok (mkEventId "ev-4bff6e76b6c03829f65ff3832edef4ac")) "initial")
    (ok (Subscription.mkSubscriptionId "deploys"))
    "webhook:deploys"
    "webhook"
    2
    "webhook/1"
    (ok (mkEventId "ev-4bff6e76b6c03829f65ff3832edef4ac"))
    42
    "initial"
    DeliveryStore.Delivered
    [ DeliveryStore.Attempt 1 "token-1" (read "2026-11-17 10:00:08 UTC") (Just "unknown") (Just "the receiver did not answer in time") Nothing (Just (read "2026-11-17 10:00:18 UTC"))
    , DeliveryStore.Attempt 2 "token-2" (read "2026-11-17 10:00:30 UTC") (Just "acknowledged") Nothing (Just (DeliveryTransport.Receipt "http" 1 (Aeson.object ["status" Aeson..= (204 :: Int)]))) (Just (read "2026-11-17 10:00:31 UTC"))
    ]
    (read "2026-11-17 10:00:08 UTC")
    Nothing
    Nothing

-- | EP-231: one page of a feed, through the same conversion the CLI and
-- the admin API use, so the sample is the envelope's own wire form.
eventListSample :: Events.EventList
eventListSample =
  Events.EventList
    ContractVersion1
    DocumentName
    "context-1"
    "4b7a5f0c0d9d4f3f8a2f61e5c9d1c2b3a4f5e6d7c8b9a0f1e2d3c4b5a6978899"
    [Events.LifecycleFeedEntry 0 (lifecycleEvent envelope)]
    (Events.EventPageInfo False (Nullable (Just "eyJ2IjoxfQ")) Nothing Nothing)
  where
    context = ok (mkContextId "context-1")
    review = contentDigest "review"
    envelope =
      envelopeFor
        context
        "2026-11-17T10:00:05Z"
        "2026-11-17T10:00:07Z"
        EventCandidate
          { key = ok (mkSourceKey "app:tx-1:application:notes")
          , resource = ResourceRef (ok (mkScopeId Types.Application "notes")) Nothing (Just "personal") Nothing
          , occurredAt = Just "2026-11-17T10:00:00Z"
          , evidence = [Evidence "review" review]
          , payload =
              AppDeployedPayload
                AppDeployment
                  { subject = ApplicationSubject
                  , action = DeployAction
                  , release = "notes-20261117-1"
                  , previousRelease = Just "notes-20261110-3"
                  , scopeRevision = ScopeRevision (ok (mkScopeGeneration 4)) (contentDigest "notes revision 4")
                  , transaction = ok (mkTransactionId "tx-1")
                  , review
                  , readiness = contentDigest "notes readiness"
                  }
          }

transactionHistorySample :: TransactionHistory
transactionHistorySample =
  TransactionHistory
    { contractVersion = ContractVersion1
    , document = DocumentName
    , transactions =
        [ TransactionSummary
            { transaction = "tx-" <> Text.replicate 64 "b"
            , review = Text.replicate 64 "b"
            , state = "converged"
            , admittedAt = "2026-11-10T09:30:00Z"
            , scopes = ["standalone:site-docs"]
            , actor = ActorSummary {kind = "deployer", name = Nullable (Just "kotei")}
            , source = Nullable (Just (SourceSummary (Nullable (Just "https://forge.example.test/team/docs")) (Nullable (Just "0123456789abcdef")) (Nullable (Just "https://ci.example.test/runs/7"))))
            }
        , TransactionSummary
            { transaction = "tx-" <> Text.replicate 64 "a"
            , review = Text.replicate 64 "a"
            , state = "converged"
            , admittedAt = "2026-11-10T09:00:00Z"
            , scopes = ["platform:delegation-kotei"]
            , actor = ActorSummary {kind = "operator", name = Nullable Nothing}
            , source = Nullable Nothing
            }
        ]
    }

-- | An admin API answer: the declared admin API image serving beside a
-- 0.13.0 install from a legacy stamp, one NixOS node, one component
-- mid-rollout and a PostgreSQL server declared @18@ (EP-236).
platformVersionsSample :: PlatformVersions
platformVersionsSample =
  platformVersionsDocument "intranet" "example-project" (Just (servingBuildOf (Just adminImage) "2026-10-30T22:11:40Z")) $
    Right
      VersionSnapshot
        { snapshotSchema = snapshotSchemaVersion
        , context = "intranet"
        , project = "example-project"
        , collectedAt = at'
        , completedAt = "2026-10-31T16:00:09Z"
        , inventoryRevision = Nullable (Just "sha256:6c1f")
        , reason = Nullable Nothing
        , installed = Nullable (Just (InstalledRelease (stamp (Just "0.13.0")) (stamp (Just "fedcba9876543210")) (stamp Nothing) (stamp (Just "2026-10-30T09:00:00Z"))))
        , pins = Nullable (Just (Pins (recordedFact "context profile" at' (Just "0.13.0")) (recordedFact "generated host flake" at' (Just "0.13.0")) (recordedFact "generated host flake" at' Nothing)))
        , hosts =
            [ HostVersions "nagare-01" "node-uid" (node' "NixOS 26.11 (Zokor)") (node' "6.12.40") (node' "v1.33.4+k3s1") $
                NixosIdentity (identity' "26.11") (identity' "Zokor") (identity' "26.11.20260911.eaad089") (identity' "eaad089433ca2bb662274377d33df3d0e51ef28b")
            ]
        , hostsReason = Nullable Nothing
        , components =
            [ ComponentVersions
                { scope = "platform:upstream"
                , resource = "platform:upstream/knative-serving-controller/deployment"
                , kind = "Deployment"
                , namespace = "knative-serving"
                , name = "controller"
                , declaredVersion = declared "1.19.0"
                , declaredChartVersion = missingFact SourceRecorded "accepted declaration" at' reasonNotApplicable
                , declaredImages = [DeclaredImage "controller" (declared "gcr.io/knative-releases/controller@sha256:b2")]
                , workloads = [Workload pod' ("uid-" <> pod') [ObservedContainer "controller" (pods' "gcr.io/knative-releases/controller") (pods' digest)] | (pod', digest) <- [("controller-7f-a", "sha256:a1"), ("controller-9c-b", "sha256:b2")]]
                , workloadsReason = Nullable Nothing
                }
            , ComponentVersions
                { scope = "platform:admin-api"
                , resource = "platform:admin-api/nagare-admin-api/deployment"
                , kind = "Deployment"
                , namespace = "nagare-system"
                , name = "nagare-admin-api"
                , declaredVersion = missingFact SourceRecorded "accepted declaration" at' reasonNotApplicable
                , declaredChartVersion = missingFact SourceRecorded "accepted declaration" at' reasonNotApplicable
                , declaredImages = [DeclaredImage "nagare-admin-api" (declared adminImage)]
                , workloads = [Workload "nagare-admin-api-5d-x" "uid-admin" [ObservedContainer "nagare-admin-api" (pods' "europe-docker.pkg.dev/example-project/nagare/nagare-admin-api") (pods' "sha256:4e1a")]]
                , workloadsReason = Nullable Nothing
                }
            ]
        , componentsReason = Nullable Nothing
        , databases =
            [ DatabaseVersions "standalone:labs-postgres" "databases" "labs-postgres" "postgres" (declared "18") (declared "postgres:18") [DatabaseInstance "labs-postgres-0" "uid-pg" (pods' "docker.io/library/postgres:18") (pods' "sha256:9d") (observedFact "SELECT version()" "2026-10-31T16:00:06Z" (Just "PostgreSQL 18.1 on x86_64-pc-linux-gnu"))] (Nullable Nothing)
            ]
        , databasesReason = Nullable Nothing
        }
  where
    adminImage = "europe-docker.pkg.dev/example-project/nagare/nagare-admin-api@sha256:4e1a"
    at' = "2026-10-31T16:00:02Z"
    stamp = recordedFact "configmap nagare-system/nagare-platform-version" at'
    node' = observedFact "node status.nodeInfo" at' . Just
    identity' = recordedFact "configmap kube-system/nagare-host-identity" at' . Just
    declared = recordedFact "accepted declaration" at' . Just
    pods' = observedFact "pod status" "2026-10-31T16:00:04Z" . Just

-- The recorded inventory the projection samples read: one image publication
-- and the application whose accepted image resource names it.

publicationScope, applicationScope :: ScopeId
publicationScope = ok (mkScopeId Types.Publication "app-image-kizashi-v1")
applicationScope = ok (mkScopeId Types.Application "kizashi")

imageResourceId :: ResourceId
imageResourceId = mintResourceId publicationScope (ok (mkLogicalKey "kizashi-v1")) (ok (mkName "oci-image"))

acceptedDeclarations :: Map.Map ScopeId (ScopeGeneration, ScopeDeclaration)
acceptedDeclarations =
  Map.fromList
    [ (publicationScope, (ok (mkScopeGeneration 1), publication))
    ,
      ( applicationScope
      ,
        ( ok (mkScopeGeneration 3)
        , withScopeOverrides
            (Map.fromList [("imageResource", resourceIdText imageResourceId), ("tag", "v1")])
            (withScopeConfigDigest (contentDigest "kizashi-config") (ok (mkScopeDeclaration applicationScope [])))
        )
      )
    ]
  where
    publication =
      ok
        ( compileArtifactScope
            ( ArtifactDeclarationBundle
                1
                publicationScope
                ( ArtifactResourceSpec
                    { artifactLogicalKey = ok (mkLogicalKey "kizashi-v1")
                    , artifactRole = ok (mkName "oci-image")
                    , artifactName = ok (mkName "kizashi-v1")
                    , artifactDestination = "registry.example/kizashi:v1"
                    , artifactContentDigest = contentDigest "kizashi-manifest"
                    , artifactSpecDigest = contentDigest "kizashi-archive"
                    , artifactKind = OciImageArtifact
                    , artifactOwnership = OwnedArtifact
                    , artifactLifecycle = Retain
                    , artifactDataPolicy = Stateless
                    , artifactSensitivity = Private
                    , artifactDependencies = []
                    , artifactConsumers = ConsumerCompletenessUnknown
                    , artifactPublishOperation = True
                    , artifactSource = SourceLocation "kizashi.tar" "oci-archive-v1"
                    }
                    :| []
                )
            )
        )

samplePublications :: PublicationList
samplePublications = either (error . Text.unpack) id (publicationList acceptedDeclarations)

sampleImageReferences :: ImageReferenceList
sampleImageReferences = ok (imageReferenceList sampleBinding (Map.singleton scope (ok (mkScopeGeneration 1), declaration)))
  where
    scope = ok (mkScopeId Types.Publication "app-image-kizashi-digest")
    digest = contentDigest "kizashi-manifest"
    reference = "registry.example/kizashi@sha256:" <> digestText digest
    resource =
      ArtifactResourceSpec
        { artifactLogicalKey = ok (mkLogicalKey "kizashi-digest")
        , artifactRole = ok (mkName "oci-image")
        , artifactName = ok (mkName "kizashi-digest")
        , artifactDestination = reference
        , artifactContentDigest = digest
        , artifactSpecDigest = digest
        , artifactKind = OciImageReferenceArtifact
        , artifactOwnership = OwnedArtifact
        , artifactLifecycle = Retain
        , artifactDataPolicy = Stateless
        , artifactSensitivity = Private
        , artifactDependencies = []
        , artifactConsumers = ConsumerCompletenessUnknown
        , artifactPublishOperation = False
        , artifactSource = SourceLocation reference "oci-reference-v1"
        }
    declaration = either (error . show) id (compileArtifactScope (ArtifactDeclarationBundle 1 scope (resource :| [])))

sampleBinding :: ContextBinding
sampleBinding = ContextBinding (ok (mkContextId "intranet")) (ok (mkName "example-project"))

-- | A head where the application has a pending third revision over its
-- converged second one.
sampleHead :: HeadManifest
sampleHead =
  HeadManifest
    { headSchemaVersion = 1
    , headGeneration = 12
    , headSequence = 40
    , headBinding = sampleBinding
    , headClientIdentity = "client-sample"
    , headAccepted = Map.fromList [(publicationScope, revision 1 "kizashi-publication"), (applicationScope, revision 3 "kizashi-v3")]
    , headConverged = Map.fromList [(publicationScope, revision 1 "kizashi-publication"), (applicationScope, revision 2 "kizashi-v2")]
    , headRetained = Map.empty
    , headCollected = Map.empty
    , headActiveTransaction = Just "tx-sample"
    , headExecutorClaim = Nothing
    , headMigration = Nothing
    , headDataFence = Nothing
    , headIncarnations = Map.empty
    , headTransition = Nothing
    , headMove = Nothing
    }
  where
    revision number seed = ScopeRevision (ok (mkScopeGeneration number)) (contentDigest seed)

sampleStatus :: InventoryStatusReport
sampleStatus =
  InventoryStatusReport
    { contractVersion = ContractVersion1
    , document = DocumentName
    , context = contextRef sampleBinding
    , observedAt = "2026-10-16T12:00:00Z"
    , observationComplete = False
    , activeTransaction = Nullable (headActiveTransaction sampleHead)
    , scopes = scopeStates sampleHead
    , findings =
        [ Finding
            { scope = "application:kizashi"
            , resource = "application:kizashi/web/service"
            , category = CategoryConfigurationDrift
            , health = HealthReady
            , reason = Nullable (Just "the live Service differs from the accepted declaration")
            }
        ]
    }

outcomeSample :: Outcome -> TransactionOutcome
outcomeSample result =
  TransactionOutcome
    { contractVersion = ContractVersion1
    , document = DocumentName
    , outcome = result
    , transaction = Nullable (Just "tx-0f3a")
    , operation = Nullable Nothing
    , failureClass = Nullable Nothing
    , barriers = []
    , detail = Nullable Nothing
    , problem = Nullable Nothing
    }

stoppedSample :: TransactionOutcome
stoppedSample =
  (outcomeSample OutcomeStopped)
    { operation = Nullable (Just "op-2")
    , failureClass = Nullable (Just FailurePartialOrUnknown)
    , detail = Nullable (Just "the rollout did not become ready")
    }

refusedSample :: TransactionOutcome
refusedSample =
  (outcomeSample OutcomeRefused)
    { transaction = Nullable Nothing
    , problem = Nullable (Just (problemFor unclassified "inventory apply requires --yes"))
    }

savedReviewSample :: SavedReview
savedReviewSample =
  SavedReview
    { contractVersion = ContractVersion1
    , document = DocumentName
    , review = ReviewLocation {sha256 = digestText (contentDigest "review"), directory = "/tmp/kizashi-review"}
    , scopes = ["application:kizashi"]
    , rebinds = []
    , rebuilds = []
    , effects = Nothing
    }

imagePublicationSample :: ImagePublicationResult
imagePublicationSample =
  ImagePublicationResult
    { contractVersion = ContractVersion1
    , document = DocumentName
    , imageResource = resourceIdText imageResourceId
    , review = PublishedReview {sha256 = digestText (contentDigest "image-review"), directory = Nullable Nothing}
    , transaction = Nullable (Just (outcomeSample OutcomeConverged))
    }

nixCacheEndpointSample :: NixCacheEndpoint
nixCacheEndpointSample =
  NixCacheEndpoint
    { contractVersion = ContractVersion1
    , document = DocumentName
    , endpoint = "http://127.0.0.1:18080/"
    , cache = "nagare-cache"
    , publicKey = "nagare-cache:5VtCsl3sx0Vs1Wl1ZbkWWRkn8yBIsK8Ex5uT3NEWbis="
    }

nixCachePushSample :: NixCachePushResult
nixCachePushSample =
  NixCachePushResult
    { contractVersion = ContractVersion1
    , document = DocumentName
    , endpoint = "http://127.0.0.1:18080/"
    , cache = "nagare-cache"
    , paths = ["/nix/store/1rp5453vmy2839v1frykkx9wa578gsam-nagare-attic-smoke"]
    , outcome = "pushed"
    }

sitePublishSample :: SitePublishResult
sitePublishSample =
  SitePublishResult
    { contractVersion = ContractVersion1
    , document = DocumentName
    , stage = "deployed"
    , tag = "20261030-182904-000839"
    , url = Nullable (Just "https://notes.personal.127-0-0-1.sslip.io")
    , imageResource = Nullable (Just (resourceIdText imageResourceId))
    , releaseDirectory = Nullable (Just "/home/dev/.local/state/nagare/local/static-releases/notes/20261030-182904-000839")
    , content = Nullable (Just (digestText (contentDigest "site-content")))
    , failure = Nullable Nothing
    , resume = Nullable Nothing
    }

-- | EP-263: @site deploy --dry-run --contract 1@ reports the site's scope as
-- the deployment's primary scope, from the scope the deploy stamps.
deployPreviewSiteSample :: DeployPreview
deployPreviewSiteSample =
  deployPreview (ok (mkScopeDeclaration owner [] >>= recordReviewedSiteInputs (encodeStaticSite site) inputs)) []
  where
    owner = ok (mkScopeId Types.Standalone "site-docs")
    site = baseSite (NoBuild (ok (mkFilePathText "dist"))) & #name .~ ok (mkSiteName "docs")
    inputs = Map.fromList [("imageResource", "publication:app-image-docs/docs/oci-image"), ("tag", "d1")]

deployPreviewSample :: DeployPreview
deployPreviewSample =
  DeployPreview
    { contractVersion = ContractVersion1
    , document = DocumentName
    , application =
        PreviewScope
          { scope = "application:kizashi"
          , configDigest = Nullable (Just (digestText (contentDigest "kizashi-config")))
          , overrides = Map.fromList [("imageResource", resourceIdText imageResourceId), ("tag", "v1")]
          }
    , hooks = []
    , scopeDocuments = [Object (KeyMap.fromList [("scope", String "application:kizashi")])]
    }

-- | A protected site whose accepted update is pending over its converged
-- revision.
sampleSite :: Recorded.RecordedSite
sampleSite =
  Recorded.RecordedSite
    { scope = ok (mkScopeId Types.Standalone "site-docs")
    , service = ok (mkResourceId "standalone:site-docs/site/service")
    , kind = Recorded.SiteKindSite
    , state = Recorded.RecordPending
    , acceptedRevision = ScopeRevision (ok (mkScopeGeneration 4)) (contentDigest "docs-v4")
    , convergedRevision = Just (ScopeRevision (ok (mkScopeGeneration 3)) (contentDigest "docs-v3"))
    , acceptedService = Recorded.ServiceSummary "docs" "personal" ["docs.example.com", "www.docs.example.com"]
    , lastConverged = Just (Recorded.ServiceSummary "docs" "personal" ["docs.example.com"])
    }

ok :: (Show e) => Either e a -> a
ok = either (error . show) id
