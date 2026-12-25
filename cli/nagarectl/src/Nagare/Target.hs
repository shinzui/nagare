{-# LANGUAGE OverloadedStrings #-}

-- | The single resolution point for the GCP "target profile" (MasterPlan 12,
-- EP-62; the variable contract is fixed by EP-60). Every value that used to be a
-- compile-time literal (the project, region, zone, Artifact Registry host/id, the
-- image/backup bucket names, the base domain, the VM instance name) is resolved
-- here, once, from the process environment with the EP-60 fallback defaults, so an
-- operator who sets @nagare.target.env@ (which EP-60's @.envrc@ exports) retargets
-- the whole CLI without editing Haskell. With nothing set, the defaults reproduce
-- the original tan-nb-exp / us-west1 / us-west1-a setup, so existing behavior is
-- unchanged. EP-63's @nagarectl init@ reuses this record.
module Nagare.Target
  ( ActiveTarget (..)
  , TargetProfile (..)
  , VmShape (..)
  , defaultVmShape
  , vmShapeOf
  , validateVmShape
  , validateNixCacheMode
  , parseCsiSnapshotsEnabled
  , parseNixCacheNarSizeThreshold
  , Mode (..)
  , AcmeDirectory (..)
  , PulumiEnv (..)
  , PulumiBackendKind (..)
  , InventoryStoreKind (..)
  , ContextName
  , mkContextName
  , contextNameText
  , nagareConfigDir
  , nagareStateDir
  , contextsDir
  , contextFilePath
  , currentContextPath
  , contextStateDirName
  , listContexts
  , contextExists
  , readContextProfile
  , setCurrentContext
  , clearCurrentContext
  , deleteContext
  , writeContextPlatformVersion
  , writeContextInventoryStore
  , parseMode
  , IngressMode (..)
  , parseIngressMode
  , ingressModeToken
  , validateIngressMode
  , parseAcmeDirectory
  , acmeDirectoryToken
  , acmeDirectoryUrl
  , validateAcmeEmail
  , parseContextEnv
  , readContextMap
  , readCurrentContext
  , profileFromContextMap
  , mergeContextOverrides
  , pulumiEnvFor
  , renderContextShellEnv
  , shellQuote
  , parsePulumiBackendKind
  , pulumiBackendToken
  , defaultGcsPulumiBackendUrl
  , effectivePulumiBackend
  , parseInventoryStoreKind
  , inventoryStoreToken
  , parseBackupRecoveryPoint
  , effectiveInventoryStore
  , defaultGcsInventoryStoreUrl
  , resolveActiveContext
  , resolveActiveTarget
  , resolveTargetProfile
  , registryPrefix
  , imageDestinationAllowed
  , parseImageDigestReference
  , minioCredentialsSecret
  , storeBackendFor
  )
where

import Control.Exception (IOException, try)
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, toLower)
import Data.Generics.Labels ()
import Data.List (sort)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Word (Word64)
import Nagare.Cluster.GcsJob
  ( MinioRef (..)
  , StoreBackend (..)
  , parseLocalObjectStore
  )
import Nagare.Dsl.ContentDomain (ContentDomain)
import Nagare.Dsl.Prelude hiding ((<.>))
import Nagare.Inventory.Actor (actorFromNames)
import Nagare.Inventory.BackupFreshness
  ( RecoveryPointObjective (..)
  , recoveryPointObjectiveText
  )
import Nagare.Resource.Types qualified as Resource
import Nagare.Target.Acme
import Nagare.Target.AuthIssuer (AuthIssuer, authIssuerText, authIssuerVariable, parseAuthIssuer)
import Nagare.Target.ContentDomains (contentDomainsVariable, parseContentDomains, renderContentDomains)
import Nagare.Target.ContextFile (ctxOr, ctxRaw, mapOr, mapRaw, parseContextEnv, shellQuote)
import Nagare.Target.EnTenants (EnTenantDeclaration, parseEnTenantDeclarations, renderEnTenantDeclarations)
import Nagare.Target.ImageReference (parseImageDigestReference)
import Nagare.Target.Kinds
import Nagare.Target.VmShape (VmShape (..), defaultVmShape, validateVmShape)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, listDirectory, removeFile, renameFile)
import System.Environment (lookupEnv)
import System.FilePath (dropExtension, takeExtension, (<.>), (</>))
import Text.Read (readMaybe)

-- | The name of a stored context. It is used verbatim as a filename
-- (@<name>.env@) and as the value of the @current-context@ pointer, so it is
-- restricted to a single safe path segment: non-empty, and composed only of
-- ASCII letters, digits, '-', '_', and '.', with no '/', no leading '.', and
-- not "." or "..". 'mkContextName' is the only way to build one.
newtype ContextName = ContextName Text
  deriving stock (Eq, Ord, Show)

contextNameText :: ContextName -> Text
contextNameText (ContextName t) = t

defaultContextName :: ContextName
defaultContextName = ContextName "default"

