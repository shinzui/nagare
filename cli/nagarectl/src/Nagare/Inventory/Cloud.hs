-- | Typed cloud declarations and the Haskell/TypeScript registration contract.
--
-- Provider constructors remain in TypeScript.  This module owns the common
-- resource identities and checks the native registrations reported by that
-- program before a Pulumi plan can become reviewable.
module Nagare.Inventory.Cloud
  ( CloudAddress (..)
  , CloudResource (..)
  , CloudDeclarationBundle (..)
  , CloudCatalog (..)
  , CloudCatalogEntry (..)
  , CloudCatalogTemplateEntry (..)
  , NativeRegistration (..)
  , RegistrationClass (..)
  , RegistrationParityError (..)
  , compileCloudScope
  , expectedRegistrations
  , registrationsFromDeclarations
  , encodeRegistrationBundle
  , validateNativeRegistrationParity
  , encodeCloudDeclarationBundle
  , decodeCloudDeclarationBundle
  , decodeCloudCatalog
  , selectedCloudCatalog
  , withCloudInstanceName
  , withDelegatedDeployers
  , delegatedDeployerComponentName
  , withContentDomains
  , withAppBuckets
  , withCsiSnapshots
  , withForgeVerifier
  , contentDomainComponentName
  , withTunnelPerimeter
  , tunnelWebRuleKeys
  , cloudCatalogUrn
  , cloudBookkeepingRegistrations
  )
where

import Control.Monad (forM, forM_)
import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.Foldable (asum, traverse_)
import Data.Generics.Labels ()
import Data.List (find, nub, sortOn)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Inventory
import Nagare.Resource.Policy
import Nagare.Resource.Reference
import Nagare.Resource.Types
import Nagare.Resource.Wire

data CloudAddress
  = BucketAddress !Name
  | InstanceAddress !Name !Name !Name
  | PulumiAddress !Text
  deriving stock (Eq, Ord, Show, Generic)

data RegistrationClass
  = ManagedRegistration
  | NativeBookkeeping !Text
  deriving stock (Eq, Ord, Show, Generic)

data NativeRegistration = NativeRegistration
  { registrationResource :: !ResourceId
  , registrationPulumiType :: !Text
  , registrationPulumiName :: !Name
  , registrationPulumiUrn :: !Text
  , registrationSpecDigest :: !ContentDigest
  , registrationClass :: !RegistrationClass
  }
  deriving stock (Eq, Ord, Show, Generic)

data CloudResource = CloudResource
  { cloudLogicalKey :: !LogicalKey
  , cloudRole :: !Name
  , cloudAddress :: !CloudAddress
  , cloudAliases :: ![ProviderAddress]
  , cloudSpecDigest :: !ContentDigest
  , cloudLifecycle :: !LifecyclePolicy
  , cloudDataPolicy :: !DataPolicy
  , cloudSensitivity :: !Sensitivity
  , cloudDependencies :: ![Dependency]
  , cloudSource :: !SourceLocation
  , cloudNativeType :: !Text
  , cloudNativeName :: !Name
  , cloudNativeUrn :: !Text
  , cloudRegistrationClass :: !RegistrationClass
  }
  deriving stock (Eq, Ord, Show, Generic)

data CloudDeclarationBundle = CloudDeclarationBundle
  { cloudBundleVersion :: !Int
  , cloudContext :: !ContextId
  , cloudProject :: !Name
  , cloudStack :: !Name
  , cloudScope :: !ScopeId
  , cloudResources :: ![CloudResource]
  }
  deriving stock (Eq, Show, Generic)

data CloudCatalogEntry = CloudCatalogEntry
  { catalogKey :: !Name
  , catalogNativeType :: !Text
  , catalogNativeName :: !Name
  , catalogParent :: !(Maybe Name)
  , catalogLayer :: !Int
  }
  deriving stock (Eq, Show, Generic)

