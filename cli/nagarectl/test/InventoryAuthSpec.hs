module InventoryAuthSpec (inventoryAuthTests, fixture, fixtureCluster, fixtureOwner) where

import Control.Exception (finally)
import Control.Monad (forM_)
import Data.Aeson (Value (..), eitherDecodeStrict, encode, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.List (sort)
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import InventoryAdminApiSpec (inventoryAdminApiTests)
import InventoryCloudflareTunnelSpec (inventoryCloudflareTunnelTests)
import InventoryLifecycleEventsSpec (inventoryLifecycleEventsTests)
import Nagare.Cluster.GcsJob (MinioRef (..), StoreBackend (..))
import Nagare.Dsl.Database (Database (Database), Engine (Postgres), defaultClickHouseServer, defaultEngineVersion, mkDatabaseName)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Types qualified as Dsl
import Nagare.Inventory.Adapter (Adapter (..), AdapterExecution (AdapterEffectCompleted), OperationAction (CreateResource), PlannedOperation (..), ResourceObservation (ConfirmedAbsent), observationSet)
import Nagare.Inventory.Adapters.Kubernetes (KubernetesAdapterOps (..), KubernetesState (..), mkKubernetesAdapter, unstamped)
import Nagare.Inventory.Adapters.KubernetesRuntime (KubernetesRuntimeConfig (..), credentialDataMatches, materializeLocalObjectStoreCredentialWith, minioSourceData, mkKubernetesRuntimeOps)
import Nagare.Inventory.BackendMap (compileContributedBackendMaps, compileContributedShomeiSettings, renderBackendMapNative, renderShomeiSettingsNative)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.Bootstrap (BootstrapInput (..), compileBootstrapStamp, compileBootstrapWithAuth, compileBootstrapWithAuthAndScopes)
import Nagare.Inventory.Components.Auth
import Nagare.Inventory.Components.ControllerImage (controllerImageDeclaration)
import Nagare.Inventory.Components.Foundation (FoundationInput (..), foundationNamespaceId)
import Nagare.Inventory.Components.LocalObjectStore (LocalMinioImages (..), compileLocalObjectStore, selectLocalMinioImages)
import Nagare.Inventory.Components.Observability (PackagedHelmInput (..), compilePinnedObservability, pinnedObservabilityInputs)
import Nagare.Inventory.Components.ObservabilityExtras (compileObservabilityExtras)
import Nagare.Inventory.Components.ObservabilitySecrets (compileObservabilitySecrets)
import Nagare.Inventory.Components.PackagedAuth (compilePackagedAuth, packagedAuthInputs)
import Nagare.Inventory.Components.Upstream (IssuerMode (LocalIssuer), bindNetCertManagerControllerImage, configuredUpstreamInputsWithIssuer, pinnedUpstreamInputs)
import Nagare.Inventory.Database (DatabaseBackupTarget (DatabaseBackupTarget))
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (mkOperationId)
import Nagare.Inventory.Plan (loadInventoryHistory, noLifecycleDecisions, observationRequirements, planChanges, proposalOperations, requiredResources)
import Nagare.Inventory.Store (initializeStore, newMemoryStore)
import Nagare.Platform.ReleaseImages (explicitSelection)
import Nagare.Resource.Database (DatabaseDirectInput (..), databaseResourceId)
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes (parseKubernetesManifest)
import Nagare.Resource.Policy (LifecyclePolicy (Protect), RecoveryClass (Idempotent), RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import ReleaseImageSelectionSpec (releaseImageSelectionTests)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.Process (readProcessWithExitCode)
import Test.Tasty
import Test.Tasty.HUnit

inventoryAuthTests :: TestTree
inventoryAuthTests =
  testGroup
    "auth inventory component"
    [ inventoryCloudflareTunnelTests
    , inventoryAdminApiTests
    , inventoryLifecycleEventsTests
    , releaseImageSelectionTests
    , testCase "packaged auth manifests bind stable Secrets and revised Jobs" $ do
        (bundle, native) <- compileAuth fixture >>= expectRight
        let members = [resource | Managed resource <- declarations bundle]
            secrets =
              [ resource
              | resource <- members
              , case resource ^. #address of
                  Kubernetes _ "" kind _ _ -> nameText kind == "secret"
                  _ -> False
              ]
            jobs =
              [ resource
              | resource <- members
              , case resource ^. #address of
                  Kubernetes _ "batch" kind _ _ -> nameText kind == "job"
                  _ -> False
              ]
            deployments =
              [ resource
              | resource <- members
              , case resource ^. #address of
                  Kubernetes _ "apps" kind _ _ -> nameText kind == "deployment"
                  _ -> False
              ]
        length secrets @?= 4
        assertBool
          "auth key material is not protected from retirement"
          (all ((== Protect) . (^. #lifecycle)) secrets)
        length jobs @?= 2
        length deployments @?= 2
        length (operations bundle) @?= 2
        Map.size native @?= length members
        assertBool
          "migration Job is not revision-named"
          ( all
              ( \resource -> case resource ^. #address of
                  Kubernetes _ _ _ _ name -> "-migrate-" `T.isInfixOf` nameText name
                  _ -> False
              )
              jobs
          )
        let jobIds = map (^. #identity) jobs
            proofIds = map (^. #identity) (operations bundle)
        assertBool
          "auth Deployments do not wait for migration proofs"
          (all (\deployment -> any (\proof -> OrderedAfter proof `elem` deployment ^. #dependencies) proofIds) deployments)
        assertBool
          "migration proofs do not bind their reviewed Jobs"
          (all (\operation -> any (`elem` jobIds) (NE.toList (operation ^. #affects))) (operations bundle))
        assertBool
          "auth objects lack the foundation Namespace prerequisite"
          ( all
              ( \resource -> case resource ^. #address of
                  Kubernetes _ _ _ (Just _) _ -> OrderedAfter namespaceId `elem` resource ^. #dependencies
                  _ -> True
              )
              members
          )
        -- ADR 34: only a context behind an edge carries the enforcer's header.
        (_, edgeNative) <- compileAuth fixture {authProxiedCacheControl = Just "private, no-store, no-transform"} >>= expectRight
        let enforcerBytes members' =
              [ bytes
              | (resource, bytes) <- Map.elems members'
              , Kubernetes _ "serving.knative.dev" _ _ name <- [resource ^. #address]
              , nameText name == "nagare-access"
              ]
        assertBool
          "a direct context's enforcer gained the edge variable"
          (not (any ("NAGARE_ACCESS_PROXIED_CACHE_CONTROL" `BS.isInfixOf`) (enforcerBytes native)))
        assertBool
          "the edge enforcer lacks its header"
          (any ("private, no-store, no-transform" `BS.isInfixOf`) (enforcerBytes edgeNative))
        assertBool
          "a direct context's enforcer records visitor headers"
          (not (any ("NAGARE_ACCESS_EDGE_ATTRIBUTION" `BS.isInfixOf`) (enforcerBytes native)))
        assertBool
          "the edge enforcer does not record visitor headers"
          (any ("NAGARE_ACCESS_EDGE_ATTRIBUTION" `BS.isInfixOf`) (enforcerBytes edgeNative))
        (localBundle, localNative) <- compileAuth fixture {authMode = LocalAuth} >>= expectRight
        length (declarations localBundle) @?= length members
        localNative @?= native
        assertBool
          "Shomei Deployment does not wait for its composed settings"
          ( any
              ( \deployment -> case deployment ^. #address of
                  Kubernetes _ "apps" _ _ name ->
                    nameText name == "shomei"
                      && OrderedAfter (shomeiSettingsResourceId fixtureOwner) `elem` deployment ^. #dependencies
                  _ -> False
              )
              deployments
          )
        assertBool
          "Shomei settings are not read from the owner ConfigMap"
          (any (BC.isInfixOf "nagare-shomei-settings" . snd) (Map.elems native))
    , testCase "a move to a new base changes only the cookie domain and relying party, and keeps every key, issuer and Secret (EP-246 D3)" $ do
        (_, before) <- compileAuth fixture >>= expectRight
        (_, after) <- compileAuth fixture {authBaseDomain = "moved.example.org"} >>= expectRight
        Map.keys after @?= Map.keys before
        let changed = [resource ^. #address | (resourceId, (resource, bytes)) <- Map.toList after, Just (_, old) <- [Map.lookup resourceId before], old /= bytes]
            named address = case address of
              Kubernetes _ _ kind _ name -> (nameText kind, nameText name)
              _ -> ("", "")
        sort (map named changed) @?= [("deployment", "shomei"), ("service", "nagare-access")]
        -- The fixture's images live at registry.example.test; the base itself appears only as a whole value.
        let namesOldBase bytes = BC.isInfixOf "\"example.test\"" bytes || BC.isInfixOf "\".example.test\"" bytes
        assertBool "the old compile does not name its base" (any (namesOldBase . snd) (Map.elems before))
        assertBool "a compiled member still names the old base" (not (any (namesOldBase . snd) (Map.elems after)))
        forM_ (Map.toList before) $ \(resourceId, (resource, bytes)) -> case resource ^. #address of
          Kubernetes _ "" kind _ _
            | nameText kind == "secret" -> fmap snd (Map.lookup resourceId after) @?= Just bytes
          _ -> pure ()
        let enforcer = [bytes | (resource, bytes) <- Map.elems after, named (resource ^. #address) == ("service", "nagare-access")]
            shomei = [bytes | (resource, bytes) <- Map.elems after, named (resource ^. #address) == ("deployment", "shomei")]
        assertBool "the enforcer's cookie domain did not move" (any (BC.isInfixOf "\".moved.example.org\"") enforcer)
        assertBool "Shomei's relying party did not move" (any (BC.isInfixOf "\"moved.example.org\"") shomei)
        settings <- either (assertFailure . T.unpack) pure (renderShomeiSettingsNative (ok (mkName "moved.example.org")) (Just (ok (mkName "auth.moved.example.org"))))
        assertBool "the new auth origin is missing" (BC.isInfixOf "https://auth.moved.example.org" settings)
        assertBool "the settings keep the old base" (not (BC.isInfixOf "example.test" settings))
    , testCase "backend contributions bind exact reviewed ConfigMap bytes" $ do
        (authBundle, _) <- compileAuth fixture >>= expectRight
        let authScope = ok (mkScopeDeclaration fixtureOwner [authBundle])
            appOwner = ok (mkScopeId Application "sample")
            route =
              RegisterBackend
                fixtureOwner
                fixtureCluster
                (ok (mkName "sample.example.test"))
                "http://sample.personal.svc.cluster.local"
                ProtectedBackend
                (ok (mkLogicalKey "route"))
                Nothing
            appScope =
              ok
                ( mkScopeDeclaration
                    appOwner
                    [ResourceBundle [] [] [] [route] [] []]
                )
            scopes = Map.fromList [(fixtureOwner, authScope), (appOwner, appScope)]
            effective = ok (composedDeclarations scopes)
        [(resourceId, (resource, native))] <- pure (Map.toList (ok (compileContributedBackendMaps effective)))
        resourceId @?= backendMapResourceId fixtureOwner
        emptyObject <-
          either
            (assertFailure . show)
            pure
            ( composedDeclarations
                (Map.singleton fixtureOwner authScope)
            )
        [(_, (_, emptyNative))] <- pure (Map.toList (ok (compileContributedBackendMaps emptyObject)))
        packaged <- BS.readFile "../../cluster/bootstrap/nagare-access/configmap.yaml"
        manifests <-
          either
            (assertFailure . show)
            pure
            ( parseKubernetesManifest
                (SourceLocation "cluster/bootstrap/nagare-access/configmap.yaml" "auth")
                packaged
            )
        [legacyMap] <-
          pure
            [ value
            | (_, value@(Object fields)) <- manifests
            , KM.lookup "kind" fields == Just (String "ConfigMap")
            ]
        canonicalValue legacyMap @?= Right emptyNative
        let context = ok (mkContextId "auth-backend-test")
            ops =
              KubernetesAdapterOps
                context
                (unstamped (\_ -> pure (KubernetesAbsent (contentDigest "absent"))))
                (\_ -> pure AdapterEffectCompleted)
            operation =
              PlannedOperation
                (ok (mkOperationId "op-auth-backend"))
                CreateResource
                KubernetesExecutor
                (resourceId :| [])
                (contentDigest "backend-map")
                []
                Idempotent
            adapter = mkKubernetesAdapter (Map.singleton resourceId (resource, native)) ops
        _ <- adapterPrepare adapter operation >>= expectRight
        changed <-
          either
            (assertFailure . T.unpack)
            pure
            ( renderBackendMapNative
                [BackendEntry (ok (mkName "sample.example.test")) "https://foreign.example.test" ProtectedBackend Nothing]
            )
        let badAdapter = mkKubernetesAdapter (Map.singleton resourceId (resource, changed)) ops
        rejected <- adapterPrepare badAdapter operation
        assertBool
          "changed backend bytes passed typed contribution binding"
          ( case rejected of
              Left _ -> True
              Right _ -> False
          )
    , testCase "portal contribution binds Shomei settings and rejects changed native bytes" $ do
        (authBundle, _) <- compileAuth fixture >>= expectRight
        let authScope = ok (mkScopeDeclaration fixtureOwner [authBundle])
            appOwner = ok (mkScopeId Application "portal")
            portal =
              RegisterBackend
                fixtureOwner
                fixtureCluster
                (ok (mkName "login.example.test"))
                "http://shomei.nagare-system.svc.cluster.local"
                PortalBackend
                (ok (mkLogicalKey "route"))
                Nothing
            appScope = ok (mkScopeDeclaration appOwner [ResourceBundle [] [] [] [portal] [] []])
            effective = ok (composedDeclarations (Map.fromList [(fixtureOwner, authScope), (appOwner, appScope)]))
        [(resourceId, (resource, native))] <- pure (Map.toList (ok (compileContributedShomeiSettings effective)))
        resourceId @?= shomeiSettingsResourceId fixtureOwner
        expected <-
          either
            (assertFailure . T.unpack)
            pure
            ( renderShomeiSettingsNative
                (ok (mkName "example.test"))
                (Just (ok (mkName "login.example.test")))
            )
        native @?= expected
        assertBool
          "portal origin missing from reviewed Shomei settings"
          (BC.isInfixOf "https://login.example.test" native)
        let context = ok (mkContextId "shomei-settings-test")
            ops =
              KubernetesAdapterOps
                context
                (unstamped (\_ -> pure (KubernetesAbsent (contentDigest "absent"))))
                (\_ -> pure AdapterEffectCompleted)
            operation =
              PlannedOperation
                (ok (mkOperationId "op-shomei-settings"))
                CreateResource
                KubernetesExecutor
                (resourceId :| [])
                (contentDigest "shomei-settings")
                []
                Idempotent
        _ <-
          adapterPrepare
            (mkKubernetesAdapter (Map.singleton resourceId (resource, native)) ops)
            operation
            >>= expectRight
        changed <-
          either
            (assertFailure . T.unpack)
            pure
            ( renderShomeiSettingsNative
                (ok (mkName "example.test"))
                Nothing
            )
        rejected <-
          adapterPrepare
            ( mkKubernetesAdapter
                (Map.singleton resourceId (resource, changed))
                ops
            )
            operation
        assertBool
          "changed Shomei settings passed typed contribution binding"
          (case rejected of Left _ -> True; Right _ -> False)
    , testCase "complete auth scope includes its typed database bundles" $ do
        let database service =
              Database
                (ok (mkDatabaseName (service <> "-db")))
                Nothing
                Postgres
                (defaultEngineVersion Postgres)
                (ok (Dsl.mkNamespace "nagare-system"))
                (ok (Dsl.mkQuantity "5Gi"))
                Nothing
                Dsl.Retain
                defaultClickHouseServer
            recovery =
              RecoveryIntent
                (ok (mkName "backup"))
                (mkSecretRef (ok (mkName "db-password")) (ok (mkName "v1")) :| [])
            direct service =
              DatabaseDirectInput
                (database service)
                fixtureOwner
                fixtureCluster
                (Just namespaceId)
                recovery
                (SourceLocation "auth-fixture" service)
            dbId service = ok (databaseResourceId fixtureOwner (ok (mkName "statefulset")) (database service))
            input =
              fixture
                { authDatabasePrerequisites =
                    Map.fromList
                      [("shomei", dbId "shomei"), ("en", dbId "en")]
                }
            backends =
              [ (service, direct service, (DatabaseBackupTarget (GcsBackend "project" "bucket") HourlyRecoveryPoint))
              | service <- ["shomei", "en"]
              ]
        (scope, native) <- compileAuthComponent input backends >>= expectRight
        length (scopeBundles scope) @?= 3
        assertBool "complete auth scope omitted its databases" (Map.size native > 20)
    , testCase "auth databases and workloads compose after the pinned cluster foundation" $ do
        let foundation =
              FoundationInput
                (ok (mkScopeId Platform "foundation"))
                fixtureCluster
                "../../cluster/bootstrap/job-runs/resourcequota.yaml"
                []
            sharedNamespace = foundationNamespaceId foundation (ok (mkName "nagare-system"))
            database service =
              Database
                (ok (mkDatabaseName (service <> "-db")))
                Nothing
                Postgres
                (defaultEngineVersion Postgres)
                (ok (Dsl.mkNamespace "nagare-system"))
                (ok (Dsl.mkQuantity "5Gi"))
                Nothing
                Dsl.Retain
                defaultClickHouseServer
            recovery =
              RecoveryIntent
                (ok (mkName "backup"))
                (mkSecretRef (ok (mkName "db-password")) (ok (mkName "v1")) :| [])
            direct service =
              DatabaseDirectInput
                (database service)
                fixtureOwner
                fixtureCluster
                (Just sharedNamespace)
                recovery
                (SourceLocation "auth-fixture" service)
            dbId service = ok (databaseResourceId fixtureOwner (ok (mkName "statefulset")) (database service))
            auth =
              fixture
                { authNamespace = sharedNamespace
                , authDatabasePrerequisites = Map.fromList [(service, dbId service) | service <- ["shomei", "en"]]
                }
            backends =
              [ (service, direct service, (DatabaseBackupTarget (GcsBackend "project" "bucket") HourlyRecoveryPoint))
              | service <- ["shomei", "en"]
              ]
            bootstrap = BootstrapInput foundation Nothing (pinnedUpstreamInputs fixtureCluster "../..") []
            binding = ContextBinding (ok (mkContextId "fixture")) (ok (mkName "project"))
            snapshot = ok (mkScopeSnapshot binding Map.empty Map.empty)
        (candidate, native) <- compileBootstrapWithAuth snapshot bootstrap auth backends >>= expectRight
        Map.size (inventoryScopes (candidateInventory candidate)) @?= 6
        assertBool "auth bootstrap omitted direct native members" (Map.size native > 130)
        let sharedAuth =
              [ resource
              | Managed resource <- inventoryDeclarations (candidateInventory candidate)
              , resource ^. #identity
                  `elem` [ backendMapResourceId fixtureOwner
                         , shomeiSettingsResourceId fixtureOwner
                         ]
              ]
        length sharedAuth @?= 2
        assertBool
          "shared auth ConfigMaps can run before their foundation Namespace"
          (all (elem (OrderedAfter sharedNamespace) . (^. #dependencies)) sharedAuth)
    , testCase "packaged auth supplies complete database inputs and refuses mutable images" $ do
        let foundation =
              FoundationInput
                (ok (mkScopeId Platform "foundation"))
                fixtureCluster
                "../../cluster/bootstrap/job-runs/resourcequota.yaml"
                []
            backend = (DatabaseBackupTarget (GcsBackend "project" "bucket") HourlyRecoveryPoint)
            pinned = authImages fixture
        (auth, databases) <-
          expectRight
            ( packagedAuthInputs
                "../.."
                foundation
                CloudAuth
                "example.test"
                pinned
                backend
            )
        length databases @?= 2
        authNamespace auth @?= foundationNamespaceId foundation (ok (mkName "nagare-system"))
        (scope, native) <-
          compilePackagedAuth
            "../.."
            foundation
            CloudAuth
            "example.test"
            pinned
            backend
            >>= expectRight
        length (scopeBundles scope) @?= 3
        assertBool "packaged auth native database members are missing" (Map.size native > 20)
        invalid <-
          compilePackagedAuth
            "../.."
            foundation
            CloudAuth
            "example.test"
            (Map.insert "en" (explicitSelection "registry.example.test/en:mutable") pinned)
            backend
        assertBool "mutable auth image was accepted" (case invalid of Left _ -> True; Right _ -> False)
    , testCase "local MinIO transport compiles as an owned scope" $ do
        let foundation =
              FoundationInput
                (ok (mkScopeId Platform "foundation"))
                fixtureCluster
                "../../cluster/bootstrap/job-runs/resourcequota.yaml"
                []
            store =
              MinioRef
                "http://minio.nagare-system.svc.cluster.local:9000"
                "nagare-backups"
                "nagare-minio-credentials"
        (scope, native) <- compileLocalObjectStore "../.." foundation store fixtureMinioImages >>= expectRight
        Map.size native @?= 6
        -- F41: the bucket survives a pod or node restart on a local-path claim.
        let member kind name = [(resource, bytes) | (resource, bytes) <- Map.elems native, case resource ^. #address of Kubernetes _ _ k _ n -> nameText k == kind && nameText n == name; _ -> False]
        case (member "persistentvolumeclaim" "minio-data", member "deployment" "minio") of
          ([(claim, claimBytes)], [(server, serverBytes)]) -> do
            assertBool "MinIO claim is not on local-path" (BC.isInfixOf "\"storageClassName\":\"local-path\"" claimBytes)
            assertBool "MinIO does not mount its claim" (BC.isInfixOf "\"claimName\":\"minio-data\"" serverBytes && not (BC.isInfixOf "emptyDir" serverBytes))
            assertBool "MinIO starts before its claim exists" (OrderedAfter (claim ^. #identity) `elem` (server ^. #dependencies))
          other -> assertFailure ("MinIO claim or Deployment missing: " <> show (length (fst other), length (snd other)))
        forM_ [fixtureMinioImages ^. #server, fixtureMinioImages ^. #client] $ \image ->
          assertBool
            "reviewed local object-store image differs from the selected digest"
            (any (BC.isInfixOf (TE.encodeUtf8 image) . snd) (Map.elems native))
        assertBool
          "a dead quay.io MinIO image reached the reviewed bytes"
          (not (any (BC.isInfixOf "quay.io/minio" . snd) (Map.elems native)))
        let credentials =
              [ (resource, bytes)
              | (resource, bytes) <- Map.elems native
              , case resource ^. #address of
                  Kubernetes _ "" kind _ name ->
                    nameText kind == "secret" && nameText name == "nagare-minio-credentials"
                  _ -> False
              ]
        length credentials @?= 2
        assertBool
          "fixed MinIO credential leaked into reviewed native bytes"
          (all (not . BC.isInfixOf "minioadmin" . snd) credentials)
        let primary =
              [ (resource, bytes)
              | (resource, bytes) <- credentials
              , case resource ^. #address of
                  Kubernetes _ _ _ (Just namespaceName) _ -> nameText namespaceName == "nagare-system"
                  _ -> False
              ]
        [(primaryResource, primaryBytes)] <- pure primary
        let config =
              KubernetesRuntimeConfig
                (ok (mkContextId "local-minio-fixture"))
                "unused"
                (pure (Right ()))
        materialized <-
          materializeLocalObjectStoreCredentialWith
            (pure (Left "primary credential must not read Kubernetes"))
            config
            (TE.decodeUtf8 primaryBytes)
            >>= either (assertFailure . T.unpack) pure
        let reviewed = eitherDecodeStrict primaryBytes :: Either String Value
            created = eitherDecodeStrict (TE.encodeUtf8 materialized) :: Either String Value
        credentialDataMatches
          (either (error . show) id reviewed)
          (either (error . show) id created)
          @?= True
        let source =
              object
                [ "apiVersion" .= ("v1" :: T.Text)
                , "kind" .= ("Secret" :: T.Text)
                , "type" .= ("Opaque" :: T.Text)
                , "metadata"
                    .= object
                      [ "name" .= ("nagare-minio-credentials" :: T.Text)
                      , "namespace" .= ("nagare-system" :: T.Text)
                      , "annotations"
                          .= object
                            [ "nagare.dev/context-id" .= contextIdText (runtimeContext config)
                            , "nagare.dev/resource-id" .= resourceIdText (primaryResource ^. #identity)
                            , "nagare.dev/minio-credential-template" .= ("v1" :: T.Text)
                            ]
                      ]
                , "data"
                    .= object
                      [ "AWS_ACCESS_KEY_ID" .= ("dXNlcg==" :: T.Text)
                      , "AWS_SECRET_ACCESS_KEY" .= ("cGFzcw==" :: T.Text)
                      ]
                ]
        assertBool
          "owned MinIO source Secret was rejected"
          ( case minioSourceData config (resourceIdText (primaryResource ^. #identity)) source of
              Right _ -> True
              Left _ -> False
          )
        assertBool
          "foreign MinIO source identity was accepted"
          ( case minioSourceData config "foreign-resource" source of
              Left _ -> True
              Right _ -> False
          )
        let personal =
              [ bytes
              | (resource, bytes) <- credentials
              , case resource ^. #address of
                  Kubernetes _ _ _ (Just namespaceName) _ -> nameText namespaceName == "personal"
                  _ -> False
              ]
        [personalBytes] <- pure personal
        let fetch = pure (Right (ExitSuccess, T.unpack (TE.decodeUtf8 (LBS.toStrict (encode source))), ""))
        copied <-
          materializeLocalObjectStoreCredentialWith fetch config (TE.decodeUtf8 personalBytes)
            >>= either (assertFailure . T.unpack) pure
        case eitherDecodeStrict (TE.encodeUtf8 copied) of
          Right (Object fields) ->
            KM.lookup "data" fields @?= case source of
              Object sourceFields -> KM.lookup "data" sourceFields
              _ -> Nothing
          other -> assertFailure ("copied MinIO credential is malformed: " <> show other)
        selected <- lookupEnv "NAGARE_EP147_TEST_CONTEXT"
        case selected of
          Nothing -> pure ()
          Just selectedContext -> do
            assertBool
              "refusing a non-disposable Kubernetes context"
              ("k3d-nagare-inventory-" `T.isPrefixOf` T.pack selectedContext)
            let kubectl args input =
                  readProcessWithExitCode
                    "kubectl"
                    (["--context", selectedContext] <> args)
                    input
                liveConfig = config {runtimeKubectlContext = T.pack selectedContext}
            forM_ ["nagare-system", "personal"] $ \namespaceName -> do
              (existingCode, existingNamespace, _) <-
                kubectl
                  ["get", "namespace", namespaceName, "-o", "name", "--ignore-not-found"]
                  ""
              existingCode @?= ExitSuccess
              assertBool "disposable test namespace is already in use" (null existingNamespace)
            (namespaceCode, _, namespaceError) <- kubectl ["create", "namespace", "nagare-system"] ""
            assertBool namespaceError (namespaceCode == ExitSuccess)
            ( do
                (personalCode, _, personalError) <- kubectl ["create", "namespace", "personal"] ""
                assertBool personalError (personalCode == ExitSuccess)
                let specifications = Map.fromList [(resource ^. #identity, (resource, bytes)) | (resource, bytes) <- credentials]
                    adapter = mkKubernetesAdapter specifications (mkKubernetesRuntimeOps liveConfig specifications)
                    createSecret rid = do
                      let operationName =
                            if rid == primaryResource ^. #identity
                              then "op-minio-primary"
                              else "op-minio-copy"
                          operation =
                            PlannedOperation
                              (ok (mkOperationId operationName))
                              CreateResource
                              KubernetesExecutor
                              (rid :| [])
                              (contentDigest "local-minio-secret")
                              []
                              Idempotent
                      prepared <- adapterPrepare adapter operation >>= expectRight
                      adapterPreflight adapter operation prepared >>= expectRight
                      adapterExecute adapter operation prepared >>= (@?= AdapterEffectCompleted)
                      _ <- adapterVerify adapter operation prepared >>= expectRight
                      pure ()
                createSecret (primaryResource ^. #identity)
                case [ (resource, bytes)
                     | (resource, bytes) <- credentials
                     , case resource ^. #address of
                         Kubernetes _ _ _ (Just namespaceName) _ -> nameText namespaceName == "personal"
                         _ -> False
                     ] of
                  [(personalResource, _)] -> createSecret (personalResource ^. #identity)
                  _ -> assertFailure "personal MinIO Secret is missing"
                (primaryCode, primaryOutput, primaryError) <-
                  kubectl
                    ["get", "secret", "nagare-minio-credentials", "-n", "nagare-system", "-o", "json"]
                    ""
                assertBool primaryError (primaryCode == ExitSuccess)
                (copyCode, copyOutput, copyError) <-
                  kubectl
                    ["get", "secret", "nagare-minio-credentials", "-n", "personal", "-o", "json"]
                    ""
                assertBool copyError (copyCode == ExitSuccess)
                let observedData body = case eitherDecodeStrict (BC.pack body) of
                      Right (Object fields) -> KM.lookup "data" fields
                      _ -> Nothing
                observedData copyOutput @?= observedData primaryOutput
              )
              `finally` do
                _ <- kubectl ["delete", "namespace", "nagare-system", "personal", "--wait=false"] ""
                pure ()
        assertBool
          "personal MinIO Secret lacks a dependency on generated primary"
          ( any
              ( \(resource, bytes) -> case resource ^. #address of
                  Kubernetes _ "" kind (Just namespaceName) _ ->
                    nameText kind == "secret"
                      && nameText namespaceName == "personal"
                      && OrderedAfter (primaryResource ^. #identity) `elem` resource ^. #dependencies
                      && BC.isInfixOf (BC.pack (T.unpack (resourceIdText (primaryResource ^. #identity)))) bytes
                  _ -> False
              )
              credentials
          )
        assertBool
          "MinIO scope omitted the bucket Job"
          ( any
              ( \(resource, _) -> case resource ^. #address of
                  Kubernetes _ "batch" kind _ name -> nameText kind == "job" && nameText name == "minio-make-bucket"
                  _ -> False
              )
              (Map.elems native)
          )
        length (scopeBundles scope) @?= 1
        changed <-
          compileLocalObjectStore
            "../.."
            foundation
            (store {bucket = "wrong-bucket"})
            fixtureMinioImages
        assertBool "local object-store profile mismatch was accepted" (case changed of Left _ -> True; Right _ -> False)
    , testCase "a local bootstrap binds the published MinIO images by default and refuses the dead quay.io default (EP-183 M1)" $ do
        let published repository tag = pure (Right (lookup (repository, tag) registry))
            registry =
              [ (("nagare-minio", "release-2025-09-07-arm64"), "sha256:" <> T.replicate 64 "1")
              , (("nagare-mc", "release-2025-08-13-arm64"), "sha256:" <> T.replicate 64 "2")
              ]
            empty _ _ = pure (Right Nothing)
            refusedNaming result = case result of
              Left reason -> assertBool (T.unpack reason) ("scripts/publish-local-minio-images.sh" `T.isInfixOf` reason)
              Right images -> assertFailure ("selected " <> show images)
        selectLocalMinioImages published "linux/arm64" Nothing Nothing
          >>= (@?= Right (LocalMinioImages ("k3d-registry.localhost:5000/nagare-minio@sha256:" <> T.replicate 64 "1") ("k3d-registry.localhost:5000/nagare-mc@sha256:" <> T.replicate 64 "2")))
        selectLocalMinioImages empty "linux/arm64" Nothing Nothing >>= refusedNaming
        selectLocalMinioImages published "linux/amd64" Nothing Nothing >>= refusedNaming
        selectLocalMinioImages
          empty
          "linux/arm64"
          (Just "quay.io/minio/minio@sha256:14cea493d9a34af32f524e538b8346cf79f3321eff8e708c1e2960462bd8936e")
          (Just "quay.io/minio/mc@sha256:a7fe349ef4bd8521fb8497f55c6042871b2ae640607cf99d9bede5e9bdf11727")
          >>= refusedNaming
        selectLocalMinioImages empty "linux/arm64" (Just (fixtureMinioImages ^. #server)) (Just (fixtureMinioImages ^. #client))
          >>= (@?= Right fixtureMinioImages)
        selectLocalMinioImages empty "linux/arm64" (Just (fixtureMinioImages ^. #server)) Nothing
          >>= \case
            Left _ -> pure ()
            Right images -> assertFailure ("one override selected " <> show images)
        selectLocalMinioImages empty "linux/arm64" (Just "k3d-registry.localhost:5000/nagare-minio:latest") (Just (fixtureMinioImages ^. #client))
          >>= \case
            Left _ -> pure ()
            Right images -> assertFailure ("a mutable tag was selected: " <> show images)
    , testCase "local auth backup waits for the owned MinIO bucket" $ do
        let observabilityInputs = pinnedObservabilityInputs fixtureCluster "../.." "v1.32.0"
            foundation =
              FoundationInput
                (ok (mkScopeId Platform "foundation"))
                fixtureCluster
                "../../cluster/bootstrap/job-runs/resourcequota.yaml"
                (map packagedOwner observabilityInputs)
            store =
              MinioRef
                "http://minio.nagare-system.svc.cluster.local:9000"
                "nagare-backups"
                "nagare-minio-credentials"
            backend = DatabaseBackupTarget (MinioBackend store) HourlyRecoveryPoint
            binding = ContextBinding (ok (mkContextId "local-auth-fixture")) (ok (mkName "project"))
            snapshot = ok (mkScopeSnapshot binding Map.empty Map.empty)
        rawUpstream <-
          configuredUpstreamInputsWithIssuer
            fixtureCluster
            "../.."
            "example.test"
            "registry.example.test"
            LocalIssuer
            >>= expectRight
        (controllerScope, controllerImage, publication) <-
          expectRight
            ( controllerImageDeclaration
                "registry.example.test"
                (ok (mkContentDigest (T.replicate 64 "a")))
                (ok (mkContentDigest (T.replicate 64 "b")))
            )
        upstream <-
          either
            (assertFailure . T.unpack)
            pure
            (bindNetCertManagerControllerImage fixtureCluster controllerImage publication rawUpstream)
        let bootstrap = BootstrapInput foundation Nothing upstream [controllerScope]
        (localScope, localNative) <- compileLocalObjectStore "../.." foundation store fixtureMinioImages >>= expectRight
        let bucketJobs =
              [ resource ^. #identity
              | (resource, _) <- Map.elems localNative
              , case resource ^. #address of
                  Kubernetes _ "batch" kind _ name -> nameText kind == "job" && nameText name == "minio-make-bucket"
                  _ -> False
              ]
        [bucketJob] <- pure bucketJobs
        (auth, databases) <-
          expectRight
            ( packagedAuthInputs
                "../.."
                foundation
                LocalAuth
                "example.test"
                (authImages fixture)
                backend
            )
        (candidate, _) <-
          compileBootstrapWithAuthAndScopes
            snapshot
            bootstrap
            auth {authExtraPrerequisites = [bucketJob]}
            databases
            [localScope]
            >>= expectRight
        (secretScope, _, secretIds) <-
          compileObservabilitySecrets
            foundation
            [
              ( SourceLocation "fixture:grafana" "Secret"
              , object
                  [ "apiVersion" .= ("v1" :: T.Text)
                  , "kind" .= ("Secret" :: T.Text)
                  , "metadata"
                      .= object
                        [ "name" .= ("grafana-admin" :: T.Text)
                        , "namespace" .= ("monitoring" :: T.Text)
                        ]
                  , "stringData"
                      .= object
                        [ "admin-user" .= ("admin" :: T.Text)
                        , "admin-password" .= ("fixture-canary" :: T.Text)
                        ]
                  ]
              )
            ]
            >>= expectRight
        let orderedObservability = case observabilityInputs of
              firstRelease : rest ->
                firstRelease
                  { packagedDependencies = map OrderedAfter secretIds <> packagedDependencies firstRelease
                  }
                  : rest
              [] -> []
        (observability, _) <-
          compilePinnedObservability
            (foundationOwner foundation)
            orderedObservability
            >>= expectRight
        let metricsId = case observabilityInputs of
              firstRelease : _ -> packagedReleaseId firstRelease
              [] -> error "pinned metrics release disappeared"
        (extras, _) <-
          compileObservabilityExtras
            "../.."
            foundation
            metricsId
            >>= expectRight
        complete <-
          expectRight
            ( composeInventory
                snapshot
                ( candidateChanges candidate
                    <> ( case observability of
                           firstScope : rest ->
                             ReplaceScope firstScope
                               :| (map ReplaceScope rest <> [ReplaceScope extras, ReplaceScope secretScope])
                           [] -> error "observability scopes disappeared"
                       )
                )
            )
        Map.size (inventoryScopes (candidateInventory complete)) @?= 16
        let marker =
              object
                [ "apiVersion" .= ("v1" :: T.Text)
                , "kind" .= ("ConfigMap" :: T.Text)
                , "metadata"
                    .= object
                      [ "name" .= ("nagare-platform-version" :: T.Text)
                      , "namespace" .= ("nagare-system" :: T.Text)
                      ]
                , "data" .= object ["version" .= ("0.4.0" :: T.Text)]
                ]
        (stampScope, stampNative) <- expectRight (compileBootstrapStamp fixtureCluster marker complete)
        stamped <-
          expectRight
            ( composeInventory
                snapshot
                ( candidateChanges complete
                    <> (ReplaceScope stampScope :| [])
                )
            )
        Map.size (inventoryScopes (candidateInventory stamped)) @?= 17
        assertBool
          "local bootstrap included the cloud-only cache"
          ( Map.notMember (ok (mkScopeId Platform "cache")) (inventoryScopes (candidateInventory stamped))
              && Map.notMember (ok (mkScopeId Platform "cache-image")) (inventoryScopes (candidateInventory stamped))
          )
        historyStore <- newMemoryStore
        _ <- initializeStore historyStore binding "local-bootstrap" >>= expectRight
        history <- loadInventoryHistory historyStore >>= expectRight
        let required = requiredResources (observationRequirements stamped history)
            observed =
              ok
                ( observationSet
                    [ (resource, ConfirmedAbsent (contentDigest "absent"))
                    | resource <- Set.toAscList required
                    ]
                )
            operations = proposalOperations (ok (planChanges stamped noLifecycleDecisions history observed))
            markerOperations =
              [ operation
              | operation <- operations
              , any (`elem` Map.keys stampNative) (plannedResources operation)
              ]
        case markerOperations of
          [operation] ->
            Set.fromList (plannedDependencies operation)
              @?= Set.fromList
                [ plannedOperationId other
                | other <- operations
                , plannedOperationId other /= plannedOperationId operation
                ]
          other -> assertFailure ("expected one final local marker operation, got " <> show other)
    ]

fixture :: AuthInput
fixture =
  AuthInput
    fixtureOwner
    fixtureCluster
    namespaceId
    "../.."
    images
    "example.test"
    (Map.fromList [("en", dbId "en"), ("shomei", dbId "shomei")])
    []
    Map.empty
    CloudAuth
    Nothing
    []
    Nothing
  where
    images =
      Map.fromList
        [ (name, explicitSelection ("registry.example.test/" <> name <> "@sha256:" <> digest))
        | name <- ["en", "shomei", "nagare-access"]
        ]
    digest = mconcat (replicate 64 "a")
    dbId name = mintResourceId fixtureOwner (ok (mkLogicalKey name)) (ok (mkName "database"))

fixtureOwner :: ScopeId
fixtureOwner = ok (mkScopeId Platform "auth")

fixtureCluster :: ResourceId
fixtureCluster = mintResourceId fixtureOwner (ok (mkLogicalKey "cluster")) (ok (mkName "cluster"))

namespaceId :: ResourceId
namespaceId = mintResourceId fixtureOwner (ok (mkLogicalKey "foundation")) (ok (mkName "namespace-nagare-system"))

ok :: (Show e) => Either e a -> a
ok = either (error . show) id

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (\err -> assertFailure (show err) >> pure (error "unreachable")) pure

-- | Local MinIO images as `scripts/publish-local-minio-images.sh` publishes
-- them: exact digests in the context's k3d registry.
fixtureMinioImages :: LocalMinioImages
fixtureMinioImages =
  LocalMinioImages
    ("k3d-registry.localhost:5000/nagare-minio@sha256:" <> T.replicate 64 "a")
    ("k3d-registry.localhost:5000/nagare-mc@sha256:" <> T.replicate 64 "b")
