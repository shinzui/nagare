-- | The contract as an OpenAPI 3.1 document of component schemas. The admin
-- API's generator adds its paths to the same declarations, so a schema is
-- declared once for both the CLI documents and the API.
module Nagare.Contract.OpenApi
  ( contractOpenApi
  , contractSchemas
  , renderOpenApi
  )
where

import Data.Aeson.Encode.Pretty (Config (..), Indent (..), defConfig, encodePretty')
import Data.ByteString.Lazy qualified as LBS
import Data.OpenApi
  ( Definitions
  , OpenApi
  , Schema
  , components
  , declareSchemaRef
  , info
  , schemas
  , title
  , version
  )
import Data.OpenApi.Declare (Declare, execDeclare)
import Nagare.Contract.Delegation (DelegationDocument, DeployerCredentials, TransactionHistory)
import Nagare.Contract.EventData (AppDeletedData, AppDeployedData, AppRestartedData, AppStoppedData, BackupAcceptedData, BackupCompletedData, BackupFailedData, BackupFreshnessChangedData, ChangeAppliedData, ChangeClosedData, ChangeFailedData, DatabaseRestoredData, PlatformUpgradedData)
import Nagare.Contract.Events (EventList)
import Nagare.Contract.Prelude
import Nagare.Contract.Problem (ProblemDetails)
import Nagare.Contract.Rendered (RenderedConfiguration)
import Nagare.Contract.V1
  ( DeployPreview
  , Finding
  , Grant
  , HeadSummary
  , ImagePublicationResult
  , ImageReferenceList
  , InventoryStatusReport
  , NixCacheEndpoint
  , NixCachePushResult
  , Publication
  , PublicationList
  , SavedReview
  , ScopeState
  , SiteList
  , SitePublishResult
  , SiteSummary
  , TransactionOutcome
  , VersionInfo
  )
import Nagare.Contract.Versions (PlatformVersions)

-- | Every contract type, declared into @components.schemas@.
contractSchemas :: Declare (Definitions Schema) ()
contractSchemas = do
  void (declareSchemaRef (Proxy @ProblemDetails))
  void (declareSchemaRef (Proxy @TransactionOutcome))
  void (declareSchemaRef (Proxy @SavedReview))
  void (declareSchemaRef (Proxy @ImagePublicationResult))
  void (declareSchemaRef (Proxy @SitePublishResult))
  void (declareSchemaRef (Proxy @NixCacheEndpoint))
  void (declareSchemaRef (Proxy @NixCachePushResult))
  void (declareSchemaRef (Proxy @DeployPreview))
  void (declareSchemaRef (Proxy @InventoryStatusReport))
  void (declareSchemaRef (Proxy @PublicationList))
  void (declareSchemaRef (Proxy @ImageReferenceList))
  void (declareSchemaRef (Proxy @VersionInfo))
  void (declareSchemaRef (Proxy @PlatformVersions))
  void (declareSchemaRef (Proxy @ScopeState))
  void (declareSchemaRef (Proxy @Finding))
  void (declareSchemaRef (Proxy @Publication))
  void (declareSchemaRef (Proxy @SiteList))
  void (declareSchemaRef (Proxy @SiteSummary))
  void (declareSchemaRef (Proxy @HeadSummary))
  void (declareSchemaRef (Proxy @Grant))
  void (declareSchemaRef (Proxy @DelegationDocument))
  void (declareSchemaRef (Proxy @TransactionHistory))
  void (declareSchemaRef (Proxy @DeployerCredentials))
  void (declareSchemaRef (Proxy @RenderedConfiguration))
  void (declareSchemaRef (Proxy @EventList))
  -- EP-276: the data of each lifecycle event type.
  void (declareSchemaRef (Proxy @AppDeployedData))
  void (declareSchemaRef (Proxy @BackupCompletedData))
  void (declareSchemaRef (Proxy @BackupAcceptedData))
  void (declareSchemaRef (Proxy @ChangeAppliedData))
  void (declareSchemaRef (Proxy @ChangeFailedData))
  void (declareSchemaRef (Proxy @ChangeClosedData))
  void (declareSchemaRef (Proxy @AppDeletedData))
  void (declareSchemaRef (Proxy @AppStoppedData))
  void (declareSchemaRef (Proxy @AppRestartedData))
  void (declareSchemaRef (Proxy @DatabaseRestoredData))
  void (declareSchemaRef (Proxy @BackupFailedData))
  void (declareSchemaRef (Proxy @BackupFreshnessChangedData))
  void (declareSchemaRef (Proxy @PlatformUpgradedData))

contractOpenApi :: OpenApi
contractOpenApi =
  mempty
    & components
    . schemas
    .~ execDeclare contractSchemas mempty
    & info
    . title
    .~ "Nagare contract"
    & info
    . version
    .~ "1"

-- | The checked-in artifact's bytes: two-space indent, sorted keys and a
-- trailing newline, so a diff shows a contract change rather than a reshuffle.
renderOpenApi :: OpenApi -> LBS.ByteString
renderOpenApi document = encodePretty' config document <> "\n"
  where
    config = defConfig {confIndent = Spaces 2, confCompare = compare}