data CloudCatalog = CloudCatalog
  { catalogProject :: !Text
  , catalogFoundationManaged :: ![CloudCatalogEntry]
  , catalogNixCacheEnabled :: ![CloudCatalogEntry]
  , catalogImageEnabled :: ![CloudCatalogEntry]
  , catalogCdnEnabled :: ![CloudCatalogEntry]
  -- ^ The opt-in Google CDN load balancer; it fronts the VM, so it is admitted
  -- only with the image-enabled entries (F43).
  , catalogAdminApiReaderEnabled :: ![CloudCatalogEntry]
  -- ^ The admin API's dedicated read-only account and grants (EP-196, EP-198).
  , catalogLifecycleWorkerEnabled :: ![CloudCatalogEntry]
  -- ^ The lifecycle event worker's account and prefix-scoped grants (EP-235).
  , catalogLifecycleWorkerAdminApiEnabled :: ![CloudCatalogEntry]
  -- ^ The admin API reader's read of the lifecycle feed, declared by the
  -- worker only when the reader exists too (EP-279).
  , catalogDelegatedDeployerTemplate :: ![CloudCatalogTemplateEntry]
  -- ^ One delegated deployer's principal (EP-248 D6), with @{deployer}@ in
  -- its names; 'withDelegatedDeployers' instantiates it per delegation.
  , catalogDelegatedDeployers :: ![CloudCatalogEntry]
  -- ^ The instantiated entries, empty until 'withDelegatedDeployers'.
  , catalogContentDomainTemplate :: ![CloudCatalogTemplateEntry]
  -- ^ One content domain's zone, records and solver grant (EP-285), with
  -- @{domain}@ in its names; 'withContentDomains' instantiates it per domain.
  , catalogContentDomains :: ![CloudCatalogEntry]
  -- ^ The instantiated entries, empty until 'withContentDomains'.
  , catalogWorkloadIdentityTemplate :: ![CloudCatalogEntry]
  -- ^ The workload identity pool and provider (EP-284), present only with a bucket.
  , catalogAppBucketTemplate :: ![CloudCatalogTemplateEntry]
  -- ^ One app bucket (EP-284), with @{bucket}@ in its names.
  , catalogAppBucketGrantTemplate :: ![CloudCatalogTemplateEntry]
  -- ^ One grant's account and bindings, with @{bucket}@ and @{grant}@.
  , catalogAppBucketSignerTemplate :: ![CloudCatalogTemplateEntry]
  -- ^ A signing grant's token-creator binding, with @{bucket}@ and @{grant}@.
  , catalogAppBuckets :: ![CloudCatalogEntry]
  -- ^ The instantiated entries, empty until 'withAppBuckets'.
  , catalogCsiSnapshotsEnabled :: ![CloudCatalogEntry]
  -- ^ The disk CSI controller's account, roles and grants (EP-299).
  , catalogCsiSnapshots :: ![CloudCatalogEntry]
  -- ^ The declared entries, empty until 'withCsiSnapshots', with the pool when no
  -- bucket already declares it.
  , catalogForgeVerifierEnabled :: ![CloudCatalogEntry]
  -- ^ The Forge verifier's account and grants (EP-300).
  , catalogForgeVerifier :: ![CloudCatalogEntry]
  -- ^ The declared entries, empty until 'withForgeVerifier'.
  }
  deriving stock (Eq, Show, Generic)

-- | A catalog entry whose key, name and parent hold the @{deployer}@
-- placeholder, which a 'Name' cannot.
data CloudCatalogTemplateEntry = CloudCatalogTemplateEntry
  { templateKey :: !Text
  , templateNativeType :: !Text
  , templateNativeName :: !Text
  , templateParent :: !(Maybe Text)
  , templateLayer :: !Int
  }
  deriving stock (Eq, Show, Generic)

instance FromJSON CloudCatalogTemplateEntry where
  parseJSON = withObject "cloud catalog template entry" $ \o -> do
    name <- o .: "name"
    CloudCatalogTemplateEntry
      <$> o .:? "key" .!= name
      <*> o .: "type"
      <*> pure name
      <*> o .: "parent"
      <*> o .: "layer"

instance FromJSON CloudCatalogEntry where
  parseJSON = withObject "cloud catalog entry" $ \o -> do
    name <- o .: "name"
    CloudCatalogEntry
      <$> o .:? "key" .!= name
      <*> o .: "type"
      <*> pure name
      <*> o .: "parent"
      <*> o .: "layer"

