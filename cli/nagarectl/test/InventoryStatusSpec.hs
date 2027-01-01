module InventoryStatusSpec (inventoryStatusTests) where

import Data.Aeson (object, toJSON, (.=))
import Data.Generics.Labels ()
import Data.IORef
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import InventoryKubernetesSnapshotSpec (inventoryKubernetesSnapshotTests)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
import Nagare.Inventory.CollectionPolicy (supportsRetainedCollection)
import Nagare.Inventory.Digest
import Nagare.Inventory.Journal
import Nagare.Inventory.Plan.Types (InventoryHistory (..))
import Nagare.Inventory.Status
import Nagare.Inventory.Store
import Nagare.Inventory.Store qualified as Store
import Nagare.Resource.Inventory
import Nagare.Resource.Policy
import Nagare.Resource.Reference
import Nagare.Resource.Types
import System.Directory (doesPathExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Tasty
import Test.Tasty.HUnit

inventoryStatusTests :: TestTree
inventoryStatusTests =
  testGroup
    "inventory status"
    [ testCase "keeps provider absence, foreign ownership, drift, and unreadability distinct" $ do
        let uid = known (mkPhysicalIdentity "uid-1")
            changed = contentDigest "changed"
            recorded = Map.singleton resourceId uid
            category observation = case classifyDriftWith recorded inventory (known (observationSet observation)) of
              [finding] -> findingCategory finding
              _ -> error "status fixture has no unique managed resource"
        category [(resourceId, ObservedPresent uid)] @?= Converged
        category [(resourceId, ObservedDrifted uid changed)] @?= ConfigurationDrift
        category [(resourceId, ObservedReplacementRequired uid changed)] @?= ImmutableReplacementRequired
        category [(resourceId, ObservedUnowned uid)] @?= UnownedResource
        category [(resourceId, ObservedForeign uid)] @?= ForeignOwner
        category [(resourceId, ConfirmedAbsent changed)] @?= MissingResource
        category [(resourceId, ObservationUnavailable "unreadable")] @?= UnknownObservation
        category [] @?= UnknownObservation
        -- ADR 27: a Kubernetes member with no recorded incarnation is reported as such.
        map findingCategory (classifyDrift inventory (known (observationSet [(resourceId, ObservedPresent uid)]))) @?= [UnrecordedIncarnation]
        case classifyDriftWith recorded inventory (known (observationSet [(resourceId, ObservedPresent uid)])) of
          [finding] -> do
            findingHealth finding @?= HealthUnknown
            toJSON finding
              @?= object
                [ "resource" .= resourceId
                , "owner" .= owner
                , "executor" .= KubernetesExecutor
                , "address" .= (resource ^. #address)
                , "category" .= Converged
                , "health" .= HealthUnknown
                , "physical" .= Just uid
                , "observedDigest" .= (Nothing :: Maybe ContentDigest)
                , "reason" .= (Nothing :: Maybe Text)
                ]
          _ -> assertFailure "status fixture has no unique managed resource"
        case classifyDrift
          inventory
          ( known
              ( observationSet
                  [(resourceId, ObservationUnavailable "private provider stderr")]
              )
          ) of
          [finding] -> findingReason finding @?= Just "provider observation is unavailable"
          _ -> assertFailure "status fixture has no unique managed resource"
    , testCase "collection screening matches the conditional Kubernetes delete transport" $ do
        let supported = resource {lifecycle = DeleteWhenUnreferenced}
            service =
              supported
                { address =
                    Kubernetes
                      cluster
                      ""
                      (known (mkName "service"))
                      (Just (known (mkName "default")))
                      (known (mkName "status-fixture"))
                }
            cronJob =
              supported
                { address =
                    Kubernetes
                      cluster
                      "batch"
                      (known (mkName "cronjob"))
                      (Just (known (mkName "default")))
                      (known (mkName "status-fixture"))
                }
            statefulSet =
              supported
                { address =
                    Kubernetes
                      cluster
                      "apps"
                      (known (mkName "statefulset"))
                      (Just (known (mkName "default")))
                      (known (mkName "status-fixture"))
                }
            clusterScoped =
              supported
                { address =
                    Kubernetes
                      cluster
                      ""
                      (known (mkName "configmap"))
                      Nothing
                      (known (mkName "status-fixture"))
                }
            deployment =
              supported
                { address =
                    Kubernetes
                      cluster
                      "apps"
                      (known (mkName "deployment"))
                      (Just (known (mkName "default")))
                      (known (mkName "status-fixture"))
                }
            credential =
              supported
                { address =
                    Kubernetes
                      cluster
                      ""
                      (known (mkName "secret"))
                      (Just (known (mkName "default")))
                      (known (mkName "status-fixture"))
                }
        supportsRetainedCollection supported @?= True
        supportsRetainedCollection resource @?= False
        supportsRetainedCollection service @?= True
        supportsRetainedCollection cronJob @?= True
        supportsRetainedCollection statefulSet @?= True
        supportsRetainedCollection (statefulSet {lifecycle = Retain}) @?= False
        supportsRetainedCollection deployment @?= False
        supportsRetainedCollection credential @?= False
        supportsRetainedCollection clusterScoped @?= False
    , testCase "read-only status does not initialize a missing inventory store" $
        withSystemTempDirectory "inventory-status" $ \temporary -> do
          let missing = temporary </> "inventory"
          opened <- openFilesystemStoreReadOnly missing
          case opened of
            Left (StoreConditionFailed _) -> pure ()
            _ -> assertFailure "missing store should fail closed"
          doesPathExist missing >>= (@?= False)
    , testCase "active transaction status reports uncertain recovery without provider detail" $ do
        let transaction = known (mkTransactionId "tx-fixture")
            operation = known (mkOperationId "op-fixture")
            headValue =
              HeadManifest
                1
                1
                3
                (inventoryBinding inventory)
                "client"
                Map.empty
                Map.empty
                Map.empty
                Map.empty
                (Just "tx-fixture")
                Nothing
                Nothing
                Nothing
                Map.empty
                Nothing
                Nothing
            event sequenceNumber prior state detail =
              JournalEvent
                1
                sequenceNumber
                prior
                transaction
                (if sequenceNumber == 0 then Nothing else Just operation)
                state
                "2026-09-23T00:00:00Z"
                detail
                Nothing
                Nothing
            admitted = event 0 Nothing Pending "private admission detail"
            intent = event 1 (Just (journalEventDigest admitted)) IntentRecorded "private command output"
            failed =
              event
                2
                (Just (journalEventDigest intent))
                (Failed (PartialOrUnknown "provider credential and stderr"))
                "private failure detail"
        case summarizeActiveTransaction headValue [admitted, intent, failed] of
          Right (Just status) -> do
            activeStatusRecoveryRequired status @?= True
            activeStatusReason status @?= "operation-recovery-required"
            toJSON status
              @?= object
                [ "transaction" .= ("tx-fixture" :: Text)
                , "recoveryRequired" .= True
                , "reason" .= ("operation-recovery-required" :: Text)
                , "operations"
                    .= [ object
                           [ "operation" .= operation
                           , "state" .= ("failed-uncertain" :: Text)
                           ]
                       ]
                ]
          _ -> assertFailure "active transaction summary was absent"
        summarizeActiveTransaction headValue [] @?= Left "active transaction has no admission event"
    , testCase "dependency trace names the providing declaration and owner" $ do
        let consumerId =
              mintResourceId
                owner
                (known (mkLogicalKey "consumer"))
                (known (mkName "consumer"))
            consumer =
              ManagedResource
                consumerId
                owner
                KubernetesExecutor
                ( Kubernetes
                    cluster
                    ""
                    (known (mkName "configmap"))
                    (Just (known (mkName "default")))
                    (known (mkName "status-consumer"))
                )
                []
                (NativeObject (contentDigest "consumer"))
                Retain
                Stateless
                Public
                [OrderedAfter resourceId]
                []
                (SourceLocation "fixture" "consumer")
            topId =
              mintResourceId
                owner
                (known (mkLogicalKey "top"))
                (known (mkName "top"))
            top =
              ManagedResource
                topId
                owner
                KubernetesExecutor
                ( Kubernetes
                    cluster
                    ""
                    (known (mkName "configmap"))
                    (Just (known (mkName "default")))
                    (known (mkName "status-top"))
                )
                []
                (NativeObject (contentDigest "top"))
                Retain
                Stateless
                Public
                [OrderedAfter consumerId]
                []
                (SourceLocation "fixture" "top")
            joined =
              known
                ( mkScopeDeclaration
                    owner
                    [ResourceBundle [Managed resource, Managed consumer, Managed top] [] [] [] [] []]
                )
            joinedSnapshot =
              known
                ( mkScopeSnapshot
                    (ContextBinding (known (mkContextId "fixture")) (known (mkName "project")))
                    (Map.singleton owner (known (mkScopeGeneration 1), joined))
                    Map.empty
                )
            joinedInventory = known (composeSnapshot joinedSnapshot)
        traceDependencies joinedInventory topId
          @?= [ DependencyTrace
                  topId
                  consumerId
                  (Just owner)
                  (Just (SourceLocation "fixture" "consumer"))
                  1
              , DependencyTrace
                  consumerId
                  resourceId
                  (Just owner)
                  (Just (SourceLocation "fixture" "configmap"))
                  2
              ]
    , inventoryKubernetesSnapshotTests
    , scopedStatusTests
    ]
  where
    known :: (Show e) => Either e a -> a
    known = either (error . show) id
    owner = known (mkScopeId Platform "fixture")
    cluster = mintResourceId owner (known (mkLogicalKey "cluster")) (known (mkName "cluster"))
    resourceId = mintResourceId owner (known (mkLogicalKey "config")) (known (mkName "resource"))
    resource =
      ManagedResource
        resourceId
        owner
        KubernetesExecutor
        ( Kubernetes
            cluster
            ""
            (known (mkName "configmap"))
            (Just (known (mkName "default")))
            (known (mkName "status-fixture"))
        )
        []
        (NativeObject (contentDigest "desired"))
        Retain
        Stateless
        Public
        []
        []
        (SourceLocation "fixture" "configmap")
    scope = known (mkScopeDeclaration owner [ResourceBundle [Managed resource] [] [] [] [] []])
    snapshot =
      known
        ( mkScopeSnapshot
            (ContextBinding (known (mkContextId "fixture")) (known (mkName "project")))
            (Map.singleton owner (known (mkScopeGeneration 1), scope))
            Map.empty
        )
    inventory = known (composeSnapshot snapshot)

-- | IR-70: a scope's status is what it owns. The application took three members
-- over from a standalone service, which is still accepted and owns others; the
-- IDs of one member, one retained object and one tombstone of each scope name
-- the other.
scopedStatusTests :: TestTree
scopedStatusTests =
  testGroup
    "scoped by owner"
    [ testCase "only the scope's own members are observed, and their findings match the full status" $ do
        (everyone, everything) <- statusOf [] Nothing
        sort everyone @?= sort (map (^. #identity) (webMembers <> formerMembers))
        (asked, findings) <- statusOf [] (Just web)
        sort asked @?= sort (map (^. #identity) webMembers)
        findings @?= filter ((== web) . findingOwner) everything
        map findingHealth findings @?= map (const HealthReady) webMembers
        (askedFormer, findingsFormer) <- statusOf [] (Just former)
        sort askedFormer @?= sort (map (^. #identity) formerMembers)
        findingsFormer @?= filter ((== former) . findingOwner) everything
    , testCase "only an unavailable provider of the scope's own members makes its observation incomplete" $ do
        (_, unrelated) <- statusOf [PulumiExecutor] (Just web)
        unobservedScopes unrelated [] @?= []
        (_, theirs) <- statusOf [PulumiExecutor] (Just former)
        unobservedScopes theirs [] @?= [(former, PulumiExecutor)]
        (_, own) <- statusOf [CdnExecutor] (Just web)
        unobservedScopes own [] @?= [(web, CdnExecutor)]
    , testCase "retained members, assessments and tombstones follow the recorded owner" $ do
        let observations = ok (observationSet [(identity, ObservedPresent uid) | identity <- Map.keys (historyRetained history)])
            recorded scope =
              let selection = selected (Just scope)
               in ( map retainedResource (selectedRetainedFindings selection history observations Map.empty)
                  , map collectionResource (selectedAssessments selection history inventory observations)
                  , Map.keys (selection ^. #collected)
                  )
            retainedOf members = sort (map (^. #identity) members)
        recorded web @?= (retainedOf [oldConfig, oldRecord], retainedOf [oldConfig, oldRecord], [tombstoneOfWeb])
        recorded former @?= (retainedOf [oldConsumer], retainedOf [oldConsumer], [tombstoneOfFormer])
    , testCase "another scope's retained consumer still blocks a collection" $ do
        let observations = ok (observationSet [(oldConfig ^. #identity, ObservedPresent uid)])
        [(collectionCandidate assessment, collectionConsumers assessment) | assessment <- selectedAssessments (selected (Just web)) history inventory observations, collectionResource assessment == oldConfig ^. #identity]
          @?= [(False, [oldConsumer ^. #identity])]
    , testCase "an unreadable retained member counts against its owner alone" $ do
        let unread scope = unobservedScopes [] (selectedRetainedFindings (selected (Just scope)) history (ok (observationSet [(oldConsumer ^. #identity, ObservedPresent uid)])) Map.empty)
        unread web @?= [(web, KubernetesExecutor), (web, CdnExecutor)]
        unread former @?= []
    , testCase "an external declaration belongs to the scope that declares it" $ do
        map declarationId (selected (Just former) ^. #declared) `has` sharedId @?= True
        map declarationId (selected (Just web) ^. #declared) `has` sharedId @?= False
    , testCase "one exact resource is selected whoever owns it" $ do
        let exact identity = ok (selectStatus history inventory (Just identity) Nothing)
        map (^. #identity) (exact (service ^. #identity) ^. #managed) @?= [service ^. #identity]
        Map.keys (exact (oldConfig ^. #identity) ^. #retained) @?= [oldConfig ^. #identity]
        Map.keys (exact tombstoneOfWeb ^. #collected) @?= [tombstoneOfWeb]
    ]
  where
    ok :: (Show e) => Either e a -> a
    ok = either (error . show) id
    has identities identity = identity `elem` (identities :: [ResourceId])
    web = ok (mkScopeId Application "hanmoto-ui")
    former = ok (mkScopeId Standalone "service-hanmoto-ui")
    uid = ok (mkPhysicalIdentity "uid")
    cluster = mintResourceId former (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))
    idFrom minted key = mintResourceId minted (ok (mkLogicalKey key)) (ok (mkName "resource"))
    -- A member @minted@ created and @owner@ holds.
    held minted owner key =
      ManagedResource
        { identity = idFrom minted key
        , owner
        , executor = KubernetesExecutor
        , address = Kubernetes cluster "" (ok (mkName "configmap")) (Just (ok (mkName "personal"))) (ok (mkName key))
        , aliases = []
        , spec = NativeObject (contentDigest "native")
        , lifecycle = DeleteWhenUnreferenced
        , dataPolicy = Stateless
        , sensitivity = Public
        , dependencies = []
        , delegations = []
        , source = SourceLocation "fixture" key
        }
    record minted owner key =
      (held minted owner key)
        { executor = CdnExecutor
        , address = DnsRecord (ok (mkName "zone")) (ok (mkName (key <> ".example.test"))) (ok (mkName "a"))
        , spec = DnsARecord "192.0.2.10" 300
        }
    service = held former web "service"
    webMembers = [service, held former web "domain-mapping", held former web "release-history", record former web "site"]
    formerMembers =
      [ held web former "left-behind"
      , (held former former "stack") {executor = PulumiExecutor, address = PulumiUrn "urn:pulumi:stack::nagare::gcp:storage/bucket:Bucket::stack"}
      ]
    sharedId = idFrom web "shared"
    shared = External sharedId (Kubernetes cluster "" (ok (mkName "configmap")) (Just (ok (mkName "personal"))) (ok (mkName "shared"))) [] (SourceLocation "fixture" "shared")
    scopes =
      Map.fromList
        [ (web, ok (mkScopeDeclaration web [ResourceBundle (map Managed webMembers) [] [] [] [] []]))
        , (former, ok (mkScopeDeclaration former [ResourceBundle (shared : map Managed formerMembers) [] [] [] [] []]))
        ]
    binding = ContextBinding (ok (mkContextId "fixture")) (ok (mkName "project"))
    revision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest "revision")
    inventory = ok (composeSnapshot (ok (mkScopeSnapshot binding (Map.map (ok (mkScopeGeneration 1),) scopes) Map.empty)))
    -- Retained: two of the application's, one of them a DNS record, and a
    -- consumer the former scope owned.
    oldConfig = held former web "old-config"
    oldRecord = record former web "old-site"
    oldConsumer = (held web former "old-consumer") {dependencies = [OrderedAfter (oldConfig ^. #identity)]}
    tombstoneOfWeb = idFrom former "collected-of-web"
    tombstoneOfFormer = idFrom web "collected-of-former"
    history =
      InventoryHistory
        { historyHead =
            HeadManifest
              { headSchemaVersion = 1
              , headGeneration = 1
              , headSequence = 0
              , headBinding = binding
              , headClientIdentity = "client"
              , headAccepted = Map.map (const revision) scopes
              , headConverged = Map.map (const revision) scopes
              , headRetained = Map.map fst retainedEntries
              , headCollected = Map.fromList [(tombstoneOfWeb, tombstone web), (tombstoneOfFormer, tombstone former)]
              , headActiveTransaction = Nothing
              , headExecutorClaim = Nothing
              , headDataFence = Nothing
              , headMigration = Nothing
              , headIncarnations = Map.empty
              , headTransition = Nothing
              , headMove = Nothing
              }
        , historyAccepted = Map.map (revision,) scopes
        , historyConverged = Map.map (const revision) scopes
        , historyRetained = retainedEntries
        , historyUnstartedCreates = Set.empty
        }
    retainedEntries = Map.fromList [(member ^. #identity, (Store.RetainedIncarnation (member ^. #owner) revision uid "2027-01-01T00:00:00Z" Nothing Nothing, member)) | member <- [oldConfig, oldRecord, oldConsumer]]
    tombstone owner = DeletionTombstone owner revision uid "2027-01-01T00:00:00Z" (contentDigest "collection")
    selected = ok . selectStatus history inventory Nothing
    -- Observe as the command does: each executor is asked for the selected
    -- members it holds, and health is read only for what was selected.
    statusOf unavailable scope = do
      asked <- newIORef []
      let selection = selected scope
          members = selection ^. #managed
          ask executor identities = do
            modifyIORef' asked (<> identities)
            pure (if executor `elem` unavailable then Left "provider unavailable" else observationSet [(identity, ObservedPresent uid) | identity <- identities])
      facts <- concat <$> sequence [fst . statusFacts "omitted" identities <$> ask executor identities | executor <- [KubernetesExecutor, PulumiExecutor, CdnExecutor], let identities = [member ^. #identity | member <- members, member ^. #executor == executor], not (null identities)]
      let incarnations = Map.fromList [(member ^. #identity, uid) | member <- webMembers <> formerMembers]
          health = Map.fromList [(member ^. #identity, Just True) | member <- members]
      (,selectedFindings selection incarnations inventory (ok (observationSet facts)) health) <$> readIORef asked