mkContextName :: Text -> Either Text ContextName
mkContextName raw
  | T.null raw = Left "context name must not be empty"
  | T.any (== '/') raw = Left "context name must not contain '/'"
  | raw == "." || raw == ".." = Left "context name must not be '.' or '..'"
  | T.isPrefixOf "." raw = Left "context name must not start with '.'"
  | T.all isSafe raw = Right (ContextName raw)
  | otherwise = Left "context name may use only letters, digits, '-', '_', '.'"
  where
    isSafe c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` ['-', '_', '.']

-- | The nagare user-level config root: @${XDG_CONFIG_HOME:-$HOME/.config}/nagare@.
-- An unset OR empty XDG_CONFIG_HOME falls back to @$HOME/.config@, matching shell
-- @${VAR:-default}@. With HOME also unset, the root is relative @.config/nagare@;
-- callers that touch the store should set HOME or XDG_CONFIG_HOME.
nagareConfigDir :: IO FilePath
nagareConfigDir = do
  xdg <- lookupEnv "XDG_CONFIG_HOME"
  home <- lookupEnv "HOME"
  let base = case xdg of
        Just p | not (null p) -> p
        _ -> maybe ".config" (</> ".config") home
  pure (base </> "nagare")

-- | The nagare user-level state root: @${XDG_STATE_HOME:-$HOME/.local/state}/nagare@.
-- EP-90 uses this for per-context Pulumi backend and home directories.
nagareStateDir :: IO FilePath
nagareStateDir = do
  xdg <- lookupEnv "XDG_STATE_HOME"
  home <- lookupEnv "HOME"
  let base = case xdg of
        Just p | not (null p) -> p
        _ -> maybe ".local/state" (</> ".local" </> "state") home
  pure (base </> "nagare")

contextsDir :: IO FilePath
contextsDir = (</> "contexts") <$> nagareConfigDir

contextFilePath :: ContextName -> IO FilePath
contextFilePath name = do
  dir <- contextsDir
  pure (dir </> T.unpack (contextNameText name) <.> "env")

currentContextPath :: IO FilePath
currentContextPath = (</> "current-context") <$> nagareConfigDir

-- | The per-context Pulumi-state directory name. EP-87 reserves this hook; EP-90
-- owns the absolute backend path, stack naming, and config projection.
contextStateDirName :: ContextName -> Text
contextStateDirName = contextNameText

-- | List stored contexts by filename, sorted for stable CLI output. Invalid
-- filenames are ignored so a stray file in the config directory cannot crash
-- @nagarectl context list@.
listContexts :: IO [ContextName]
listContexts = do
  dir <- contextsDir
  exists <- doesDirectoryExist dir
  if not exists
    then pure []
    else do
      entries <- listDirectory dir
      pure $
        sort
          [ name
          | entry <- entries
          , takeExtension entry == ".env"
          , Right name <- [mkContextName (T.pack (dropExtension entry))]
          ]

contextExists :: ContextName -> IO Bool
contextExists name = contextFilePath name >>= doesFileExist

readContextProfile :: ContextName -> IO (Either Text TargetProfile)
readContextProfile name = do
  path <- contextFilePath name
  m <- readContextMap path
  pure $ case m of
    Just ctx -> Right (profileFromContextMap ctx)
    Nothing -> Left ("context \"" <> contextNameText name <> "\" not found (expected " <> T.pack path <> ")")

setCurrentContext :: ContextName -> IO ()
setCurrentContext name = do
  dir <- nagareConfigDir
  createDirectoryIfMissing True dir
  path <- currentContextPath
  TIO.writeFile path (contextNameText name <> "\n")

clearCurrentContext :: IO ()
clearCurrentContext = do
  path <- currentContextPath
  exists <- doesFileExist path
  if exists then removeFile path else pure ()

deleteContext :: ContextName -> IO ()
deleteContext name = do
  path <- contextFilePath name
  exists <- doesFileExist path
  if exists then removeFile path else pure ()

-- | Atomically set the context's release intent while preserving every other
-- line in the flat environment file. This is the final commit point of an
-- upgrade transaction and is also reused by explicit legacy adoption.
writeContextPlatformVersion :: ContextName -> Text -> IO (Either Text ())
writeContextPlatformVersion name version = do
  path <- contextFilePath name
  exists <- doesFileExist path
  if not exists
    then pure (Left ("context '" <> contextNameText name <> "' does not exist"))
    else do
      result <- try $ do
        -- EP-116: the context file may be a symlink into a private operator
        -- repository; rename over its target, never over the link itself.
        realPath <- canonicalizePath path
        contents <- TIO.readFile realPath
        let retained = filter (not . isVersionLine) (T.lines contents)
            rendered = T.unlines (retained <> ["export NAGARE_PLATFORM_VERSION=" <> version])
            temporary = realPath <> ".upgrade"
        TIO.writeFile temporary rendered
        renameFile temporary realPath
      pure $ case result of
        Left (err :: IOException) -> Left ("could not update platform version in " <> T.pack path <> ": " <> T.pack (show err))
        Right () -> Right ()
  where
    isVersionLine line =
      let stripped = T.stripStart line
       in "export NAGARE_PLATFORM_VERSION=" `T.isPrefixOf` stripped
            || "NAGARE_PLATFORM_VERSION=" `T.isPrefixOf` stripped

-- | Commit inventory migration after the source head has been tombstoned.
-- Resolve symlinks so a context in the private operator repository is edited
-- at its target, leaving the link in place.
writeContextInventoryStore :: ContextName -> InventoryStoreKind -> Text -> IO (Either Text ())
writeContextInventoryStore name kind url = do
  path <- contextFilePath name
  exists <- doesFileExist path
  if not exists
    then pure (Left ("context '" <> contextNameText name <> "' does not exist"))
    else do
      result <- try $ do
        realPath <- canonicalizePath path
        contents <- TIO.readFile realPath
        let retained = filter (not . isInventoryLine) (T.lines contents)
            rendered =
              T.unlines
                ( retained
                    <> [ "export NAGARE_INVENTORY_STORE=" <> shellQuote (inventoryStoreToken kind)
                       , "export NAGARE_INVENTORY_STORE_URL=" <> shellQuote url
                       ]
                )
            temporary = realPath <> ".inventory-migrate"
        TIO.writeFile temporary rendered
        renameFile temporary realPath
      pure $ case result of
        Left (err :: IOException) -> Left ("could not update inventory store in " <> T.pack path <> ": " <> T.pack (show err))
        Right () -> Right ()
  where
    isInventoryLine line =
      let stripped = T.stripStart line
       in any
            (`T.isPrefixOf` stripped)
            [ "export NAGARE_INVENTORY_STORE="
            , "NAGARE_INVENTORY_STORE="
            , "export NAGARE_INVENTORY_STORE_URL="
            , "NAGARE_INVENTORY_STORE_URL="
            ]

-- | Project a target profile down to the shape values Pulumi consumes.
vmShapeOf :: TargetProfile -> VmShape
vmShapeOf tp =
  VmShape
    { machineType = tp ^. #machineType
    , bootDiskType = tp ^. #bootDiskType
    , bootDiskSizeGb = tp ^. #bootDiskSizeGb
    , dataDiskSizeGb = tp ^. #dataDiskSizeGb
    }

-- | The fully-resolved GCP target. Every field is the final value a consumer
-- should use; no further env lookups or literal fallbacks happen downstream.
data TargetProfile = TargetProfile
  { project :: !Text
  -- ^ CLOUDSDK_CORE_PROJECT, e.g. @"tan-nb-exp"@
  , region :: !Text
  -- ^ CLOUDSDK_COMPUTE_REGION, e.g. @"us-west1"@
  , zone :: !Text
  -- ^ CLOUDSDK_COMPUTE_ZONE, e.g. @"us-west1-a"@
  , registryHost :: !Text
  -- ^ NAGARE_REGISTRY_HOST, default @"\<region>-docker.pkg.dev"@
  , artifactRegistryId :: !Text
  -- ^ NAGARE_ARTIFACT_REGISTRY_ID, default @"nagare"@
  , imageBucket :: !Text
  -- ^ NAGARE_IMAGE_BUCKET, default @"\<project>-nagare-images"@
  , backupBucket :: !Text
  -- ^ NAGARE_BACKUP_BUCKET, default @"\<project>-nagare-backups"@
  , nixCacheEnabled :: !Bool
  -- ^ NAGARE_NIX_CACHE_ENABLED; opt in to the cloud-only Attic component.
  , cdnEnabled :: !Bool
  -- ^ NAGARE_CDN_ENABLED; opt in to the billable, cloud-only Google CDN load
  -- balancer as reviewed cloud members (F43).
  , adminApiEnabled :: !Bool
  -- ^ NAGARE_ADMIN_API_ENABLED; opt in to the read-only admin API at
  -- @admin.\<base domain>@ (EP-198). A cloud context also needs its reader
  -- credential and 'projectNumber'; a local one, a substrate that mounts the
  -- context's store.
  , lifecycleEventsEnabled :: !Bool
  -- ^ NAGARE_LIFECYCLE_EVENTS_ENABLED; opt in to the lifecycle event worker
  -- (EP-235). A cloud context also needs its worker credential and
  -- 'projectNumber'; a local one, a substrate that mounts the context's store.
  , lifecycleDelivery :: !Bool
  -- ^ NAGARE_LIFECYCLE_DELIVERY; whether the worker sends webhook deliveries.
  -- Off by default, so a candidate or rehearsal context records but never sends.
  , csiSnapshotsEnabled :: !Bool
  -- ^ NAGARE_CSI_SNAPSHOTS_ENABLED; opt in to the persistent disk CSI driver
  -- and volume snapshots (EP-299). Cloud-only, and needs 'projectNumber'.
  , projectNumber :: !Text
  -- ^ NAGARE_PROJECT_NUMBER; the project's numeric number, which the admin API
  -- compares with the state bucket's owner. Empty when the API is off.
  , nixCacheBucket :: !Text
  -- ^ NAGARE_NIX_CACHE_BUCKET, default @"\<project>-nagare-nix-cache"@
  , nixCacheNarSizeThreshold :: !Word64
  -- ^ NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD, default @65536@ bytes: Attic chunks a new NAR at least this
  -- large. @0@ never chunks, so every cache hit is a redirect to the object store (BUG-11).
  , baseDomain :: !Text
  -- ^ NAGARE_BASE_DOMAIN, default @"apps.example.com"@
  , contentDomains :: ![ContentDomain]
  -- ^ NAGARE_CONTENT_DOMAINS (EP-285), read from the context file only: the domains whose zones the context owns.
  , externalDomainTlsEnabled :: !Bool
  -- ^ NAGARE_EXTERNAL_DOMAIN_TLS_ENABLED; opt in to reviewed cloud-domain TLS
  -- after DNS delegation. Local bootstrap enables its own local TLS policy.
  , ingress :: !IngressMode
  -- ^ NAGARE_INGRESS, default 'IngressDirect'; see 'validateIngressMode'
  , retainedDnsName :: !Text
  -- ^ NAGARE_RETAINED_DNS_NAME (EP-243 D2): set only on a context moved onto the tunnel, whose Cloud DNS
  -- zone, records and solver grants stay under this name until a reviewed retirement clears it. Empty
  -- otherwise.
  , instanceName :: !Text
  -- ^ NAGARE_INSTANCE_NAME, default @"nagare-01"@
  , serviceAccountId :: !Text
  -- ^ NAGARE_SERVICE_ACCOUNT_ID, default @"nagare-node"@
  , machineType :: !Text
  -- ^ NAGARE_MACHINE_TYPE, default @"e2-standard-2"@
  , bootDiskType :: !Text
  -- ^ NAGARE_BOOT_DISK_TYPE, default @"pd-balanced"@
  , bootDiskSizeGb :: !Text
  -- ^ NAGARE_BOOT_DISK_SIZE_GB, default @"100"@
  , dataDiskSizeGb :: !Text
  -- ^ NAGARE_DATA_DISK_SIZE_GB, default @"100"@
  , targetPlatform :: !Text
  -- ^ NAGARE_TARGET_PLATFORM, the Docker platform string the cluster node runs,
  -- default @"linux/amd64"@. Passed verbatim to @docker build --platform@ and
  -- @nixpacks build --platform@ (EP-3). The node is amd64; an operator whose
  -- node differs overrides this in @nagare.target.env@.
  , mode :: !Mode
  -- ^ NAGARE_MODE; 'Local' selects the EP-82 local cluster, default 'Cloud'
  -- (unset or any non-@local@ value). Drives conditional Docker auth in
  -- 'Nagare.Image.configureDockerAuth' (EP-83).
  , localObjectStore :: !Text
  -- ^ NAGARE_LOCAL_OBJECT_STORE, the in-cluster S3 endpoint + bucket used for
  -- backups/snapshots in local mode (form @"\<endpoint-url>/\<bucket>"@, e.g.
  -- @"http://minio.nagare-system.svc.cluster.local:9000/nagare-backups"@).
  -- Default @""@ (unset); only read in local mode, where EP-82's profile sets
  -- it. Consumed by EP-84's @StoreBackend@ in 'Nagare.Cluster.GcsJob'.
  , pulumiBackend :: !PulumiBackendKind
  -- ^ NAGARE_PULUMI_BACKEND (EP-93); 'PulumiBackendGcs' opts a cloud context into
  -- remote GCS Pulumi state, default 'PulumiBackendLocal' (EP-90's per-context
  -- @file://@ backend). Downgraded to local in local mode by 'effectivePulumiBackend'.
  , pulumiBackendUrl :: !Text
  -- ^ NAGARE_PULUMI_BACKEND_URL (EP-93), an explicit @gs://\<bucket>/\<path>@ backend
  -- URL. Default @""@; when empty and the backend is GCS, the URL is derived by
  -- 'defaultGcsPulumiBackendUrl'.
  , pulumiBackendMember :: !(Maybe Text)
  -- ^ Optional bucket-scoped IAM member retained for the reviewed cloud
  -- foundation stage. A missing member grants no additional access.
  , inventoryStore :: !InventoryStoreKind
  -- ^ NAGARE_INVENTORY_STORE; local unless a cloud context explicitly selects GCS.
  , inventoryStoreUrl :: !Text
  -- ^ NAGARE_INVENTORY_STORE_URL; empty selects the context state-bucket prefix.
  , backupRecoveryPoint :: !RecoveryPointObjective
  -- ^ NAGARE_BACKUP_RECOVERY_POINT; the scheduled database backup objective
  -- (@hourly@, the default, or @daily@). Rendered into each reviewed backup
  -- CronJob, whose signed metadata then carries it to freshness grading.
  , acmeEmail :: !Text
  -- ^ NAGARE_ACME_EMAIL (EP-112), the contact address the cluster's Let's
  -- Encrypt account is registered under. Default @""@, which means NOT
  -- CONFIGURED — there is deliberately no default, because any default would be
  -- somebody's real mailbox and an ACME account cannot be re-pointed at another
  -- address once registered. Rendering the cert-manager ClusterIssuer refuses
  -- rather than substituting.
  , acmeDirectory :: !Text
  -- ^ NAGARE_ACME_DIRECTORY (EP-112): @"production"@ (the default),
  -- @"staging"@, or an absolute @https:\/\/@ ACME directory URL. Parsed by
  -- 'parseAcmeDirectory'.
  , platformVersion :: !(Maybe Text)
  -- ^ Optional NAGARE_PLATFORM_VERSION. 'Nothing' identifies a legacy
  -- source-managed context whose release has not been explicitly adopted.
  , deployer :: !(Maybe Text)
  -- ^ NAGARE_DEPLOYER (EP-247): set only in a delegated deployer's context.
  , operatorName :: !(Maybe Text)
  -- ^ NAGARE_OPERATOR (EP-247): an optional name for the operator actor.
  , enTenants :: ![EnTenantDeclaration]
  -- ^ NAGARE_EN_TENANTS and each NAGARE_EN_TENANT_<NAME>_SCHEMA (EP-262): the
  -- operator's En tenants beside @nagare@, read from the context file only.
  , authIssuer :: !(Maybe AuthIssuer)
  -- ^ NAGARE_AUTH_ISSUER (EP-264): the auth portal's @https@ origin, which
  -- Shomei and the enforcer use as the token issuer, with OIDC enabled.
  -- 'Nothing' keeps @nagare-shomei@ and OIDC off.
  }
  deriving stock (Generic, Eq, Show)

-- | The active context identity plus its resolved target bundle. The synthetic
-- context name @"default"@ represents the legacy in-repo/default profile path.
data ActiveTarget = ActiveTarget
  { contextName :: !ContextName
  , profile :: !TargetProfile
  }
  deriving stock (Generic, Eq, Show)

-- | The Pulumi process environment derived for a context (EP-90, extended by
-- EP-93). The stack name is the context name. 'home' is always the per-context
-- __local__ Pulumi home (Pulumi keeps its workspace and credentials cache there even
-- for a remote backend); only 'backendUrl' changes between backends.
data PulumiEnv = PulumiEnv
  { home :: !FilePath
  , backendUrl :: !Text
  , stack :: !Text
  , kind :: !PulumiBackendKind
  }
  deriving stock (Generic, Eq, Show)

-- | The backend a context actually uses. A @mode=local@ context can never use GCS:
-- local mode points every primitive at loopback substitutes and the GCP guardrail
-- steps aside, so there is no project to protect and no credentials to assume. A
-- @gcs@ setting on a local context is therefore downgraded to 'PulumiBackendLocal'
-- (the shell resolver and 'Nagare.Init' surface a warning when this happens).
effectivePulumiBackend :: TargetProfile -> PulumiBackendKind
effectivePulumiBackend tp = case tp ^. #mode of
  Local -> PulumiBackendLocal
  Cloud -> tp ^. #pulumiBackend

effectiveInventoryStore :: TargetProfile -> InventoryStoreKind
effectiveInventoryStore tp = case (tp ^. #mode, tp ^. #inventoryStore) of
  (Local, InventoryStoreObject) -> InventoryStoreObject
  (Local, _) -> InventoryStoreLocal
  (Cloud, kind) -> kind

defaultGcsInventoryStoreUrl :: Text -> TargetProfile -> Text
defaultGcsInventoryStoreUrl ctx tp =
  defaultGcsPulumiBackendUrl ctx tp <> "/inventory"

-- | The default GCS Pulumi backend URL for a context when @NAGARE_PULUMI_BACKEND=gcs@
-- is set without an explicit URL: @gs://\<project>-nagare-pulumi-state/nagare/\<context>@.
-- The state bucket is kept distinct from the application backup bucket so IAM,
-- lifecycle, and deletion boundaries stay clear (EP-93 Decision Log).
defaultGcsPulumiBackendUrl :: Text -> TargetProfile -> Text
defaultGcsPulumiBackendUrl ctx tp =
  "gs://" <> tp ^. #project <> "-nagare-pulumi-state/nagare/" <> ctx

-- | Derive the Pulumi environment for a context from the nagare state root, the
-- context name, and its profile. Local backends get EP-90's @file://\<root>/state@
-- URL; GCS backends get the explicit 'pulumiBackendUrl' or, when empty, the
-- 'defaultGcsPulumiBackendUrl'. 'home' is the local @\<root>/home@ in both cases.
pulumiEnvFor :: FilePath -> Text -> TargetProfile -> PulumiEnv
pulumiEnvFor stateRoot ctx tp =
  let root = stateRoot </> T.unpack ctx
      kind = effectivePulumiBackend tp
      url = case kind of
        PulumiBackendLocal -> "file://" <> T.pack (root </> "state")
        PulumiBackendGcs
          | T.null (tp ^. #pulumiBackendUrl) -> defaultGcsPulumiBackendUrl ctx tp
          | otherwise -> tp ^. #pulumiBackendUrl
   in PulumiEnv
        { home = root </> "home"
        , backendUrl = url
        , stack = ctx
        , kind = kind
        }

-- | The full shell environment an operator recipe needs (EP-113): the
-- @CLOUDSDK_*@ \/ @NAGARE_*@ contract plus the per-context Pulumi selection,
-- emitted as shell-quoted @export K=V@ lines for @eval@ by the @nagare@ launcher,
-- which has no @.envrc@ to load.
--
-- This is deliberately __not__ @Nagare.Init.renderTargetEnv@: that renders the
-- persisted /context file/ and must not grow Pulumi keys, because the Pulumi
-- selection is derived state, not part of the context an operator edits. This is
-- the Haskell twin of what @scripts\/lib\/target.sh@ exports; the two must agree.
--
-- Every value is single-quoted with embedded single quotes escaped, so the output
-- is safe to @eval@ whatever a context declares.
renderContextShellEnv :: ContextName -> TargetProfile -> PulumiEnv -> Text
renderContextShellEnv name tp penv =
  T.unlines
    [ line "NAGARE_CONTEXT" ctx
    , line "CLOUDSDK_CORE_PROJECT" (tp ^. #project)
    , line "CLOUDSDK_COMPUTE_REGION" (tp ^. #region)
    , line "CLOUDSDK_COMPUTE_ZONE" (tp ^. #zone)
    , line "NAGARE_REGISTRY_HOST" (tp ^. #registryHost)
    , line "NAGARE_ARTIFACT_REGISTRY_ID" (tp ^. #artifactRegistryId)
    , line "NAGARE_IMAGE_BUCKET" (tp ^. #imageBucket)
    , line "NAGARE_BACKUP_BUCKET" (tp ^. #backupBucket)
    , line "NAGARE_NIX_CACHE_ENABLED" (boolToken (tp ^. #nixCacheEnabled))
    , line "NAGARE_CDN_ENABLED" (boolToken (tp ^. #cdnEnabled))
    , line "NAGARE_ADMIN_API_ENABLED" (boolToken (tp ^. #adminApiEnabled))
    , line "NAGARE_LIFECYCLE_EVENTS_ENABLED" (boolToken (tp ^. #lifecycleEventsEnabled))
    , line "NAGARE_LIFECYCLE_DELIVERY" (boolToken (tp ^. #lifecycleDelivery))
    , line "NAGARE_CSI_SNAPSHOTS_ENABLED" (boolToken (tp ^. #csiSnapshotsEnabled))
    , line "NAGARE_PROJECT_NUMBER" (tp ^. #projectNumber)
    , line "NAGARE_EXTERNAL_DOMAIN_TLS_ENABLED" (boolToken (tp ^. #externalDomainTlsEnabled))
    , line "NAGARE_NIX_CACHE_BUCKET" (tp ^. #nixCacheBucket)
    , line "NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD" (T.pack (show (tp ^. #nixCacheNarSizeThreshold)))
    , line "NAGARE_BASE_DOMAIN" (tp ^. #baseDomain)
    , line contentDomainsVariable (renderContentDomains (tp ^. #contentDomains))
    , line "NAGARE_INSTANCE_NAME" (tp ^. #instanceName)
    , line "NAGARE_SERVICE_ACCOUNT_ID" (tp ^. #serviceAccountId)
    , line "NAGARE_MACHINE_TYPE" (tp ^. #machineType)
    , line "NAGARE_BOOT_DISK_TYPE" (tp ^. #bootDiskType)
    , line "NAGARE_BOOT_DISK_SIZE_GB" (tp ^. #bootDiskSizeGb)
    , line "NAGARE_DATA_DISK_SIZE_GB" (tp ^. #dataDiskSizeGb)
    , line "NAGARE_TARGET_PLATFORM" (tp ^. #targetPlatform)
    , line "NAGARE_MODE" (modeToken (tp ^. #mode))
    , line "NAGARE_INGRESS" (ingressModeToken (tp ^. #ingress))
    , line "NAGARE_RETAINED_DNS_NAME" (tp ^. #retainedDnsName)
    , line "NAGARE_LOCAL_OBJECT_STORE" (tp ^. #localObjectStore)
    , line "NAGARE_PULUMI_BACKEND" (pulumiBackendToken (effectivePulumiBackend tp))
    , line "NAGARE_PULUMI_BACKEND_URL" (tp ^. #pulumiBackendUrl)
    , line "NAGARE_PULUMI_BACKEND_MEMBER" (maybe "" (\member -> member) (tp ^. #pulumiBackendMember))
    , line "NAGARE_INVENTORY_STORE" (inventoryStoreToken (effectiveInventoryStore tp))
    , line "NAGARE_INVENTORY_STORE_URL" (tp ^. #inventoryStoreUrl)
    , line "NAGARE_BACKUP_RECOVERY_POINT" (recoveryPointObjectiveText (tp ^. #backupRecoveryPoint))
    , line "NAGARE_DEPLOYER" (fromMaybe "" (tp ^. #deployer))
    , line "NAGARE_OPERATOR" (fromMaybe "" (tp ^. #operatorName))
    , line "NAGARE_REGISTRY_PREFIX" (registryPrefix tp)
    , line "PULUMI_HOME" (T.pack (penv ^. #home))
    , line "PULUMI_BACKEND_URL" (penv ^. #backendUrl)
    , -- EP-116: an empty PULUMI_CONFIG_PASSPHRASE would shadow the passphrase
      -- file; keep an operator's non-empty export, otherwise let the file decide.
      "[ -n \"${PULUMI_CONFIG_PASSPHRASE:-}\" ] || unset PULUMI_CONFIG_PASSPHRASE"
    , line "PULUMI_CONFIG_PASSPHRASE_FILE" (T.pack (penv ^. #home </> "passphrase"))
    , line "NAGARE_PULUMI_STACK" (penv ^. #stack)
    ]
    <> T.unlines [line variable value | (variable, value) <- renderEnTenantDeclarations (tp ^. #enTenants)]
    <> T.unlines [line authIssuerVariable (authIssuerText issuer) | Just issuer <- [tp ^. #authIssuer]]
  where
    ctx = contextNameText name
    line k v = "export " <> k <> "=" <> shellQuote v
    modeToken Cloud = "cloud"
    modeToken Local = "local"
    boolToken True = "1"
    boolToken False = "0"

-- | The Artifact Registry image-name prefix: @"\<host>/\<project>/\<repo-id>"@. An
-- app's short image name is appended to this to form a full image ref (EP-62 M3,
-- MasterPlan 12 Integration Point 4).
registryPrefix :: TargetProfile -> Text
registryPrefix tp =
  tp ^. #registryHost <> "/" <> tp ^. #project <> "/" <> tp ^. #artifactRegistryId

-- | Whether @app image-plan@ may publish to a destination: a tagged image with
-- no digest or whitespace in the context registry. A cloud deployer publishes
-- to its delegation's own repository in the context's project, not the platform
-- repository its context names, and admission holds it to that repository, so
-- any repository of the project passes here.
imageDestinationAllowed :: TargetProfile -> Text -> Bool
imageDestinationAllowed tp destination =
  (prefix <> "/") `T.isPrefixOf` destination
    && T.any (== ':') (T.takeWhileEnd (/= '/') destination)
    && not (T.any (<= ' ') destination)
    && not (T.any (== '@') destination)
  where
    prefix = case tp ^. #mode of
      Local -> tp ^. #registryHost
      Cloud
        | isJust (tp ^. #deployer) -> tp ^. #registryHost <> "/" <> tp ^. #project
        | otherwise -> registryPrefix tp

-- | Read a context file into a variable map, or 'Nothing' if the path is absent.
readContextMap :: FilePath -> IO (Maybe (Map String Text))
readContextMap path = do
  exists <- doesFileExist path
  if exists
    then Just . parseContextEnv <$> TIO.readFile path
    else pure Nothing

-- | Read the current-context pointer, validated through 'mkContextName'. A
-- missing file, an empty file, or an invalid name means no default context.
readCurrentContext :: IO (Maybe ContextName)
readCurrentContext = do
  path <- currentContextPath
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      t <- T.strip <$> TIO.readFile path
      pure (either (const Nothing) Just (mkContextName t))

data ContextSelection
  = NoContextSelection
  | NamedContext ContextName
  | SyntheticDefaultContext

-- | Resolve the explicitly-selected context name, if any. The caller's argument
-- wins over NAGARE_CONTEXT. The literal @"default"@ means the synthetic
-- back-compat context, matching scripts/lib/target.sh.
selectContextSelection :: Maybe Text -> IO (Either Text ContextSelection)
selectContextSelection arg = do
  envName <- lookupEnv "NAGARE_CONTEXT"
  let raw = case arg of
        Just a | not (T.null a) -> Just a
        _ -> case envName of
          Just e | not (null e) -> Just (T.pack e)
          _ -> Nothing
  pure $ case raw of
    Nothing -> Right NoContextSelection
    Just "default" -> Right SyntheticDefaultContext
    Just r -> NamedContext <$> mkContextName r

-- | The active context's name and variable map. Precedence:
-- explicit/NAGARE_CONTEXT named context > current-context pointer > in-repo
-- profile > empty map. A named context whose file is missing is an error.
loadActiveContextMap :: Maybe Text -> IO (Either Text (ContextName, Map String Text))
loadActiveContextMap arg = do
  sel <- selectContextSelection arg
  case sel of
    Left err -> pure (Left ("invalid context name: " <> err))
    Right (NamedContext name) -> requireNamed name
    Right SyntheticDefaultContext -> Right . (\ctx -> (defaultContextName, ctx)) <$> inRepoMap
    Right NoContextSelection -> do
      ptr <- readCurrentContext
      case ptr of
        Just name -> requireNamed name
        Nothing -> Right . (\ctx -> (defaultContextName, ctx)) <$> inRepoMap
  where
    requireNamed name = do
      path <- contextFilePath name
      m <- readContextMap path
      pure $ case m of
        Just kv -> Right (name, kv)
        Nothing ->
          Left ("context \"" <> contextNameText name <> "\" not found (expected " <> T.pack path <> ")")

-- | The in-repo profile as a context map for MasterPlan 12/16 back-compat. Reads
-- ./nagare.target.env, then overlays ./nagare.local.env when local mode applies.
inRepoMap :: IO (Map String Text)
inRepoMap = do
  base <- fromMaybe Map.empty <$> readContextMap "nagare.target.env"
  local <- readContextMap "nagare.local.env"
  envMode <- lookupEnv "NAGARE_MODE"
  let localIsActive = case local of
        Nothing -> False
        Just kv ->
          (fmap (map toLower) envMode == Just "local")
            || (fmap T.toLower (Map.lookup "NAGARE_MODE" kv) == Just "local")
  pure $ case (localIsActive, local) of
    (True, Just kv) -> Map.union kv base
    _ -> base

-- | Build a fully-derived profile from a context file or @context create@ field
-- map alone. Unlike 'resolveProfileFrom', this does not inspect process
-- environment, so creating/showing a stored context is not polluted by ambient
-- @CLOUDSDK_*@ or @NAGARE_*@ variables.
-- | EP-121: the context map a forced @nagarectl context create@ writes. Passed
-- flags override stored values and every omitted field keeps its stored value,
-- so a one-field change (for example the ACME directory) cannot reset the base
-- domain or VM shape to defaults. A stored platform pin is kept: editing a field
-- is not an upgrade. Only a new context is stamped with the payload version.
mergeContextOverrides :: Maybe (Map String Text) -> [(String, Text)] -> Text -> Map String Text
mergeContextOverrides stored overrides payloadVersion =
  let merged = Map.union (Map.fromList overrides) (fromMaybe Map.empty stored)
   in if Map.member "NAGARE_PLATFORM_VERSION" merged
        then merged
        else Map.insert "NAGARE_PLATFORM_VERSION" payloadVersion merged

profileFromContextMap :: Map String Text -> TargetProfile
profileFromContextMap ctx =
  let project = mapOr ctx "CLOUDSDK_CORE_PROJECT" "tan-nb-exp"
      region = mapOr ctx "CLOUDSDK_COMPUTE_REGION" "us-west1"
      zone = mapOr ctx "CLOUDSDK_COMPUTE_ZONE" "us-west1-a"
      registryHost = mapOr ctx "NAGARE_REGISTRY_HOST" (region <> "-docker.pkg.dev")
      registryId = mapOr ctx "NAGARE_ARTIFACT_REGISTRY_ID" "nagare"
      imageBucket = mapOr ctx "NAGARE_IMAGE_BUCKET" (project <> "-nagare-images")
      backupBucket = mapOr ctx "NAGARE_BACKUP_BUCKET" (project <> "-nagare-backups")
      nixCacheEnabled = mapRaw ctx "NAGARE_NIX_CACHE_ENABLED" == Just "1"
      cdnEnabled = mapRaw ctx "NAGARE_CDN_ENABLED" == Just "1"
      adminApiEnabled = mapRaw ctx "NAGARE_ADMIN_API_ENABLED" == Just "1"
      lifecycleEventsEnabled = mapRaw ctx "NAGARE_LIFECYCLE_EVENTS_ENABLED" == Just "1"
      lifecycleDelivery = mapRaw ctx "NAGARE_LIFECYCLE_DELIVERY" == Just "1"
      csiSnapshotsEnabled = either (error . T.unpack) id (parseCsiSnapshotsEnabled (mapRaw ctx "NAGARE_CSI_SNAPSHOTS_ENABLED"))
      projectNumber = mapOr ctx "NAGARE_PROJECT_NUMBER" ""
      nixCacheBucket = mapOr ctx "NAGARE_NIX_CACHE_BUCKET" (project <> "-nagare-nix-cache")
      nixCacheNarSizeThreshold = either (error . T.unpack) id (parseNixCacheNarSizeThreshold (T.pack <$> mapRaw ctx "NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD"))
      baseDomain = mapOr ctx "NAGARE_BASE_DOMAIN" "apps.example.com"
      contentDomains = either (error . T.unpack) id (parseContentDomains baseDomain ctx)
      externalDomainTlsEnabled = mapRaw ctx "NAGARE_EXTERNAL_DOMAIN_TLS_ENABLED" == Just "1"
      ingress = either (error . T.unpack) id (parseIngressMode (mapRaw ctx "NAGARE_INGRESS"))
      retainedDnsName = mapOr ctx "NAGARE_RETAINED_DNS_NAME" ""
      instanceName = mapOr ctx "NAGARE_INSTANCE_NAME" "nagare-01"
      serviceAccountId = mapOr ctx "NAGARE_SERVICE_ACCOUNT_ID" "nagare-node"
      machineType = mapOr ctx "NAGARE_MACHINE_TYPE" (defaultVmShape ^. #machineType)
      bootDiskType = mapOr ctx "NAGARE_BOOT_DISK_TYPE" (defaultVmShape ^. #bootDiskType)
      bootDiskSizeGb = mapOr ctx "NAGARE_BOOT_DISK_SIZE_GB" (defaultVmShape ^. #bootDiskSizeGb)
      dataDiskSizeGb = mapOr ctx "NAGARE_DATA_DISK_SIZE_GB" (defaultVmShape ^. #dataDiskSizeGb)
      targetPlatform = mapOr ctx "NAGARE_TARGET_PLATFORM" "linux/amd64"
      mode = parseMode (mapRaw ctx "NAGARE_MODE")
      localObjectStore = mapOr ctx "NAGARE_LOCAL_OBJECT_STORE" ""
      pulumiBackend = parsePulumiBackendKind (mapRaw ctx "NAGARE_PULUMI_BACKEND")
      pulumiBackendUrl = mapOr ctx "NAGARE_PULUMI_BACKEND_URL" ""
      pulumiBackendMember = T.pack <$> mapRaw ctx "NAGARE_PULUMI_BACKEND_MEMBER"
      inventoryStore = parseInventoryStoreKind (mapRaw ctx "NAGARE_INVENTORY_STORE")
      inventoryStoreUrl = mapOr ctx "NAGARE_INVENTORY_STORE_URL" ""
      backupRecoveryPoint = parseBackupRecoveryPoint (mapRaw ctx "NAGARE_BACKUP_RECOVERY_POINT")
      acmeEmail = mapOr ctx "NAGARE_ACME_EMAIL" ""
      acmeDirectory = mapOr ctx "NAGARE_ACME_DIRECTORY" "production"
      platformVersion = T.pack <$> mapRaw ctx "NAGARE_PLATFORM_VERSION"
      deployer = T.pack <$> mapRaw ctx "NAGARE_DEPLOYER"
      operatorName = T.pack <$> mapRaw ctx "NAGARE_OPERATOR"
      enTenants = either (error . T.unpack) id (parseEnTenantDeclarations ctx)
      authIssuer = either (error . T.unpack) id (parseAuthIssuer ctx)
   in TargetProfile
        { project = project
        , region = region
        , zone = zone
        , registryHost = registryHost
        , artifactRegistryId = registryId
        , imageBucket = imageBucket
        , backupBucket = backupBucket
        , nixCacheEnabled = nixCacheEnabled
        , cdnEnabled = cdnEnabled
        , adminApiEnabled = adminApiEnabled
        , lifecycleEventsEnabled = lifecycleEventsEnabled
        , lifecycleDelivery = lifecycleDelivery
        , csiSnapshotsEnabled = csiSnapshotsEnabled
        , projectNumber = projectNumber
        , nixCacheBucket = nixCacheBucket
        , nixCacheNarSizeThreshold = nixCacheNarSizeThreshold
        , baseDomain = baseDomain
        , contentDomains = contentDomains
        , externalDomainTlsEnabled = externalDomainTlsEnabled
        , ingress = ingress
        , retainedDnsName = retainedDnsName
        , instanceName = instanceName
        , serviceAccountId = serviceAccountId
        , machineType = machineType
        , bootDiskType = bootDiskType
        , bootDiskSizeGb = bootDiskSizeGb
        , dataDiskSizeGb = dataDiskSizeGb
        , targetPlatform = targetPlatform
        , mode = mode
        , localObjectStore = localObjectStore
        , pulumiBackend = pulumiBackend
        , pulumiBackendUrl = pulumiBackendUrl
        , pulumiBackendMember = pulumiBackendMember
        , inventoryStore = inventoryStore
        , inventoryStoreUrl = inventoryStoreUrl
        , backupRecoveryPoint = backupRecoveryPoint
        , acmeEmail = acmeEmail
        , acmeDirectory = acmeDirectory
        , platformVersion = platformVersion
        , deployer = deployer
        , operatorName = operatorName
        , enTenants = enTenants
        , authIssuer = authIssuer
        }

resolveProfileFrom :: Map String Text -> IO TargetProfile
resolveProfileFrom ctx = do
  project <- ctxOr ctx "CLOUDSDK_CORE_PROJECT" "tan-nb-exp"
  region <- ctxOr ctx "CLOUDSDK_COMPUTE_REGION" "us-west1"
  zone <- ctxOr ctx "CLOUDSDK_COMPUTE_ZONE" "us-west1-a"
  registryHost <- ctxOr ctx "NAGARE_REGISTRY_HOST" (region <> "-docker.pkg.dev")
  registryId <- ctxOr ctx "NAGARE_ARTIFACT_REGISTRY_ID" "nagare"
  imageBucket <- ctxOr ctx "NAGARE_IMAGE_BUCKET" (project <> "-nagare-images")
  backupBucket <- ctxOr ctx "NAGARE_BACKUP_BUCKET" (project <> "-nagare-backups")
  nixCacheEnabled <- (== Just "1") <$> ctxRaw ctx "NAGARE_NIX_CACHE_ENABLED"
  cdnEnabled <- (== Just "1") <$> ctxRaw ctx "NAGARE_CDN_ENABLED"
  adminApiEnabled <- (== Just "1") <$> ctxRaw ctx "NAGARE_ADMIN_API_ENABLED"
  lifecycleEventsEnabled <- (== Just "1") <$> ctxRaw ctx "NAGARE_LIFECYCLE_EVENTS_ENABLED"
  lifecycleDelivery <- (== Just "1") <$> ctxRaw ctx "NAGARE_LIFECYCLE_DELIVERY"
  csiSnapshotsEnabled <- either (ioError . userError . T.unpack) pure . parseCsiSnapshotsEnabled =<< ctxRaw ctx "NAGARE_CSI_SNAPSHOTS_ENABLED"
  projectNumber <- ctxOr ctx "NAGARE_PROJECT_NUMBER" ""
  nixCacheBucket <- ctxOr ctx "NAGARE_NIX_CACHE_BUCKET" (project <> "-nagare-nix-cache")
  nixCacheNarSizeThreshold <- either (ioError . userError . T.unpack) pure . parseNixCacheNarSizeThreshold . fmap T.pack =<< ctxRaw ctx "NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD"
  baseDomain <- ctxOr ctx "NAGARE_BASE_DOMAIN" "apps.example.com"
  contentDomains <- either (ioError . userError . T.unpack) pure (parseContentDomains baseDomain ctx)
  externalDomainTlsEnabled <- (== Just "1") <$> ctxRaw ctx "NAGARE_EXTERNAL_DOMAIN_TLS_ENABLED"
  ingress <- either (ioError . userError . T.unpack) pure . parseIngressMode =<< ctxRaw ctx "NAGARE_INGRESS"
  retainedDnsName <- ctxOr ctx "NAGARE_RETAINED_DNS_NAME" ""
  instanceName <- ctxOr ctx "NAGARE_INSTANCE_NAME" "nagare-01"
  serviceAccountId <- ctxOr ctx "NAGARE_SERVICE_ACCOUNT_ID" "nagare-node"
  machineType <- ctxOr ctx "NAGARE_MACHINE_TYPE" (defaultVmShape ^. #machineType)
  bootDiskType <- ctxOr ctx "NAGARE_BOOT_DISK_TYPE" (defaultVmShape ^. #bootDiskType)
  bootDiskSizeGb <- ctxOr ctx "NAGARE_BOOT_DISK_SIZE_GB" (defaultVmShape ^. #bootDiskSizeGb)
  dataDiskSizeGb <- ctxOr ctx "NAGARE_DATA_DISK_SIZE_GB" (defaultVmShape ^. #dataDiskSizeGb)
  targetPlatform <- ctxOr ctx "NAGARE_TARGET_PLATFORM" "linux/amd64"
  mode <- parseMode <$> ctxRaw ctx "NAGARE_MODE"
  localObjectStore <- ctxOr ctx "NAGARE_LOCAL_OBJECT_STORE" ""
  pulumiBackend <- parsePulumiBackendKind <$> ctxRaw ctx "NAGARE_PULUMI_BACKEND"
  pulumiBackendUrl <- ctxOr ctx "NAGARE_PULUMI_BACKEND_URL" ""
  pulumiBackendMember <- fmap T.pack <$> ctxRaw ctx "NAGARE_PULUMI_BACKEND_MEMBER"
  inventoryStore <- parseInventoryStoreKind <$> ctxRaw ctx "NAGARE_INVENTORY_STORE"
  inventoryStoreUrl <- ctxOr ctx "NAGARE_INVENTORY_STORE_URL" ""
  backupRecoveryPoint <- parseBackupRecoveryPoint <$> ctxRaw ctx "NAGARE_BACKUP_RECOVERY_POINT"
  acmeEmail <- ctxOr ctx "NAGARE_ACME_EMAIL" ""
  acmeDirectory <- ctxOr ctx "NAGARE_ACME_DIRECTORY" "production"
  platformVersion <- fmap T.pack <$> ctxRaw ctx "NAGARE_PLATFORM_VERSION"
  deployer <- fmap T.pack <$> ctxRaw ctx "NAGARE_DEPLOYER"
  operatorName <- fmap T.pack <$> ctxRaw ctx "NAGARE_OPERATOR"
  enTenants <- either (ioError . userError . T.unpack) pure (parseEnTenantDeclarations ctx)
  authIssuer <- either (ioError . userError . T.unpack) pure (parseAuthIssuer ctx)
  either (ioError . userError . T.unpack) (const (pure ())) (actorFromNames deployer operatorName)
  when (mode == Cloud && inventoryStore == InventoryStoreObject) (ioError (userError "NAGARE_INVENTORY_STORE=object is only for a local context"))
  pure
    TargetProfile
      { project = project
      , region = region
      , zone = zone
      , registryHost = registryHost
      , artifactRegistryId = registryId
      , imageBucket = imageBucket
      , backupBucket = backupBucket
      , nixCacheEnabled = nixCacheEnabled
      , cdnEnabled = cdnEnabled
      , adminApiEnabled = adminApiEnabled
      , lifecycleEventsEnabled = lifecycleEventsEnabled
      , lifecycleDelivery = lifecycleDelivery
      , csiSnapshotsEnabled = csiSnapshotsEnabled
      , projectNumber = projectNumber
      , nixCacheBucket = nixCacheBucket
      , nixCacheNarSizeThreshold = nixCacheNarSizeThreshold
      , baseDomain = baseDomain
      , contentDomains = contentDomains
      , externalDomainTlsEnabled = externalDomainTlsEnabled
      , ingress = ingress
      , retainedDnsName = retainedDnsName
      , instanceName = instanceName
      , serviceAccountId = serviceAccountId
      , machineType = machineType
      , bootDiskType = bootDiskType
      , bootDiskSizeGb = bootDiskSizeGb
      , dataDiskSizeGb = dataDiskSizeGb
      , targetPlatform = targetPlatform
      , mode = mode
      , localObjectStore = localObjectStore
      , pulumiBackend = pulumiBackend
      , pulumiBackendUrl = pulumiBackendUrl
      , pulumiBackendMember = pulumiBackendMember
      , inventoryStore = inventoryStore
      , inventoryStoreUrl = inventoryStoreUrl
      , backupRecoveryPoint = backupRecoveryPoint
      , acmeEmail = acmeEmail
      , acmeDirectory = acmeDirectory
      , platformVersion = platformVersion
      , deployer = deployer
      , operatorName = operatorName
      , enTenants = enTenants
      , authIssuer = authIssuer
      }

-- | Resolve the active context into a context name plus fully-derived
-- 'TargetProfile'. The argument is an explicit context name (fed by the
-- --context flag); 'Nothing' means NAGARE_CONTEXT, then current-context, then
-- in-repo profile, then defaults. Named-but-missing contexts throw to fail
-- closed.
resolveActiveTarget :: Maybe Text -> IO ActiveTarget
resolveActiveTarget arg = do
  e <- loadActiveContextMap arg
  case e of
    Left err -> ioError (userError (T.unpack err))
    Right (name, ctx) -> do
      profile <- resolveProfileFrom ctx
      -- The platform version is persisted release intent, not an operational
      -- override. In particular, a shell that sourced an older context must
      -- not make status or a later upgrade transaction observe that stale pin.
      let storedProfile = profileFromContextMap ctx
      pure
        ( ActiveTarget
            name
            ( profile
                & #platformVersion
                .~ (storedProfile ^. #platformVersion)
                & #externalDomainTlsEnabled
                .~ (storedProfile ^. #externalDomainTlsEnabled)
                & #ingress
                .~ (storedProfile ^. #ingress)
                & #nixCacheEnabled
                .~ (storedProfile ^. #nixCacheEnabled)
                & #cdnEnabled
                .~ (storedProfile ^. #cdnEnabled)
                & #adminApiEnabled
                .~ (storedProfile ^. #adminApiEnabled)
                & #lifecycleEventsEnabled
                .~ (storedProfile ^. #lifecycleEventsEnabled)
                & #lifecycleDelivery
                .~ (storedProfile ^. #lifecycleDelivery)
                & #csiSnapshotsEnabled
                .~ (storedProfile ^. #csiSnapshotsEnabled)
                & #projectNumber
                .~ (storedProfile ^. #projectNumber)
                & #nixCacheBucket
                .~ (storedProfile ^. #nixCacheBucket)
                & #nixCacheNarSizeThreshold
                .~ (storedProfile ^. #nixCacheNarSizeThreshold)
                & #inventoryStore
                .~ (storedProfile ^. #inventoryStore)
                & #inventoryStoreUrl
                .~ (storedProfile ^. #inventoryStoreUrl)
                & #backupRecoveryPoint
                .~ (storedProfile ^. #backupRecoveryPoint)
                & #pulumiBackend
                .~ (storedProfile ^. #pulumiBackend)
                & #pulumiBackendUrl
                .~ (storedProfile ^. #pulumiBackendUrl)
                & #pulumiBackendMember
                .~ (storedProfile ^. #pulumiBackendMember)
            )
        )

-- | Back-compat entry point for consumers that only need the target bundle.
resolveActiveContext :: Maybe Text -> IO TargetProfile
resolveActiveContext arg = (^. #profile) <$> resolveActiveTarget arg

-- | Back-compat entry point: resolve with no explicit context selection.
resolveTargetProfile :: IO TargetProfile
resolveTargetProfile = resolveActiveContext Nothing

-- | Attic v1 depends on GCS and a GCP HMAC credential, so enabling it in a
-- local context would describe resources that local bootstrap cannot provide.
validateNixCacheMode :: TargetProfile -> Either Text ()
validateNixCacheMode tp
  | tp ^. #nixCacheEnabled && tp ^. #mode == Local =
      Left "NAGARE_NIX_CACHE_ENABLED=1 is cloud-only; disable it for local contexts"
  | tp ^. #cdnEnabled && tp ^. #mode == Local =
      Left "NAGARE_CDN_ENABLED=1 is cloud-only; disable it for local contexts"
  | otherwise = Right ()

validateIngressMode :: TargetProfile -> Either Text ()
validateIngressMode tp = checkIngressMode (tp ^. #ingress) (tp ^. #mode == Local) (tp ^. #externalDomainTlsEnabled)

-- | The Kubernetes Secret (in the data-movement Job's namespace) holding the
-- local MinIO credentials (@AWS_ACCESS_KEY_ID@ / @AWS_SECRET_ACCESS_KEY@). EP-84
-- creates it in @cluster/local/minio/minio.yaml@; the @secretKeyRef@ env in the
-- MinIO data-movement Jobs references it by this name.
minioCredentialsSecret :: Text
minioCredentialsSecret = "nagare-minio-credentials"

-- | The object-store backend for a profile and a resolved backup bucket (EP-84,
-- MasterPlan 16 Integration Point 3). This is the __one place__ the cloud-vs-local
-- backend is chosen, from 'mode': 'Cloud' yields a 'GcsBackend' (the cloud path
-- is byte-for-byte unchanged); 'Local' parses 'localObjectStore' into a MinIO
-- endpoint+bucket and yields a 'MinioBackend'. A 'Local' profile whose
-- @NAGARE_LOCAL_OBJECT_STORE@ is unset/malformed is a 'Left' so the caller can
-- fail loudly rather than silently target GCS from a laptop.
storeBackendFor :: TargetProfile -> Text -> Either Text StoreBackend
storeBackendFor tp bucket = case tp ^. #mode of
  Cloud -> Right (GcsBackend (tp ^. #project) bucket)
  Local -> case parseLocalObjectStore (tp ^. #localObjectStore) of
    Just (endpoint, b) -> Right (MinioBackend (MinioRef endpoint b minioCredentialsSecret))
    Nothing ->
      Left
        ( "local mode (NAGARE_MODE=local) requires NAGARE_LOCAL_OBJECT_STORE to be set to "
            <> "\"<endpoint-url>/<bucket>\" (e.g. "
            <> "http://minio.nagare-system.svc.cluster.local:9000/nagare-backups); "
            <> "it is currently "
            <> (if T.null (tp ^. #localObjectStore) then "unset" else "malformed: " <> tp ^. #localObjectStore)
        )