decodeCloudCatalog :: ByteString -> Either Text CloudCatalog
decodeCloudCatalog bytes = do
  value <- first T.pack (eitherDecodeStrict bytes)
  catalog <- first T.pack (parseEither parser value)
  -- The template is checked as one instantiation, so its names are valid and
  -- its parents resolve.
  instantiated <- fmap (withForgeVerifier True . withCsiSnapshots True) $ withAppBuckets [("example", [("nagare-wl-example", True)])] =<< withContentDomains ["example-org"] =<< withDelegatedDeployers ["example"] catalog
  unless
    (all (T.isInfixOf "{deployer}" . templateNativeName) (catalogDelegatedDeployerTemplate catalog))
    (Left "cloud catalog has a delegated deployer entry that is not per deployer")
  unless
    (all (T.isInfixOf "{domain}" . templateNativeName) (catalogContentDomainTemplate catalog))
    (Left "cloud catalog has a content domain entry that is not per domain")
  let allEntries = catalogEntries instantiated
      keys = map catalogKey allEntries
      byKey = Map.fromList [(catalogKey entry, entry) | entry <- allEntries]
  unless (length keys == Map.size byKey) (Left "cloud catalog has duplicate logical keys")
  unless (not (null (catalogFoundationManaged catalog))) (Left "cloud catalog has no base resources")
  unless (catalogProject catalog == "nagare") (Left "cloud catalog project differs from the Pulumi program")
  forM_ allEntries $ \entry -> do
    unless (catalogLayer entry >= 0) (Left "cloud catalog has a negative dependency layer")
    forM_ (catalogParent entry) $ \parentName -> do
      parent <- maybe (Left "cloud catalog has an unknown parent") Right (Map.lookup parentName byKey)
      unless
        (catalogLayer parent < catalogLayer entry)
        (Left "cloud catalog parent is not in an earlier dependency layer")
  pure catalog
  where
    parser = withObject "cloud catalog" $ \o -> do
      version <- o .: "version"
      unless (version == (1 :: Int)) (fail "unsupported cloud catalog version")
      CloudCatalog
        <$> o .: "project"
        <*> o .: "foundationManaged"
        <*> o .: "nixCacheEnabled"
        <*> o .:? "imageEnabled" .!= []
        <*> o .:? "cdnEnabled" .!= []
        <*> o .:? "adminApiReaderEnabled" .!= []
        <*> o .:? "lifecycleWorkerEnabled" .!= []
        <*> o .:? "lifecycleWorkerAdminApiEnabled" .!= []
        <*> o .:? "delegatedDeployerEnabled" .!= []
        <*> pure []
        <*> o .:? "contentDomainEnabled" .!= []
        <*> pure []
        <*> o .:? "workloadIdentityEnabled" .!= []
        <*> o .:? "appBucketEnabled" .!= []
        <*> o .:? "appBucketGrantEnabled" .!= []
        <*> o .:? "appBucketSignerEnabled" .!= []
        <*> pure []
        <*> o .:? "csiSnapshotsEnabled" .!= []
        <*> pure []
        <*> o .:? "forgeVerifierEnabled" .!= []
        <*> pure []

-- | Every entry the catalog holds, instantiated delegated deployers included.
catalogEntries :: CloudCatalog -> [CloudCatalogEntry]
catalogEntries catalog =
  catalogFoundationManaged catalog
    <> catalogNixCacheEnabled catalog
    <> catalogImageEnabled catalog
    <> catalogCdnEnabled catalog
    <> catalogAdminApiReaderEnabled catalog
    <> catalogLifecycleWorkerEnabled catalog
    <> catalogLifecycleWorkerAdminApiEnabled catalog
    <> catalogDelegatedDeployers catalog
    <> catalogContentDomains catalog
    <> catalogAppBuckets catalog
    <> catalogCsiSnapshots catalog
    <> catalogForgeVerifier catalog

-- | The Pulumi name of one delegated deployer's component, as
-- @infra/pulumi/index.ts@ names it.
delegatedDeployerComponentName :: Text -> Text
delegatedDeployerComponentName deployer = "nagare-delegated-deployer-" <> deployer

-- | Instantiate the delegated deployer template once per deployer, as
-- @nagare:delegatedDeployers@ declares them (EP-248 D6).
withDelegatedDeployers :: [Text] -> CloudCatalog -> Either Text CloudCatalog
withDelegatedDeployers deployers catalog = do
  entries <- instantiateTemplate "{deployer}" "delegated deployer" deployers (catalogDelegatedDeployerTemplate catalog)
  pure catalog {catalogDelegatedDeployers = entries}

-- | The Pulumi name of one content domain's component, as
-- @infra/pulumi/index.ts@ names it from the domain's slug.
contentDomainComponentName :: Text -> Text
contentDomainComponentName slug = "nagare-content-" <> slug

-- | Instantiate the content domain template once per domain slug, as
-- @nagare:contentDomains@ lists them (EP-285).
withContentDomains :: [Text] -> CloudCatalog -> Either Text CloudCatalog
withContentDomains slugs catalog = do
  entries <- instantiateTemplate "{domain}" "content domain" slugs (catalogContentDomainTemplate catalog)
  pure catalog {catalogContentDomains = entries}

