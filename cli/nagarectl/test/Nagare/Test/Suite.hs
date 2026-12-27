{-# OPTIONS_GHC -Werror=unused-imports #-}

-- | Suite responsibilities; internal implementation behind Nagare.Test.
module Nagare.Test.Suite
  ( main
  )
where

import AccessCheckSpec (accessCheckTests)
import AccessGrantsSpec (accessGrantsTests)
import AccessResolveSpec (accessResolveTests)
import AccessRouteRefreshSpec (accessRouteRefreshTests)
import AppDatabaseCredentialSpec (appDatabaseCredentialTests)
import AppDatabasePrivilegeSpec (appDatabasePrivilegeTests)
import AppDatabaseRestartSpec (appDatabaseRestartTests)
import AppDatabaseScheduleSpec (appDatabaseScheduleTests)
import AppDatabaseSpec (appDatabaseTests)
import AppDatabaseSqlSpec (appDatabaseSqlTests)
import AppDatabaseTaskSpec (appDatabaseTaskTests)
import AppDatabaseWorldSpec (appDatabaseWorldTests)
import AppDeploySpec (appDeployTests)
import AppOwnedDatabaseSpec (appOwnedDatabaseTests)
import BackupReaderStreamSpec (backupReaderStreamTests)
import BucketCloudAccessSpec (bucketCloudAccessTests)
import BucketCloudScopeSpec (bucketCloudScopeTests)
import CertificateMigrationSpec (certificateMigrationTests)
import ContentDomainContextSpec (contentDomainContextTests)
import ContentRouteSpec (contentRouteTests)
import CsiCloudAccessSpec (csiCloudAccessTests)
import CsiSnapshotsSpec (csiSnapshotsTests)
import CsiVolumeSpec (csiVolumeTests)
import Data.ByteString qualified as BS
import DataFenceSpec (dataFenceTests)
import DomainBindingSpec (domainBindingTests)
import EventsBackupSpec (eventsBackupTests)
import EventsChangeSpec (eventsChangeTests)
import EventsDeliverySpec (eventsDeliveryTests)
import EventsDeploymentSpec (eventsDeploymentTests)
import EventsScheduleHistorySpec (eventsScheduleHistoryTests)
import EventsSourceSpec (eventsSourceTests)
import EventsStoreSpec (eventsStoreTests)
import ForgeProofSpec (forgeProofTests)
import HostSpec (hostTests)
import InventoryAccessSessionSpec (inventoryAccessSessionTests)
import InventoryAccessSpec (inventoryAccessTests)
import InventoryActionPublicationSpec (inventoryActionPublicationTests)
import InventoryApplicationSpec (inventoryApplicationTests)
import InventoryApplicationUpdateRecoverySpec
import InventoryArtifactSpec (inventoryArtifactTests)
import InventoryAuthIssuerSpec (inventoryAuthIssuerTests)
import InventoryAuthSpec (inventoryAuthTests)
import InventoryAuthTenantsSpec (inventoryAuthTenantsTests)
import InventoryBaseMoveRoutesSpec (inventoryBaseMoveRoutesTests)
import InventoryCacheSpec (inventoryCacheTests)
import InventoryCdnSpec (inventoryCdnTests)
import InventoryCloseSpec (inventoryCloseTests)
import InventoryCloudCollectionSpec (cloudCollectionTests)
import InventoryCloudSpec (inventoryCloudTests)
import InventoryCompanionCollectionSpec (inventoryCompanionCollectionTests)
import InventoryContributionRetirementSpec (inventoryContributionRetirementTests)
import InventoryControllerCollectionSpec (controllerCollectionTests)
import InventoryCsiSnapshotSpec (inventoryCsiSnapshotTests)
import InventoryEffectfulCollectionSpec (inventoryEffectfulCollectionTests, runCollectionResumeProbe)
import InventoryEffectfulSpec (inventoryEffectfulTests, runEffectfulResumeProbe)
import InventoryEnTenantsSpec (inventoryEnTenantsTests)
import InventoryFoundationSpec (inventoryFoundationTests)
import InventoryGcloudAuthSpec (inventoryGcloudAuthTests)
import InventoryGogolSpec (inventoryGogolTests)
import InventoryHookPodsSpec (inventoryHookPodsTests)
import InventoryHostSpec (inventoryHostTests)
import InventoryImmutableReadSpec (inventoryImmutableReadTests)
import InventoryIncarnationSpec (inventoryIncarnationTests)
import InventoryIntegrationSpec (inventoryIntegrationTests)
import InventoryJournalHeadAdvanceSpec (inventoryJournalHeadAdvanceTests)
import InventoryKindSemanticsSpec (inventoryKindSemanticsTests)
import InventoryKindTotalitySpec (inventoryKindTotalityTests)
import InventoryKnativeServiceUpdateSpec (knativeServiceUpdateTests)
import InventoryKubernetesFieldTakeoverSpec (kubernetesFieldTakeoverTests)
import InventoryKubernetesFieldsSpec (inventoryKubernetesFieldsTests)
import InventoryKubernetesReadinessSpec (inventoryKubernetesReadinessTests)
import InventoryKubernetesRecoverySpec (inventoryKubernetesRecoveryTests)
import InventoryKubernetesSpec (inventoryKubernetesTests)
import InventoryKubernetesTerminatingSpec (inventoryKubernetesTerminatingTests)
import InventoryLandedUpdateStopSpec (inventoryLandedUpdateStopTests)
import InventoryLifecycleSpec (inventoryLifecycleTests)
import InventoryMaintenanceSpec (inventoryMaintenanceTests)
import InventoryMigrationSpec (inventoryMigrationTests)
import InventoryNativeCollectionSpec (nativeCollectionTests)
import InventoryObjectOpsSpec (inventoryObjectOpsTests)
import InventoryObservabilitySpec (inventoryObservabilityTests)
import InventoryObservationSpec (inventoryObservationTests)
import InventoryPreviewRecoverySpec (inventoryPreviewRecoveryTests)
import InventoryPublicationSpec (inventoryPublicationTests)
import InventoryReadinessAwaitSpec (inventoryReadinessAwaitTests)
import InventoryRecoveryModelSpec (inventoryRecoveryModelTests)
import InventoryRedisRestoreRecoverySpec
import InventoryRefusedPreflightRecoverySpec
import InventoryRenameCommandSpec (inventoryPostgresRenameTests, inventoryRenameCommandTests)
import InventoryRenameRecoveryModelSpec (inventoryRenameRecoveryModelTests)
import InventoryServiceStoreSpec (inventoryServiceStoreTests)
import InventorySettleSpec (inventorySettleTests)
import InventorySpec (inventoryTests)
import InventoryStatusSpec (inventoryStatusTests)
import InventoryStoreOnceSpec (inventoryStoreOnceTests)
import InventoryStuckPodSpec (inventoryStuckPodTests)
import InventoryTransactionSpec
  ( inventoryTransactionTests
  , runInventoryLockHoldProbe
  , runInventoryLockProbe
  )
import InventoryTransferScriptSpec (inventoryTransferScriptTests)
import InventoryUpstreamSpec (inventoryUpstreamTests)
import InventoryVolumeRestorePinSpec (inventoryVolumeRestorePinTests)
import InventoryWorldConformanceSpec (inventoryWorldConformanceTests)
import InventoryWorldFaultsSpec (inventoryWorldFaultsTests)
import KeySetBindingSpec (keySetBindingTests)
import KeySetRotationSpec (keySetRotationTests)
import KeySetRotatorSpec (keySetRotatorTests)
import KeySetSpec (keySetTests)
import KeySetWorldSpec (keySetWorldTests)
import LifecycleCredentialSpec (lifecycleCredentialTests)
import ManagedEnvScopeSpec (managedEnvScopeTests)
import Nagare.Dsl.Prelude ()
import Nagare.Test.Application (appTests, deploymentsTests)
import Nagare.Test.Backend
  ( backupProjectTests
  , gcsJobHostAliasesTests
  , storeBackendModeTests
  )
import Nagare.Test.BackupRestore (backupRestoreTests)
import Nagare.Test.Broker (brokerConnectionEnvTests, brokerTests)
import Nagare.Test.Build (buildModeTests)
import Nagare.Test.Cdn
  ( cdnProvisionTests
  , cdnStatusTests
  , cloudflareTests
  )
import Nagare.Test.Cluster (certificatePolicyTests, clusterGuardTests, namespaceTests)
import Nagare.Test.Context
  ( contextGuardTests
  , contextResolutionTests
  , modeResolutionTests
  , targetProfileTests
  )
import Nagare.Test.ContextBaseMove (contextBaseMoveTests)
import Nagare.Test.ContextBaseMoveRun (contextBaseMoveRunTests)
import Nagare.Test.ContextMove (contextMoveTests)
import Nagare.Test.ContextMoveChecks (contextMoveChecksTests)
import Nagare.Test.ContextMoveReview (contextMoveReviewTests)
import Nagare.Test.ContextMoveStore (contextMoveStoreTests)
import Nagare.Test.Contract (contractTests)
import Nagare.Test.Database (connectionEnvTests, databaseTests)
import Nagare.Test.Delegation (delegationTests)
import Nagare.Test.DeployerAccess (deployerAccessTests)
import Nagare.Test.DeployerCloudAccess (deployerCloudAccessTests)
import Nagare.Test.DeployerCredentials (deployerCredentialsTests)
import Nagare.Test.Domains (certificateChainTests, domainsTests)
import Nagare.Test.Environment
  ( buildArgsTests
  , dotenvTests
  , envStoreTests
  , generatedEnvTests
  , previewOverlayTests
  , reconcileModeTests
  , renderDemonstrationTests
  )
import Nagare.Test.Gcp (adcTests)
import Nagare.Test.GhcEnvironment (ghcEnvTests)
import Nagare.Test.Image (dockerAuthPlanTests, qualifyImageTests)
import Nagare.Test.Infrastructure (infraPlanTests)
import Nagare.Test.Init (initTests)
import Nagare.Test.Operations (cleanupTests, doctorTests, opsTests)
import Nagare.Test.Pulumi (pulumiBackendBootstrapTests)
import Nagare.Test.S3Store (s3StoreTests)
import Nagare.Test.Server (serverBuildTests)
import Nagare.Test.Shards (runSharded)
import Nagare.Test.SiteInventory (staticInventoryTests)
import Nagare.Test.Static (prepareTests, previewTests, releaseTests, staticImageTests)
import Nagare.Test.Storage (storageDiscoverTests, storageSnapshotTests, volumeArchiveTests)
import Nagare.Test.Task (taskDiscoverTests, taskResolveTests, taskRunTests)
import Nagare.Test.Version (versionTests)
import Nagare.Test.Webhook (webhookTests)
import ObjectBucketBindingSpec (objectBucketBindingTests)
import ObjectBucketSpec (objectBucketTests)
import ObjectBucketWorldSpec (objectBucketWorldTests)
import PlatformCutoverSpec (platformCutoverTests)
import PlatformSpec (platformTests)
import PlatformTransitionSpec (platformTransitionTests)
import PlatformVersionsSpec (platformVersionsTests)
import RecordedSiteSpec (recordedSiteTests, runRecordedSitesFixture)
import ReleaseOnlyHookSpec (releaseOnlyHookTests)
import ReleaseOnlyHookWorldSpec (releaseOnlyHookWorldTests)
import System.Environment (lookupEnv)
import System.Exit (exitWith)
import Test.Tasty (localOption, testGroup)
import Test.Tasty.Runners (NumThreads (..))
import TransitionCostSpec (transitionCostTests)

main :: IO ()
main = do
  collectionRoot <- lookupEnv "NAGARE_COLLECTION_ROOT"
  collectionReview <- lookupEnv "NAGARE_COLLECTION_REVIEW"
  collectionTransaction <- lookupEnv "NAGARE_COLLECTION_TRANSACTION"
  collectionExpected <- lookupEnv "NAGARE_COLLECTION_EXPECT"
  case (collectionRoot, collectionReview, collectionTransaction, collectionExpected) of
    (Just root, Just digest, Just transaction, Just expected) -> runCollectionResumeProbe root digest transaction expected >>= exitWith
    _ -> pure ()
  effectRoot <- lookupEnv "NAGARE_EFFECTFUL_RESUME_ROOT"
  effectReview <- lookupEnv "NAGARE_EFFECTFUL_REVIEW"
  effectTransaction <- lookupEnv "NAGARE_EFFECTFUL_TRANSACTION"
  case (effectRoot, effectReview, effectTransaction) of
    (Just root, Just review, Just transaction) -> runEffectfulResumeProbe root review transaction >>= exitWith
    _ -> pure ()
  lookupEnv "NAGARE_RECORDED_SITES_FIXTURE" >>= mapM_ (\root -> runRecordedSitesFixture root >>= exitWith)
  lockHolder <- lookupEnv "NAGARE_INVENTORY_LOCK_HOLD"
  lockReady <- lookupEnv "NAGARE_INVENTORY_LOCK_READY"
  lockProbe <- lookupEnv "NAGARE_INVENTORY_LOCK_PROBE"
  case (lockHolder, lockReady, lockProbe) of
    (Just root, Just ready, _) -> runInventoryLockHoldProbe root ready >>= exitWith
    (_, _, Just root) -> runInventoryLockProbe root >>= exitWith
    _ -> do
      taskFixture <- BS.readFile "test/fixtures/cronjob-list.json"
      runSharded $
        localOption (NumThreads 1) $
          testGroup "nagarectl" $
            [ inventoryAccessTests
            , delegationTests
            , deployerAccessTests
            , deployerCloudAccessTests
            , deployerCredentialsTests
            , staticImageTests
            , hostTests
            , inventoryArtifactTests
            , inventoryCacheTests
            , inventoryFoundationTests
            , inventoryUpstreamTests
            , inventoryAuthTests
            , inventoryObservabilityTests
            , inventoryPublicationTests
            , cloudCollectionTests
            , inventoryCloudTests
            , inventoryHostTests
            , nativeCollectionTests
            , controllerCollectionTests
            , inventoryEffectfulCollectionTests
            , inventoryEffectfulTests
            , knativeServiceUpdateTests
            , inventoryKubernetesTerminatingTests
            , inventoryKubernetesFieldsTests
            , inventoryKubernetesRecoveryTests
            , kubernetesFieldTakeoverTests
            , inventoryKubernetesTests
            , inventoryApplicationTests
            , inventoryCdnTests
            , inventoryLifecycleTests
            , inventoryMigrationTests
            , inventoryCompanionCollectionTests
            , inventoryPostgresRenameTests
            , inventoryRenameCommandTests
            , inventoryVolumeRestorePinTests
            , inventoryStatusTests
            , inventoryObservationTests
            , testGroup "inventory command cost" [inventoryGcloudAuthTests, transitionCostTests]
            , inventoryGogolTests
            , inventoryServiceStoreTests
            , testGroup "inventory object store" [inventoryObjectOpsTests, inventoryStoreOnceTests, s3StoreTests, inventoryImmutableReadTests]
            , inventoryJournalHeadAdvanceTests
            , eventsSourceTests
            , eventsBackupTests
            , eventsScheduleHistoryTests
            , backupReaderStreamTests
            , eventsDeliveryTests
            , eventsDeploymentTests
            , eventsChangeTests
            , eventsStoreTests
            , lifecycleCredentialTests
            , objectBucketTests
            , objectBucketWorldTests
            , bucketCloudAccessTests
            , csiCloudAccessTests
            , csiSnapshotsTests
            , csiVolumeTests
            , inventoryCsiSnapshotTests
            , forgeProofTests
            , bucketCloudScopeTests
            , objectBucketBindingTests
            , inventoryIncarnationTests
            , inventoryKindTotalityTests
            , testGroup "AppDatabase" [appDatabaseTests, appDatabaseScheduleTests, appDatabaseCredentialTests, appDatabaseSqlTests, appDatabaseWorldTests, appDatabasePrivilegeTests, appDatabaseRestartTests, appDatabaseTaskTests, appOwnedDatabaseTests]
            , inventoryKindSemanticsTests
            , inventoryWorldConformanceTests
            , inventoryWorldFaultsTests
            , inventoryTests
            , inventoryApplicationUpdateRecoveryTests
            , inventoryLandedUpdateStopTests
            , inventoryReadinessAwaitTests
            , inventoryRecoveryModelTests
            , inventoryRenameRecoveryModelTests
            , inventorySettleTests
            , inventoryHookPodsTests
            , inventoryStuckPodTests
            , inventoryActionPublicationTests
            , inventoryKubernetesReadinessTests
            , inventoryBaseMoveRoutesTests
            , accessRouteRefreshTests
            , inventoryEnTenantsTests
            , inventoryAuthTenantsTests
            , inventoryAuthIssuerTests
            , contentDomainContextTests
            , contentRouteTests
            , keySetBindingTests
            , keySetRotationTests
            , keySetRotatorTests
            , keySetTests
            , keySetWorldTests
            , inventoryCloseTests
            , inventoryTransferScriptTests
            , inventoryRefusedPreflightRecoveryTests
            , inventoryContributionRetirementTests
            , inventoryRedisRestoreRecoveryTests
            , inventoryPreviewRecoveryTests
            , inventoryTransactionTests
            , dataFenceTests
            , inventoryMaintenanceTests
            , inventoryIntegrationTests
            , platformTests
            , testGroup "platform" [platformCutoverTests, platformTransitionTests, platformVersionsTests]
            , recordedSiteTests
            , testGroup "Nagare.Static.Build" prepareTests
            , testGroup "Nagare.Static.Release" releaseTests
            , testGroup "Nagare.Inventory.Site" staticInventoryTests
            , testGroup "Nagare.Static.Preview" previewTests
            , testGroup "Nagare.Static.Webhook" webhookTests
            , testGroup "Nagare.Server.Build" serverBuildTests
            , testGroup "Nagare.Build" buildModeTests
            , testGroup "Nagare.Env.Store" envStoreTests
            , testGroup "Nagare.Env.Dotenv" dotenvTests
            , testGroup "Nagare.Env reconcile mode" reconcileModeTests
            , testGroup "Nagare.Env.Generated" generatedEnvTests
            , testGroup "EP-26 render demonstration" renderDemonstrationTests
            , testGroup "Nagare.Env.BuildArgs" buildArgsTests
            , testGroup "Nagare.Env.PreviewOverlay" previewOverlayTests
            , testGroup "Nagare.Ops" opsTests
            , testGroup "Nagare.Ops.Doctor" doctorTests
            , testGroup "Nagare.Ops.Domains" domainsTests
            , testGroup "Nagare.Context.Move" contextMoveTests
            , testGroup "Nagare.Context.MoveStore" contextMoveStoreTests
            , testGroup "Nagare.Context.MoveChecks" [contextMoveChecksTests]
            , testGroup "Nagare.Context.MoveReview" [contextMoveReviewTests]
            , testGroup "Nagare.Context.BaseMove" [contextBaseMoveTests, contextBaseMoveRunTests]
            , testGroup "Nagare.Ops.Cleanup" cleanupTests
            , testGroup "Nagare.App" appTests
            , testGroup "Nagare.App.Deployments" deploymentsTests
            , testGroup "Nagare.Storage.Discover" storageDiscoverTests
            , testGroup "Nagare.Storage.Snapshot" storageSnapshotTests
            , testGroup "Nagare.Storage.Restore archive" volumeArchiveTests
            , testGroup "GCS data-movement Job hostAliases (EP-1)" gcsJobHostAliasesTests
            , testGroup "Nagare.Cluster.Namespace" namespaceTests
            , testGroup "Nagare.Cluster.CertificatePolicy" certificatePolicyTests
            , certificateMigrationTests
            , testGroup "Data-movement Job store backend (EP-84)" storeBackendModeTests
            , testGroup "Nagare.GhcEnv (EP-6)" ghcEnvTests
            , testGroup "Nagare.Version" versionTests
            , contractTests
            , testGroup "Nagare.Database (EP-45)" databaseTests
            , testGroup "Nagare.Broker (EP-78)" brokerTests
            , testGroup "Nagare.Broker.Connection (EP-77)" brokerConnectionEnvTests
            , testGroup "Nagare.Database.Connection (EP-46)" connectionEnvTests
            , testGroup "Nagare.Database.Backup/Restore (EP-47)" backupRestoreTests
            , testGroup "Nagare.Task.Discover (EP-51)" (taskDiscoverTests taskFixture)
            , testGroup "Nagare.Task.Run / Logs (EP-51)" taskRunTests
            , testGroup "Nagare.Task.Resolve (EP-52)" taskResolveTests
            , testGroup "Nagare.Cdn (EP-57)" cloudflareTests
            , testGroup "Nagare.Cdn.Provision (EP-58)" cdnProvisionTests
            , testGroup "Nagare.Cdn.Status (EP-58)" cdnStatusTests
            , testGroup "Nagare.Target (EP-62)" [targetProfileTests]
            , contextResolutionTests
            , testGroup "EP-62 rendered Job project" backupProjectTests
            , testGroup "EP-62 qualifyImage" qualifyImageTests
            , modeResolutionTests
            , dockerAuthPlanTests
            , initTests
            , infraPlanTests
            , pulumiBackendBootstrapTests
            , contextGuardTests
            , adcTests
            , clusterGuardTests
            , domainBindingTests
            , testGroup "Nagare.Ops.CertificateChain" certificateChainTests
            , testGroup "Nagare.Access" [accessGrantsTests, accessCheckTests, inventoryAccessSessionTests]
            , accessResolveTests
            , appDeployTests
            , managedEnvScopeTests
            , releaseOnlyHookTests
            , releaseOnlyHookWorldTests
            ]
