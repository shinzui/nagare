-- | Compile application-owned databases from the full typed Application.
-- Every direct object, credential template, and retained backup joins the
-- application's scope; the caller later adds workload and contribution bundles.
module Nagare.Inventory.Application
  ( ApplicationScopeInput (..)
  , compileApplicationScope
  , compileApplicationDeployment
  , compileApplicationRetry
  , compileApplicationRetryWithServiceIdentity
  , ownStoppedDeploy
  , failedHookScopes
  , isHookScope
  , spentHookScope
  , hookScopeMembers
  , hookTriggerOverrides
  , applicationDatabaseRetirements
  , contentRouteRetirements
  , compileApplicationDatabases
  , compileApplicationService
  , compileStandaloneService
  , compileStandaloneServiceWithBrokers
  , compileStandaloneServiceWithDependencies
  , compileStandaloneServiceWithRelease
  , compileStandaloneServiceWithReleaseAndBuild
  , compileApplicationWorkers
  , compileVolumeBackups
  , compileStandaloneWorker
  , compileStandaloneWorkerWithDependencies
  , compileStandaloneWorkerWithDependenciesAndBuild
  , recordReviewedStandaloneOverrides
  , compileApplicationTasks
  , applicationNativeOwned
  , nativeWorkloadOwned
  , hostnameClaimOwned
  , acceptedApplicationImage
  , acceptedApplicationImageReference
  , acceptedImageBuildSecrets
  , acceptedImageResourceForDestination
  , reviewedTaskImages
  , databaseRecoveryBindings
  , acceptedSecretBindings
  , acceptedBrokerBindings
  , AccessBinding (..)
  , HostShape (..)
  , GoogleCdnBinding (..)
  , CloudflareCdnBinding (..)
  , ReviewedCdnBinding (..)
  , acceptedAccessBinding
  , acceptedApplicationReleaseLog
  , acceptedApplicationReleaseLogWithIdentity
  , acceptedStandaloneReleaseLog
  , legacyApplicationReleaseImport
  , legacyStandaloneReleaseImport
  , DatabaseBinding
  , CloudBucketBound (..)
  , cloudBucketBound
  , cloudBucketIdentity
  , acceptedDatabaseBindings
  , acceptedAppDatabaseBindings
  , acceptedAppDatabaseTaskBindings
  , acceptedAppDatabaseReaderBindings
  , acceptedBucketBindings
  , acceptedKeySetBindings
  , applicationVolumeRecoveryBindings
  , standaloneWorkerVolumeRecoveryBindings
  , applicationRetirementScope
  , workerRetirementScope
  , ServiceAction (..)
  , compileServiceActionScope
  )
where

import Nagare.Deploy.Host (HostShape (..))
import Nagare.Dsl.Prelude
import Nagare.Inventory.Application.Bindings
  ( acceptedAccessBinding
  , acceptedAppDatabaseBindings
  , acceptedAppDatabaseReaderBindings
  , acceptedAppDatabaseTaskBindings
  , acceptedApplicationImage
  , acceptedApplicationImageReference
  , acceptedBrokerBindings
  , acceptedBucketBindings
  , acceptedDatabaseBindings
  , acceptedImageBuildSecrets
  , acceptedImageResourceForDestination
  , acceptedKeySetBindings
  , acceptedSecretBindings
  )
import Nagare.Inventory.Application.Compile
  ( compileApplicationDeployment
  , compileApplicationRetry
  , compileApplicationRetryWithServiceIdentity
  , compileApplicationScope
  , hookTriggerOverrides
  )
import Nagare.Inventory.Application.Database
  ( compileApplicationDatabases
  )
import Nagare.Inventory.Application.Environment
  ( cloudBucketIdentity
  , reviewedTaskImages
  )
import Nagare.Inventory.Application.Ownership
  ( applicationNativeOwned
  , applicationRetirementScope
  , hostnameClaimOwned
  , nativeWorkloadOwned
  , workerRetirementScope
  )
import Nagare.Inventory.Application.Policy
  ( ServiceAction (..)
  , compileServiceActionScope
  , recordReviewedStandaloneOverrides
  )
import Nagare.Inventory.Application.Recovery
  ( applicationVolumeRecoveryBindings
  , databaseRecoveryBindings
  , standaloneWorkerVolumeRecoveryBindings
  )
import Nagare.Inventory.Application.Release
  ( acceptedApplicationReleaseLog
  , acceptedApplicationReleaseLogWithIdentity
  , acceptedStandaloneReleaseLog
  , legacyApplicationReleaseImport
  , legacyStandaloneReleaseImport
  )
import Nagare.Inventory.Application.Retire (applicationDatabaseRetirements, contentRouteRetirements)
import Nagare.Inventory.Application.Service
  ( compileApplicationService
  , compileStandaloneService
  , compileStandaloneServiceWithBrokers
  , compileStandaloneServiceWithDependencies
  , compileStandaloneServiceWithRelease
  , compileStandaloneServiceWithReleaseAndBuild
  )
import Nagare.Inventory.Application.Tasks
  ( compileApplicationTasks
  , failedHookScopes
  , hookScopeMembers
  , isHookScope
  , ownStoppedDeploy
  , spentHookScope
  )
import Nagare.Inventory.Application.Types
  ( AccessBinding (..)
  , ApplicationScopeInput (..)
  , CloudBucketBound (..)
  , CloudflareCdnBinding (..)
  , DatabaseBinding (..)
  , GoogleCdnBinding (..)
  , ReviewedCdnBinding (..)
  )
import Nagare.Inventory.Application.VolumeBackup (compileVolumeBackups)
import Nagare.Inventory.Application.Worker
  ( compileApplicationWorkers
  , compileStandaloneWorker
  , compileStandaloneWorkerWithDependencies
  , compileStandaloneWorkerWithDependenciesAndBuild
  )

-- | A binding's cloud bucket, when it is one (EP-284).
cloudBucketBound :: DatabaseBinding -> Maybe CloudBucketBound
cloudBucketBound = \case
  CloudBucketBinding bound -> Just bound
  _ -> Nothing