-- | Instantiate the app bucket templates (EP-284), as @nagare:appBuckets@
-- declares them: the workload identity pool once when any bucket exists, each
-- bucket by its declared name, each grant by its account ID, and the signer
-- binding only for a grant that signs URLs. A retired bucket keeps its entries.
withAppBuckets :: [(Text, [(Text, Bool)])] -> CloudCatalog -> Either Text CloudCatalog
withAppBuckets [] catalog = Right catalog {catalogAppBuckets = []}
withAppBuckets buckets catalog = do
  perBucket <- fmap concat . forM buckets $ \(bucket, grants) -> do
    own <- instantiateWith [("{bucket}", bucket)] ("app bucket " <> bucket) (catalogAppBucketTemplate catalog)
    perGrant <- fmap concat . forM grants $ \(grant, signs) -> do
      let replacements = [("{bucket}", bucket), ("{grant}", grant)]
      access <- instantiateWith replacements ("app bucket grant " <> grant) (catalogAppBucketGrantTemplate catalog)
      signer <- if signs then instantiateWith replacements ("app bucket signer " <> grant) (catalogAppBucketSignerTemplate catalog) else Right []
      pure (access <> signer)
    pure (own <> perGrant)
  pure catalog {catalogAppBuckets = catalogWorkloadIdentityTemplate catalog <> perBucket}

-- | Declare the disk CSI controller (EP-299). One pool serves both features, so
-- this runs after 'withAppBuckets' and adds the pool only when no bucket has.
withCsiSnapshots :: Bool -> CloudCatalog -> CloudCatalog
withCsiSnapshots False catalog = catalog {catalogCsiSnapshots = []}
withCsiSnapshots True catalog =
  catalog
    { catalogCsiSnapshots =
        (if null (catalogAppBuckets catalog) then catalogWorkloadIdentityTemplate catalog else [])
          <> catalogCsiSnapshotsEnabled catalog
    }

-- | Declare the Forge verifier, which needs the CSI controller's read role and pool.
withForgeVerifier :: Bool -> CloudCatalog -> CloudCatalog
withForgeVerifier declared catalog = catalog {catalogForgeVerifier = if declared then catalogForgeVerifierEnabled catalog else []}

instantiateWith :: [(Text, Text)] -> Text -> [CloudCatalogTemplateEntry] -> Either Text [CloudCatalogEntry]
instantiateWith replacements label template = forM template $ \entry -> do
  let replace raw = foldl' (\acc (placeholder, value) -> T.replace placeholder value acc) raw replacements
      named field raw = first (\reason -> label <> " has an invalid catalog " <> field <> ": " <> reason) (mkName (replace raw))
  key <- named "key" (templateKey entry)
  nativeName <- named "name" (templateNativeName entry)
  parent <- traverse (named "parent") (templateParent entry)
  pure (CloudCatalogEntry key (templateNativeType entry) nativeName parent (templateLayer entry))

instantiateTemplate :: Text -> Text -> [Text] -> [CloudCatalogTemplateEntry] -> Either Text [CloudCatalogEntry]
instantiateTemplate placeholder label values template =
  fmap concat . forM values $ \value -> forM template $ \entry -> do
    let named field raw = first (\reason -> label <> " " <> value <> " has an invalid catalog " <> field <> ": " <> reason) (mkName (T.replace placeholder value raw))
    key <- named "key" (templateKey entry)
    nativeName <- named "name" (templateNativeName entry)
    parent <- traverse (named "parent") (templateParent entry)
    pure (CloudCatalogEntry key (templateNativeType entry) nativeName parent (templateLayer entry))

selectedCloudCatalog :: Bool -> Bool -> Bool -> Bool -> Bool -> CloudCatalog -> [CloudCatalogEntry]
selectedCloudCatalog cacheEnabled imageEnabled cdnEnabled adminApiEnabled lifecycleEnabled catalog =
  catalogFoundationManaged catalog
    <> (if cacheEnabled then catalogNixCacheEnabled catalog else [])
    <> (if imageEnabled then catalogImageEnabled catalog else [])
    <> (if imageEnabled && cdnEnabled then catalogCdnEnabled catalog else [])
    <> (if adminApiEnabled then catalogAdminApiReaderEnabled catalog else [])
    <> (if lifecycleEnabled then catalogLifecycleWorkerEnabled catalog else [])
    <> (if adminApiEnabled && lifecycleEnabled then catalogLifecycleWorkerAdminApiEnabled catalog else [])
    <> catalogDelegatedDeployers catalog
    <> catalogContentDomains catalog
    <> catalogAppBuckets catalog
    <> catalogCsiSnapshots catalog
    <> catalogForgeVerifier catalog

-- | A tunnel context's perimeter (ADR 34): no internet-facing firewall rule, and no Cloud DNS zone or
-- record, since the domain's DNS is on Cloudflare. A context moved onto the tunnel names its retained
-- Cloud DNS zone (EP-243 D2) and keeps that zone, its records and its solver grants until a reviewed
-- retirement. @infra/pulumi@ omits the same members from @nagare:ingress@ and
-- @nagare:retainedDnsName@, and its parity test holds the two together.
-- | The internet-facing firewall rules a tunnel context does not declare (EP-241), and a move
-- collects at its commit (EP-243).
tunnelWebRuleKeys :: [Text]
tunnelWebRuleKeys = ["nagare-network-fw-web", "nagare-network-fw-lb-health", "nagare-network-fw-tailscale"]

withTunnelPerimeter :: Text -> CloudCatalog -> CloudCatalog
withTunnelPerimeter retainedDnsName catalog =
  catalog {catalogFoundationManaged = filter ((`notElem` omitted) . nameText . catalogKey) (catalogFoundationManaged catalog)}
  where
    omitted = tunnelWebRuleKeys <> (if T.null retainedDnsName then cloudDns else [])
    cloudDns = ["nagare-zone", "nagare-iam-dns-zone", "nagare-iam-dns-read", "nagare-wildcard", "nagare-apex"]

withCloudInstanceName :: Name -> CloudCatalog -> CloudCatalog
withCloudInstanceName instanceName catalog =
  catalog
    { catalogImageEnabled = map rename (catalogImageEnabled catalog)
    }
  where
    rename entry
      | catalogKey entry `elem` [known "nagare-instance", known "nagare-instance-vm"] =
          entry {catalogNativeName = instanceName}
      | otherwise = entry
    known = either (error . T.unpack) id . mkName

cloudCatalogUrn :: Name -> CloudCatalog -> CloudCatalogEntry -> Either Text Text
cloudCatalogUrn stack catalog entry = do
  ancestry <- go Set.empty entry
  pure
    ( "urn:pulumi:"
        <> nameText stack
        <> "::"
        <> catalogProject catalog
        <> "::"
        <> T.intercalate "$" ancestry
        <> "::"
        <> nameText (catalogNativeName entry)
    )
  where
    byKey = Map.fromList [(catalogKey member, member) | member <- catalogEntries catalog]
    go seen member
      | Set.member (catalogKey member) seen = Left "cloud catalog has a parent cycle"
      | otherwise = case catalogParent member of
          Nothing -> Right [catalogNativeType member]
          Just parentName -> do
            parent <-
              maybe
                (Left "cloud catalog has an unknown parent")
                Right
                (Map.lookup parentName byKey)
            prefix <- go (Set.insert (catalogKey member) seen) parent
            pure (prefix <> [catalogNativeType member])

-- Registrations for program resources outside the current reviewed layer keep
-- the TypeScript guard complete without assigning those resources an operation.
cloudBookkeepingRegistrations ::
  Name ->
  Bool ->
  Bool ->
  Bool ->
  Bool ->
  Bool ->
  CloudCatalog ->
  ContentDigest ->
  [NativeRegistration] ->
  Either Text [NativeRegistration]
cloudBookkeepingRegistrations stack cacheEnabled imageEnabled cdnEnabled adminApiEnabled lifecycleEnabled catalog digest managed = do
  owner <- mkScopeId Platform "cloud-bookkeeping"
  key <- mkLogicalKey "native-registration"
  let managedUrns = Set.fromList (map registrationPulumiUrn managed)
  forM_ managed $ \registration ->
    forM_ (findCatalogEntry registration) $ \entry -> do
      expected <- cloudCatalogUrn stack catalog entry
      unless
        (registrationPulumiUrn registration == expected)
        (Left "reviewed cloud registration URN differs from the program catalog")
  registrations <- forM (selectedCloudCatalog cacheEnabled imageEnabled cdnEnabled adminApiEnabled lifecycleEnabled catalog) $ \entry -> do
    urn <- cloudCatalogUrn stack catalog entry
    pure $
      if Set.member urn managedUrns
        then Nothing
        else
          Just
            ( NativeRegistration
                (mintResourceId owner key (catalogKey entry))
                (catalogNativeType entry)
                (catalogNativeName entry)
                urn
                digest
                (NativeBookkeeping "outside the current reviewed cloud layer")
            )
  pure (catMaybes registrations)
  where
    findCatalogEntry registration =
      find
        ( \entry ->
            catalogNativeType entry == registrationPulumiType registration
              && catalogNativeName entry == registrationPulumiName registration
        )
        (selectedCloudCatalog cacheEnabled imageEnabled cdnEnabled adminApiEnabled lifecycleEnabled catalog)

data RegistrationParityError
  = DuplicateDeclaredRegistration !ResourceId
  | DuplicateNativeRegistration !ResourceId
  | MissingNativeRegistration !NativeRegistration
  | UnexpectedNativeRegistration !NativeRegistration
  | NativeRegistrationMismatch !NativeRegistration !NativeRegistration
  deriving stock (Eq, Show, Generic)

compileCloudScope :: CloudDeclarationBundle -> Either (NonEmpty InventoryError) ScopeDeclaration
compileCloudScope bundle
  | cloudBundleVersion bundle /= 1 = Left (inventoryError "cloud-wire-version" "unsupported cloud declaration bundle version" :| [])
  | otherwise = mkScopeDeclaration (cloudScope bundle) [resourceBundle]
  where
    resourceBundle =
      ResourceBundle
        { declarations = map (Managed . managedResource) (cloudResources bundle)
        , exports = []
        , conditions = []
        , contributions = []
        , operations = []
        , grants = []
        }
    managedResource resource =
      ManagedResource
        { identity = resourceIdentity resource
        , owner = cloudScope bundle
        , executor = PulumiExecutor
        , address = providerAddress (cloudAddress resource)
        , aliases =
            filter
              (/= providerAddress (cloudAddress resource))
              (nativeAlias resource : cloudAliases resource)
        , spec = NativeObject (cloudSpecDigest resource)
        , lifecycle = cloudLifecycle resource
        , dataPolicy = cloudDataPolicy resource
        , sensitivity = cloudSensitivity resource
        , dependencies = cloudDependencies resource
        , delegations = []
        , source = cloudSource resource
        }
    resourceIdentity resource = mintResourceId (cloudScope bundle) (cloudLogicalKey resource) (cloudRole resource)
    nativeAlias = PulumiUrn . cloudNativeUrn

providerAddress :: CloudAddress -> ProviderAddress
providerAddress (BucketAddress name) = GlobalBucket name
providerAddress (InstanceAddress project zone name) = CloudInstance project zone name
providerAddress (PulumiAddress urn) = PulumiUrn urn

expectedRegistrations :: CloudDeclarationBundle -> [NativeRegistration]
expectedRegistrations bundle =
  sortOn
    registrationResource
    [ NativeRegistration
        { registrationResource = mintResourceId (cloudScope bundle) (cloudLogicalKey resource) (cloudRole resource)
        , registrationPulumiType = cloudNativeType resource
        , registrationPulumiName = cloudNativeName resource
        , registrationPulumiUrn = cloudNativeUrn resource
        , registrationSpecDigest = cloudSpecDigest resource
        , registrationClass = cloudRegistrationClass resource
        }
    | resource <- cloudResources bundle
    ]

-- | Recover the TypeScript registration mapping from compiled Pulumi-managed
-- declarations. The common scope remains authoritative for identity/policy;
-- the Pulumi URN alias supplies only the provider type and logical name.
registrationsFromDeclarations :: [Declaration] -> Either Text [NativeRegistration]
registrationsFromDeclarations declarations =
  sortOn registrationResource <$> traverse registration pulumiResources
  where
    pulumiResources = [resource | Managed resource <- declarations, resource ^. #executor == PulumiExecutor]
    registration resource = do
      urn <- case nub [value | PulumiUrn value <- resource ^. #address : resource ^. #aliases] of
        [value] -> Right value
        [] -> Left (resourceError resource "has no Pulumi URN address or alias")
        _ -> Left (resourceError resource "has more than one Pulumi URN address or alias")
      (nativeType, nativeName) <- parseUrn resource urn
      specDigest <- case resource ^. #spec of
        NativeObject digest -> Right digest
        _ -> Left (resourceError resource "does not use a native-object specification")
      pure
        NativeRegistration
          { registrationResource = resource ^. #identity
          , registrationPulumiType = nativeType
          , registrationPulumiName = nativeName
          , registrationPulumiUrn = urn
          , registrationSpecDigest = specDigest
          , registrationClass = ManagedRegistration
          }
    parseUrn resource urn = case reverse (T.splitOn "::" urn) of
      nameToken : qualifiedTypeToken : _ | "urn:pulumi:" `T.isPrefixOf` urn -> do
        nativeName <- first (const (resourceError resource "has an invalid Pulumi logical name")) (mkName nameToken)
        let typeToken = last (T.splitOn "$" qualifiedTypeToken)
        unless (not (T.null typeToken) && not (T.any (< ' ') typeToken)) (Left (resourceError resource "has an invalid Pulumi type token"))
        pure (typeToken, nativeName)
      _ -> Left (resourceError resource "has an invalid Pulumi URN")
    resourceError resource message = resourceIdText (resource ^. #identity) <> " " <> message

-- | Runtime wire document consumed by the Pulumi stack transformation. The
-- resource declarations have already been validated by composition; this
-- projection contains only the native mapping needed during registration.
encodeRegistrationBundle :: ContextId -> Name -> Name -> [ScopeId] -> [NativeRegistration] -> ByteString
encodeRegistrationBundle context project stack scopes registrations =
  either (error . T.unpack) id $
    canonicalValue $
      object
        [ "version" .= (1 :: Int)
        , "context" .= context
        , "project" .= project
        , "stack" .= stack
        , "scope" .= scopes
        , "resources" .= ([] :: [Value])
        , "registrations" .= registrations
        , "bundleDigest" .= contentDigest (either (error . T.unpack) id (canonicalValue (toJSON registrations)))
        ]

validateNativeRegistrationParity :: [NativeRegistration] -> [NativeRegistration] -> Either (NonEmpty RegistrationParityError) ()
validateNativeRegistrationParity declared native =
  case duplicateErrors <> comparisonErrors of
    [] -> Right ()
    err : rest -> Left (err :| rest)
  where
    declaredMap = Map.fromList [(registrationResource registration, registration) | registration <- declared]
    nativeMap = Map.fromList [(registrationResource registration, registration) | registration <- native]
    duplicateErrors =
      map DuplicateDeclaredRegistration (duplicates (map registrationResource declared))
        <> map DuplicateNativeRegistration (duplicates (map registrationResource native))
    comparisonErrors = concatMap compareOne (Map.keys (declaredMap <> nativeMap))
    compareOne resource = case (Map.lookup resource declaredMap, Map.lookup resource nativeMap) of
      (Just expected, Nothing) -> [MissingNativeRegistration expected]
      (Nothing, Just actual) -> [UnexpectedNativeRegistration actual]
      (Just expected, Just actual) | expected /= actual -> [NativeRegistrationMismatch expected actual]
      _ -> []

duplicates :: (Ord a) => [a] -> [a]
duplicates values = Map.keys (Map.filter (> (1 :: Int)) (Map.fromListWith (+) [(value, 1) | value <- values]))

encodeCloudDeclarationBundle :: CloudDeclarationBundle -> ByteString
encodeCloudDeclarationBundle = either (error . T.unpack) id . canonicalValue . toJSON

decodeCloudDeclarationBundle :: ByteString -> Either Text CloudDeclarationBundle
decodeCloudDeclarationBundle bytes = do
  bundle <- first T.pack (eitherDecodeStrict bytes)
  unless (cloudBundleVersion bundle == 1) (Left "unsupported cloud declaration bundle version")
  _ <- first (T.pack . show) (compileCloudScope bundle)
  first (T.pack . show) (validateNativeRegistrationParity (expectedRegistrations bundle) (expectedRegistrations bundle))
  pure bundle

instance ToJSON RegistrationClass where
  toJSON ManagedRegistration = String "managed"
  toJSON (NativeBookkeeping reason) = object ["bookkeeping" .= reason]

instance FromJSON RegistrationClass where
  parseJSON (String "managed") = pure ManagedRegistration
  parseJSON value = withObject "registration class" (\o -> NativeBookkeeping <$> o .: "bookkeeping") value

instance ToJSON NativeRegistration where
  toJSON registration =
    object
      [ "resourceId" .= registrationResource registration
      , "pulumiType" .= registrationPulumiType registration
      , "pulumiName" .= registrationPulumiName registration
      , "pulumiUrn" .= registrationPulumiUrn registration
      , "specDigest" .= registrationSpecDigest registration
      , "class" .= registrationClass registration
      ]

instance FromJSON NativeRegistration where
  parseJSON = withObject "native registration" $ \o ->
    NativeRegistration
      <$> o .: "resourceId"
      <*> o .: "pulumiType"
      <*> o .: "pulumiName"
      <*> o .: "pulumiUrn"
      <*> o .: "specDigest"
      <*> o .: "class"

instance ToJSON CloudAddress where
  toJSON (BucketAddress name) = object ["bucket" .= name]
  toJSON (InstanceAddress project zone name) = object ["instance" .= object ["project" .= project, "zone" .= zone, "name" .= name]]
  toJSON (PulumiAddress urn) = object ["pulumiUrn" .= urn]

instance FromJSON CloudAddress where
  parseJSON = withObject "cloud address" $ \o ->
    asum
      [ BucketAddress <$> o .: "bucket"
      , o .: "instance" >>= withObject "cloud instance" (\i -> InstanceAddress <$> i .: "project" <*> i .: "zone" <*> i .: "name")
      , PulumiAddress <$> o .: "pulumiUrn"
      ]

instance ToJSON CloudResource where
  toJSON resource =
    object
      [ "logicalKey" .= cloudLogicalKey resource
      , "role" .= cloudRole resource
      , "address" .= cloudAddress resource
      , "aliases" .= cloudAliases resource
      , "specDigest" .= cloudSpecDigest resource
      , "lifecycle" .= cloudLifecycle resource
      , "dataPolicy" .= cloudDataPolicy resource
      , "sensitivity" .= cloudSensitivity resource
      , "dependencies" .= cloudDependencies resource
      , "source" .= cloudSource resource
      , "pulumiType" .= cloudNativeType resource
      , "pulumiName" .= cloudNativeName resource
      , "pulumiUrn" .= cloudNativeUrn resource
      , "class" .= cloudRegistrationClass resource
      ]

instance FromJSON CloudResource where
  parseJSON = withObject "cloud resource" $ \o ->
    CloudResource
      <$> o .: "logicalKey"
      <*> o .: "role"
      <*> o .: "address"
      <*> o .:? "aliases" .!= []
      <*> o .: "specDigest"
      <*> o .: "lifecycle"
      <*> o .: "dataPolicy"
      <*> o .: "sensitivity"
      <*> o .:? "dependencies" .!= []
      <*> o .: "source"
      <*> o .: "pulumiType"
      <*> o .: "pulumiName"
      <*> o .: "pulumiUrn"
      <*> o .: "class"

instance ToJSON CloudDeclarationBundle where
  toJSON bundle =
    object
      [ "version" .= cloudBundleVersion bundle
      , "context" .= cloudContext bundle
      , "project" .= cloudProject bundle
      , "stack" .= cloudStack bundle
      , "scope" .= cloudScope bundle
      , "resources" .= cloudResources bundle
      , "registrations" .= expectedRegistrations bundle
      , "bundleDigest" .= contentDigest (either (error . T.unpack) id (canonicalValue (toJSON (expectedRegistrations bundle))))
      ]

instance FromJSON CloudDeclarationBundle where
  parseJSON = withObject "cloud declaration bundle" $ \o -> do
    version <- o .: "version"
    context <- o .: "context"
    project <- o .: "project"
    stack <- o .: "stack"
    scope <- o .: "scope"
    resources <- o .: "resources"
    supplied <- o .: "registrations"
    suppliedDigest <- o .: "bundleDigest"
    let bundle = CloudDeclarationBundle version context project stack scope resources
        expected = expectedRegistrations bundle
        expectedDigest = contentDigest (either (error . T.unpack) id (canonicalValue (toJSON expected)))
    unless (supplied == expected) (fail "native registrations disagree with cloud resources")
    unless (suppliedDigest == expectedDigest) (fail "native registration digest mismatch")
    validateUrns expected
    pure bundle

validateUrns :: [NativeRegistration] -> Parser ()
validateUrns = traverse_ $ \registration -> do
  let urn = registrationPulumiUrn registration
      expectedType = registrationPulumiType registration
      expectedName = nameText (registrationPulumiName registration)
  unless ("urn:pulumi:" `T.isPrefixOf` urn) (fail "native registration has an invalid Pulumi URN")
  case reverse (T.splitOn "::" urn) of
    actualName : actualType : _
      | actualName == expectedName && actualType == expectedType -> pure ()
      | otherwise -> fail "native registration type/name disagrees with its Pulumi URN"
    _ -> fail "native registration has an invalid Pulumi URN"
