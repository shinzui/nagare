-- | Compile digest-pinned upstream release manifests to typed direct members.
-- The original YAML stays in the payload; review retains canonical native JSON.
module Nagare.Inventory.Components.Upstream
  ( UpstreamInput (..)
  , IssuerMode (..)
  , pinnedUpstreamInputs
  , configuredUpstreamInputs
  , configuredUpstreamInputsWithIssuer
  , bindNetCertManagerControllerImage
  , bindHostRegistryCredentials
  , tunnelDomainTemplate
  , tunnelUpstreamInputs
  , postureUpstreamInputs
  , compileUpstream
  )
where

import Control.Exception (IOException, try)
import Control.Monad (foldM)
import Data.Aeson (Value (..), encode, toJSON)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.List (foldl')
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import Nagare.Context.Posture (IngressPosture, tunnelPosture)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Kubernetes (bindKubernetesObject, kubernetesObjectIdentity)
import Nagare.Inventory.RegistryCredentials (registryControllerDelegation, registryHostIdentity)
import Nagare.Resource.Inventory
import Nagare.Resource.Kubernetes
import Nagare.Resource.Policy
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import System.FilePath ((</>))

data UpstreamInput = UpstreamInput
  { upstreamOwner :: !ScopeId
  , upstreamCluster :: !ResourceId
  , upstreamKey :: !LogicalKey
  , upstreamRoot :: !FilePath
  , upstreamFiles :: ![(FilePath, ContentDigest)]
  , upstreamNamespaces :: !(Map Name ResourceId)
  , upstreamTransferred :: !(Set ProviderAddress)
  , upstreamConfigMapData :: !(Map ProviderAddress (Map Text (Maybe Text)))
  , upstreamClusterIpServices :: !(Set.Set ProviderAddress)
  -- ^ Services rendered as @ClusterIP@ in a tunnel context, so ServiceLB binds no host port.
  , upstreamImageOverrides :: !(Map ProviderAddress (Map Text Text))
  , upstreamContainerArgs :: !(Map ProviderAddress (Map Text [Text]))
  -- ^ Arguments appended to named containers of a pinned Deployment, so a
  -- reviewed flag never edits the vendored manifest.
  , upstreamGenerated :: ![(SourceLocation, Value)]
  , upstreamAfter :: !(Map ProviderAddress [ProviderAddress])
  , upstreamExternalAfter :: !(Map ProviderAddress [ResourceId])
  , upstreamOrderDeployments :: !Bool
  , upstreamRegistryDelegations :: !(Map ProviderAddress ResourceId)
  }

data IssuerMode
  = CloudIssuer !Text !Text !Text !Bool
  | LocalIssuer
  deriving stock (Eq, Show)

bindHostRegistryCredentials :: ResourceId -> ResourceId -> [UpstreamInput] -> Either Text [UpstreamInput]
bindHostRegistryCredentials host cluster inputs = do
  unless
    (host == registryHostIdentity)
    (Left "registry controller delegation requires the canonical host identity")
  owner <- mkScopeId Platform "serving"
  address <- kubernetesAddress cluster "v1" "ServiceAccount" (Just "knative-serving") "controller"
  unless
    (length [input | input <- inputs, upstreamOwner input == owner] == 1)
    (Left "registry controller delegation requires one Serving component")
  pure
    [ if upstreamOwner input == owner
        then input {upstreamRegistryDelegations = Map.singleton address host}
        else input
    | input <- inputs
    ]

-- | Replace only the controller image in the pinned net-certmanager release.
-- The immutable reference is retained in the reviewed native Deployment.
bindNetCertManagerControllerImage ::
  ResourceId -> Text -> ResourceId -> [UpstreamInput] -> Either Text [UpstreamInput]
bindNetCertManagerControllerImage cluster image publication inputs = do
  address <-
    kubernetesAddress
      cluster
      "apps/v1"
      "Deployment"
      (Just "knative-serving")
      "net-certmanager-controller"
  let matching = [input | input <- inputs, upstreamOwner input == owner]
  unless
    (length matching == 1)
    (Left "configured bootstrap has no unique net-certmanager scope")
  pure
    [ if upstreamOwner input == owner
        then
          input
            { upstreamImageOverrides = Map.singleton address (Map.singleton "controller" image)
            , upstreamExternalAfter = Map.singleton address [publication]
            }
        else input
    | input <- inputs
    ]
  where
    owner = either (error . T.unpack) id (mkScopeId Platform "net-certmanager")

-- | The packaged release order is part of the bootstrap contract. A later
-- scope may contain custom resources served by an earlier release.
pinnedUpstreamInputs :: ResourceId -> FilePath -> [UpstreamInput]
pinnedUpstreamInputs cluster root =
  [ ( component
        "cert-manager"
        [("cluster/bootstrap/vendor/cert-manager-v1.20.2.yaml", "1ce11cae912adecc69e6bb623435fafc9ed21505f9efff98bd71d7b80f01db1f")]
        Set.empty
    )
      { -- EP-285: a Certificate owns the Secret it writes, so collecting it deletes its private key.
        upstreamContainerArgs =
          Map.singleton
            (either (error . T.unpack) id (kubernetesAddress cluster "apps/v1" "Deployment" (Just "cert-manager") "cert-manager"))
            (Map.singleton "cert-manager-controller" ["--enable-certificate-owner-ref=true"])
      }
  , component
      "serving"
      [ ("cluster/bootstrap/vendor/serving-crds-v1.22.0.yaml", "b7876869026e571fe41cef6c7345f37f8190a80f6a23b45010981347f97f97bc")
      , ("cluster/bootstrap/vendor/serving-core-v1.22.0.yaml", "86049684cb235763fc230763f2a0ca740f47ed47119b7851fab2da96cec1bf6e")
      ]
      ( Set.singleton
          ( either
              (error . T.unpack)
              id
              (kubernetesAddress cluster "v1" "ConfigMap" (Just "knative-serving") "config-certmanager")
          )
      )
  , component
      "kourier"
      [("cluster/bootstrap/vendor/kourier-v1.22.0.yaml", "6f050d6149020164e83aef96a4d9388534830b9c2943abdbbed816220fe8126c")]
      Set.empty
  , component
      "net-certmanager"
      [("cluster/bootstrap/vendor/net-certmanager-v1.14.0.yaml", "145ef639165b86a8ce8aa8eb62473961119374687633d05cfd1f52273ca6e702")]
      Set.empty
  ]
  where
    component name assets transferred =
      UpstreamInput
        { upstreamOwner = either (error . T.unpack) id (mkScopeId Platform name)
        , upstreamCluster = cluster
        , upstreamKey = either (error . T.unpack) id (mkLogicalKey name)
        , upstreamRoot = root
        , upstreamFiles = [(path, either (error . T.unpack) id (mkContentDigest digest)) | (path, digest) <- assets]
        , upstreamNamespaces = Map.empty
        , upstreamTransferred = transferred
        , upstreamConfigMapData = Map.empty
        , upstreamClusterIpServices = Set.empty
        , upstreamImageOverrides = Map.empty
        , upstreamContainerArgs = Map.empty
        , upstreamGenerated = []
        , upstreamAfter =
            if name == "serving"
              then
                Map.singleton
                  (either (error . T.unpack) id (kubernetesAddress cluster "apps/v1" "Deployment" (Just "knative-serving") "activator"))
                  [either (error . T.unpack) id (kubernetesAddress cluster "apps/v1" "Deployment" (Just "knative-serving") "autoscaler")]
              else Map.empty
        , upstreamExternalAfter = Map.empty
        , upstreamOrderDeployments = True
        , upstreamRegistryDelegations = Map.empty
        }

-- | Bind the context's Knative policy into the reviewed release members.
-- Patch bodies are packaged policy inputs; they are parsed before any native
-- object is observed or changed. The caller supplies a resolved domain,
-- registry, and the correct cloud/local certificate patch.
configuredUpstreamInputs ::
  ResourceId ->
  FilePath ->
  Text ->
  Text ->
  FilePath ->
  IO (Either Text [UpstreamInput])
configuredUpstreamInputs cluster root baseDomain registryHost certificatePatch =
  configuredUpstreamInputsWithTls cluster root baseDomain registryHost certificatePatch False

configuredUpstreamInputsWithTls ::
  ResourceId ->
  FilePath ->
  Text ->
  Text ->
  FilePath ->
  Bool ->
  IO (Either Text [UpstreamInput])
configuredUpstreamInputsWithTls cluster root baseDomain registryHost certificatePatch cloudTls = do
  let allowedCertificatePatches =
        [ "cluster/bootstrap/knative-serving/config-certmanager.yaml"
        , "cluster/bootstrap/local-tls/config-certmanager-local.yaml"
        ]
  if certificatePatch `notElem` allowedCertificatePatches
    then pure (Left "Knative certificate patch is not a packaged cloud/local policy input")
    else do
      network <- readPatch "cluster/bootstrap/knative-serving/config-network.yaml"
      localTls <-
        if cloudTls || certificatePatch == "cluster/bootstrap/local-tls/config-certmanager-local.yaml"
          then readPatch "cluster/bootstrap/knative-serving/config-network-tls.yaml"
          else pure (Right Map.empty)
      features <- readPatch "cluster/bootstrap/knative-serving/config-features.yaml"
      certificate <- readPatch certificatePatch
      pure $ do
        networkData <- network
        localTlsData <- localTls
        featureData <- features
        certificateData <- certificate
        when (cloudTls || certificatePatch == "cluster/bootstrap/local-tls/config-certmanager-local.yaml") $
          unless
            ( Map.lookup "external-domain-tls" localTlsData == Just (Just "Enabled")
                && Map.member "namespace-wildcard-cert-selector" localTlsData
            )
            (Left "local TLS policy must enable automatic domain TLS and its namespace selector")
        unless
          (validHost baseDomain && baseDomain /= "svc.cluster.local")
          (Left "Knative base domain is empty or malformed")
        unless
          (validHost registryHost)
          (Left "Knative registry host is empty or malformed")
        case pinnedUpstreamInputs cluster root of
          [certManager, serving, kourier, net] ->
            Right
              [ certManager
              , serving
                  { upstreamConfigMapData =
                      Map.fromList
                        [ (config "config-network", Map.union localTlsData networkData)
                        , (config "config-features", featureData)
                        , (config "config-domain", Map.fromList [(baseDomain, Just ""), ("svc.cluster.local", Nothing)])
                        ,
                          ( config "config-deployment"
                          , Map.singleton
                              "registriesSkippingTagResolving"
                              (Just ("kind.local,ko.local,dev.local," <> registryHost))
                          )
                        ]
                  }
              , kourier
                  { upstreamAfter =
                      Map.singleton
                        (deployment "kourier-system" "3scale-kourier-gateway")
                        [deployment "knative-serving" "net-kourier-controller"]
                  }
              , net
                  { upstreamConfigMapData = Map.singleton (config "config-certmanager") certificateData
                  , upstreamAfter =
                      Map.fromList
                        [ (certificateAddress "knative-selfsigned-ca", [issuer "selfsigned-cluster-issuer"])
                        , (issuer "knative-selfsigned-issuer", [certificateAddress "knative-selfsigned-ca"])
                        ]
                  }
              ]
          _ -> Left "pinned upstream release set is incomplete"
  where
    config name =
      either
        (error . T.unpack)
        id
        (kubernetesAddress cluster "v1" "ConfigMap" (Just "knative-serving") name)
    deployment namespaceName name =
      either
        (error . T.unpack)
        id
        (kubernetesAddress cluster "apps/v1" "Deployment" (Just namespaceName) name)
    issuer name =
      either
        (error . T.unpack)
        id
        (kubernetesAddress cluster "cert-manager.io/v1" "ClusterIssuer" Nothing name)
    certificateAddress name =
      either
        (error . T.unpack)
        id
        (kubernetesAddress cluster "cert-manager.io/v1" "Certificate" (Just "cert-manager") name)
    readPatch relative = do
      loaded <- try (BS.readFile (root </> relative)) :: IO (Either IOException ByteString)
      pure $ do
        bytes <- first (T.pack . show) loaded
        value <- first (T.pack . show) (Yaml.decodeEither' bytes)
        case value of
          Object top -> case KM.lookup "data" top of
            Just (Object entries) -> Map.fromList <$> traverse parseEntry (KM.toList entries)
            _ -> Left "Knative patch has no data object"
          _ -> Left "Knative patch is not an object"
    parseEntry (key, String value) = Right (Key.toText key, Just value)
    parseEntry _ = Left "Knative patch data must contain only strings"
    validHost value =
      not (T.null value)
        && T.all (\char -> char `elem` (['a' .. 'z'] <> ['A' .. 'Z'] <> ['0' .. '9'] <> ".-:")) value
        && not (T.isPrefixOf "." value || T.isSuffixOf "." value)

configuredUpstreamInputsWithIssuer ::
  ResourceId ->
  FilePath ->
  Text ->
  Text ->
  IssuerMode ->
  IO (Either Text [UpstreamInput])
configuredUpstreamInputsWithIssuer cluster root domain registry issuerMode = do
  let certificatePatch = case issuerMode of
        CloudIssuer {} -> "cluster/bootstrap/knative-serving/config-certmanager.yaml"
        LocalIssuer -> "cluster/bootstrap/local-tls/config-certmanager-local.yaml"
      cloudTls = case issuerMode of
        CloudIssuer _ _ _ enabled -> enabled
        LocalIssuer -> False
  configured <- configuredUpstreamInputsWithTls cluster root domain registry certificatePatch cloudTls
  issuer <- issuerComponent cluster root issuerMode
  pure $ do
    scopes <- configured
    issuerScope <- issuer
    case scopes of
      certManager : remaining -> Right (certManager : issuerScope : remaining)
      [] -> Left "configured upstream release set is empty"

-- | The upstream set for a tunnel context (ADR 34). Default names are one label below the
-- base, because the free edge certificate covers no deeper, and no DNS-01 issuer is installed:
-- Cloud DNS is not authoritative for a zone on Cloudflare, and no certificate is requested.
tunnelUpstreamInputs :: [UpstreamInput] -> [UpstreamInput]
tunnelUpstreamInputs = postureUpstreamInputs tunnelPosture

-- | The upstream set for a posture (EP-243): a context moving onto the tunnel flattens its names
-- and closes @kourier@ at different steps, and keeps its issuer until @kourier@ closes.
postureUpstreamInputs :: IngressPosture -> [UpstreamInput] -> [UpstreamInput]
postureUpstreamInputs posture =
  map flatten . filter (\input -> posture ^. #originIssuer || upstreamOwner input /= issuerOwner)
  where
    issuerOwner = either (error . T.unpack) id (mkScopeId Platform "certificate-issuer")
    flatten input =
      input
        { upstreamConfigMapData =
            if posture ^. #flatHosts then Map.mapWithKey withTemplate (upstreamConfigMapData input) else upstreamConfigMapData input
        , upstreamClusterIpServices =
            if posture ^. #kourierClosed && upstreamOwner input == kourierOwner
              then Set.singleton (either (error . T.unpack) id (kubernetesAddress (upstreamCluster input) "v1" "Service" (Just "kourier-system") "kourier"))
              else Set.empty
        }
    kourierOwner = either (error . T.unpack) id (mkScopeId Platform "kourier")
    withTemplate address entries
      | Kubernetes _ _ _ _ name <- address
      , nameText name == "config-network" =
          Map.insert "domain-template" (Just tunnelDomainTemplate) entries
      | otherwise = entries

-- | The gateway Service with no node exposure: 'ClusterIP', and without the fields only a
-- @LoadBalancer@ has. A firewall rule added by mistake then reaches nothing.
asClusterIpService :: Value -> Either Text Value
asClusterIpService (Object root) = case KM.lookup "spec" root of
  Just (Object spec) ->
    Right (Object (KM.insert "spec" (Object (KM.insert "type" (String "ClusterIP") (KM.delete "externalTrafficPolicy" spec))) root))
  _ -> Left "the kourier Service has no spec"
asClusterIpService _ = Left "the kourier Service is not an object"

-- | Knative's template for a one-label default name.
tunnelDomainTemplate :: Text
tunnelDomainTemplate = "{{.Name}}-{{.Namespace}}.{{.Domain}}"

issuerComponent :: ResourceId -> FilePath -> IssuerMode -> IO (Either Text UpstreamInput)
issuerComponent cluster root mode = do
  let (relative, expected, substitutions) = case mode of
        CloudIssuer directory email project _ ->
          ( "cluster/bootstrap/cert-manager/letsencrypt-dns.yaml.tmpl"
          , "25b037828d82f4b19a95c672df54e285f32e7a6056c406ac67327f070624f369"
          ,
            [ ("${NAGARE_ACME_DIRECTORY_URL}", directory)
            , ("${NAGARE_ACME_EMAIL}", email)
            , ("${CLOUDSDK_CORE_PROJECT}", project)
            ]
          )
        LocalIssuer ->
          ("cluster/bootstrap/local-tls/clusterissuer.yaml", "d7091c650e4fe1d91cb0b2860877da864c3e0095404a4da481417d6e91f291b9", [])
  loaded <- try (BS.readFile (root </> relative)) :: IO (Either IOException ByteString)
  pure $ do
    bytes <- first (T.pack . show) loaded
    digest <- mkContentDigest expected
    unless (contentDigest bytes == digest) (Left "packaged issuer manifest differs from its pinned digest")
    decoded <- first (T.pack . show) (TE.decodeUtf8' bytes)
    rendered <- foldM replaceOne decoded substitutions
    unless (not ("${" `T.isInfixOf` rendered)) (Left "issuer template has an unresolved placeholder")
    objects <- first (T.pack . show) (parseKubernetesManifest (SourceLocation (T.pack relative) "issuer") (TE.encodeUtf8 rendered))
    let issuerAddress name =
          either
            (error . T.unpack)
            id
            (kubernetesAddress cluster "cert-manager.io/v1" "ClusterIssuer" Nothing name)
        certificateAddress =
          either
            (error . T.unpack)
            id
            (kubernetesAddress cluster "cert-manager.io/v1" "Certificate" (Just "cert-manager") "nagare-local-ca")
        ordering = case mode of
          CloudIssuer {} -> Map.empty
          LocalIssuer ->
            Map.fromList
              [ (certificateAddress, [issuerAddress "nagare-local-selfsigned"])
              , (issuerAddress "nagare-local-ca", [certificateAddress])
              ]
    pure
      UpstreamInput
        { upstreamOwner = either (error . T.unpack) id (mkScopeId Platform "certificate-issuer")
        , upstreamCluster = cluster
        , upstreamKey = either (error . T.unpack) id (mkLogicalKey "certificate-issuer")
        , upstreamRoot = root
        , upstreamFiles = []
        , upstreamNamespaces = Map.empty
        , upstreamTransferred = Set.empty
        , upstreamConfigMapData = Map.empty
        , upstreamClusterIpServices = Set.empty
        , upstreamImageOverrides = Map.empty
        , upstreamContainerArgs = Map.empty
        , upstreamGenerated = objects
        , upstreamAfter = ordering
        , upstreamExternalAfter = Map.empty
        , upstreamOrderDeployments = True
        , upstreamRegistryDelegations = Map.empty
        }
  where
    replaceOne input (slot, value) = do
      unless
        (T.count slot input == 1 && not (T.null value) && not (T.any (`elem` ['\n', '\r']) value))
        (Left "issuer template has a missing slot or invalid context value")
      pure (T.replace slot (TE.decodeUtf8 (LBS.toStrict (encode (String value)))) input)

compileUpstream ::
  UpstreamInput ->
  IO (Either (NonEmpty InventoryError) (ResourceBundle, Map ResourceId (ManagedResource, ByteString)))
compileUpstream input = do
  loaded <- traverse loadOne (upstreamFiles input)
  pure $ do
    assets <- sequence loaded
    packaged <- concat <$> traverse compileAsset assets
    generated <- traverse compileOne (upstreamGenerated input)
    let members = packaged <> generated
    deduplicated <- foldl' keepIdentical (Right Map.empty) members
    let uniqueMembers = Map.elems deduplicated
        transferred =
          [ resource ^. #address
          | (resource, _) <- uniqueMembers
          , Set.member (resource ^. #address) (upstreamTransferred input)
          ]
        configured =
          [ resource ^. #address
          | (resource, _) <- uniqueMembers
          , Map.member (resource ^. #address) (upstreamConfigMapData input)
          ]
    unless
      (Set.fromList transferred == upstreamTransferred input)
      (Left (single (invalid "transferred upstream object is absent from the pinned release")))
    unless
      (Set.fromList configured == Map.keysSet (upstreamConfigMapData input))
      (Left (single (invalid "configured ConfigMap is absent from the pinned release")))
    unless
      ( Map.keysSet (upstreamImageOverrides input)
          `Set.isSubsetOf` Set.fromList
            [resource ^. #address | (resource, _) <- uniqueMembers]
      )
      (Left (single (invalid "image override target is absent from the pinned release")))
    unless
      ( Map.keysSet (upstreamContainerArgs input)
          `Set.isSubsetOf` Set.fromList
            [resource ^. #address | (resource, _) <- uniqueMembers]
      )
      (Left (single (invalid "container argument target is absent from the pinned release")))
    unless
      ( Map.keysSet (upstreamAfter input)
          `Set.isSubsetOf` Set.fromList
            [resource ^. #address | (resource, _) <- uniqueMembers]
      )
      (Left (single (invalid "upstream ordering target is absent from the component")))
    unless
      ( Map.keysSet (upstreamExternalAfter input)
          `Set.isSubsetOf` Set.fromList
            [resource ^. #address | (resource, _) <- uniqueMembers]
      )
      (Left (single (invalid "upstream external ordering target is absent from the component")))
    unless
      ( Map.keysSet (upstreamRegistryDelegations input)
          `Set.isSubsetOf` Set.fromList
            [resource ^. #address | (resource, _) <- uniqueMembers]
      )
      (Left (single (invalid "registry delegation target is absent from the component")))
    let retained = filter (\(resource, _) -> Set.notMember (resource ^. #address) (upstreamTransferred input)) uniqueMembers
        namespaceIds =
          Map.fromList
            [ (name, resource ^. #identity)
            | (resource, _) <- retained
            , Kubernetes _ "" kind Nothing name <- [resource ^. #address]
            , nameText kind == "namespace"
            ]
        dependencies = Map.union namespaceIds (upstreamNamespaces input)
        resourceIds = Map.fromList [(resource ^. #address, resource ^. #identity) | (resource, _) <- retained]
    unless
      (all (`Map.member` resourceIds) (concat (Map.elems (upstreamAfter input))))
      (Left (single (invalid "upstream ordering prerequisite is absent from the component")))
    let crdIds = [resource ^. #identity | (resource, _) <- retained, isCrd resource]
        deploymentIds = [resource ^. #identity | (resource, _) <- retained, isDeployment resource]
        prerequisites =
          [ resource ^. #identity
          | (resource, _) <- retained
          , not (isCrd resource || isDeployment resource || isWebhookCustomResource resource)
          ]
        ordered = map (addDependencies dependencies resourceIds crdIds deploymentIds prerequisites) retained
    let bundle = ResourceBundle (map (Managed . fst) ordered) [] [] [] [] []
    pure (bundle, Map.fromList [(resource ^. #identity, (resource, bytes)) | (resource, bytes) <- ordered])
  where
    invalid message =
      inventoryError "invalid-upstream-manifest" message
        & #scopes
        .~ [upstreamOwner input]
    single err = err :| []
    loadOne (relative, digest) = do
      readResult <- try (BS.readFile (upstreamRoot input </> relative)) :: IO (Either IOException ByteString)
      pure $ do
        bytes <- first (single . invalid . ("cannot read packaged upstream manifest: " <>) . T.pack . show) readResult
        unless
          (contentDigest bytes == digest)
          (Left (single (invalid "packaged upstream manifest differs from its pinned digest")))
        pure (relative, bytes)
    compileAsset (relative, bytes) = do
      objects <- first single (parseKubernetesManifest (SourceLocation (T.pack relative) "") bytes)
      traverse compileOne objects
    compileOne (location, released) = do
      -- Generated definitions ship an empty status. The controller owns it, and
      -- the adapter refuses an object that sets it.
      let value = case released of
            Object root -> Object (KM.delete "status" root)
            other -> other
      sourceBytes <- first (single . invalid) (canonicalValue value)
      let temporary = mintResourceId (upstreamOwner input) (upstreamKey input) (known "probe")
          template =
            KubernetesInput
              temporary
              (upstreamOwner input)
              (upstreamCluster input)
              value
              (contentDigest sourceBytes)
              Retain
              Stateless
              (sensitivityOf value)
              location
      probed <- first single (compileKubernetesObject template)
      configured <- case Map.lookup (probed ^. #address) (upstreamConfigMapData input) of
        Nothing
          | Set.member (probed ^. #address) (upstreamClusterIpServices input) -> first (single . invalid) (asClusterIpService value)
          | otherwise -> Right value
        Just entries -> first (single . invalid) (mergeConfigMapData entries value)
      imaged <- case Map.lookup (probed ^. #address) (upstreamImageOverrides input) of
        Nothing -> Right configured
        Just images -> first (single . invalid) (setDeploymentImages images configured)
      argued <- case Map.lookup (probed ^. #address) (upstreamContainerArgs input) of
        Nothing -> Right imaged
        Just extra -> first (single . invalid) (appendDeploymentArgs extra imaged)
      delegated <- case Map.lookup (probed ^. #address) (upstreamRegistryDelegations input) of
        Nothing -> Right argued
        Just host -> first (single . invalid) (registryGrant host argued)
      native <- first (single . invalid) (canonicalValue delegated)
      identity <-
        first
          (single . invalid)
          ( kubernetesObjectIdentity
              (upstreamOwner input)
              (upstreamKey input)
              (probed ^. #address)
          )
      let actual = template {resourceId = identity, inputObject = delegated, objectDigest = contentDigest native}
      (resource, bound) <- first single (bindKubernetesObject actual)
      unless (bound == native) (Left (single (invalid "upstream native bytes changed during binding")))
      let grants =
            maybe
              []
              (pure . registryControllerDelegation)
              (Map.lookup (probed ^. #address) (upstreamRegistryDelegations input))
      pure (resource {delegations = grants}, bound)
    known = either (error . T.unpack) id . mkName
    keepIdentical accumulated (resource, bytes) = do
      existing <- accumulated
      case Map.lookup (resource ^. #identity) existing of
        Nothing -> Right (Map.insert (resource ^. #identity) (resource, bytes) existing)
        Just (prior, priorBytes)
          | priorBytes == bytes
          , prior {source = resource ^. #source} == resource ->
              Right existing
          | otherwise ->
              Left
                ( single
                    ( invalid
                        ( "upstream assets give different content to "
                            <> resourceIdText (resource ^. #identity)
                        )
                    )
                )
    addDependencies dependencies resourceIds crdIds deploymentIds prerequisites (resource, bound) =
      let namespaceEdges = case resource ^. #address of
            Kubernetes _ _ _ (Just namespaceName) _ ->
              maybe [] (pure . OrderedAfter) (Map.lookup namespaceName dependencies)
            _ -> []
          crdEdges = if isCrd resource then [] else map OrderedAfter crdIds
          webhookEdges = if isWebhookCustomResource resource then map OrderedAfter deploymentIds else []
          prerequisiteEdges =
            if isDeployment resource && upstreamOrderDeployments input
              then map OrderedAfter prerequisites
              else []
          explicitIds =
            mapMaybe
              (`Map.lookup` resourceIds)
              (Map.findWithDefault [] (resource ^. #address) (upstreamAfter input))
          explicitEdges = map OrderedAfter explicitIds
          externalEdges =
            map
              OrderedAfter
              (Map.findWithDefault [] (resource ^. #address) (upstreamExternalAfter input))
          own = resource ^. #identity
          edges =
            filter
              (/= OrderedAfter own)
              (namespaceEdges <> crdEdges <> webhookEdges <> prerequisiteEdges <> explicitEdges <> externalEdges)
       in (resource {dependencies = Set.toList (Set.fromList edges <> Set.fromList (resource ^. #dependencies))}, bound)

registryGrant :: ResourceId -> Value -> Either Text Value
registryGrant host (Object root)
  | host == registryHostIdentity
  , KM.lookup "apiVersion" root == Just (String "v1")
  , KM.lookup "kind" root == Just (String "ServiceAccount")
  , Just (Object metadata) <- KM.lookup "metadata" root
  , KM.lookup "namespace" metadata == Just (String "knative-serving")
  , KM.lookup "name" metadata == Just (String "controller") = do
      annotations <- case KM.lookup "annotations" metadata of
        Nothing -> Right KM.empty
        Just (Object values) -> Right values
        _ -> Left "registry controller annotations are malformed"
      let value = String (resourceIdText host)
          key = "nagare.dev/registry-credential-controller"
          -- Pods inherit these references at admission, before timer refresh.
          pullSecrets = Array (V.singleton (Object (KM.singleton "name" (String "nagare-registry-pull"))))
      unless
        (KM.lookup key annotations `elem` [Nothing, Just value])
        (Left "registry controller grant conflicts with a preexisting annotation")
      unless
        (KM.lookup "imagePullSecrets" root `elem` [Nothing, Just (Array V.empty), Just pullSecrets])
        (Left "registry controller grant conflicts with preexisting image pull references")
      pure
        ( Object
            ( KM.insert
                "metadata"
                ( Object
                    ( KM.insert
                        "annotations"
                        (Object (KM.insert key value annotations))
                        metadata
                    )
                )
                (KM.insert "imagePullSecrets" pullSecrets root)
            )
        )
registryGrant _ _ = Left "registry delegation targets only the named Serving controller ServiceAccount"

isCrd :: ManagedResource -> Bool
isCrd resource = case resource ^. #address of
  Kubernetes _ "apiextensions.k8s.io" kind Nothing _ -> nameText kind == "customresourcedefinition"
  _ -> False

isDeployment :: ManagedResource -> Bool
isDeployment resource = case resource ^. #address of
  Kubernetes _ "apps" kind (Just _) _ -> nameText kind == "deployment"
  _ -> False

isWebhookCustomResource :: ManagedResource -> Bool
isWebhookCustomResource resource = case resource ^. #address of
  Kubernetes _ group _ _ _ ->
    group
      `elem` ["caching.internal.knative.dev", "networking.internal.knative.dev", "serving.knative.dev", "cert-manager.io"]
  _ -> False

sensitivityOf :: Value -> Sensitivity
sensitivityOf (Object root) | KM.lookup "kind" root == Just (String "Secret") = Secret
sensitivityOf _ = Private

setDeploymentImages :: Map Text Text -> Value -> Either Text Value
setDeploymentImages images (Object root)
  | KM.lookup "kind" root == Just (String "Deployment") = do
      spec <- objectField "spec" root
      template <- objectField "template" spec
      podSpec <- objectField "spec" template
      containers <- case KM.lookup "containers" podSpec of
        Just (Array entries) -> Right entries
        _ -> Left "image override Deployment has no container array"
      let found =
            [ containerName
            | Object container <- V.toList containers
            , Just (String containerName) <- [KM.lookup "name" container]
            ]
      unless
        (Map.keysSet images `Set.isSubsetOf` Set.fromList found)
        (Left "image override names a container absent from the Deployment")
      updated <- traverse replaceContainer containers
      let podSpec' = KM.insert "containers" (Array updated) podSpec
          template' = KM.insert "spec" (Object podSpec') template
          spec' = KM.insert "template" (Object template') spec
      pure (Object (KM.insert "spec" (Object spec') root))
  where
    objectField name parent = case KM.lookup name parent of
      Just (Object value) -> Right value
      _ -> Left ("image override Deployment lacks " <> Key.toText name)
    replaceContainer (Object container) = case KM.lookup "name" container of
      Just (String name) -> case Map.lookup name images of
        Nothing -> Right (Object container)
        Just image -> do
          unless (immutable image) (Left "image override must use an immutable sha256 digest")
          pure (Object (KM.insert "image" (String image) container))
      _ -> Left "image override Deployment has an unnamed container"
    replaceContainer _ = Left "image override Deployment has a malformed container"
    immutable image = case T.splitOn "@sha256:" image of
      [repository, digest] ->
        not (T.null repository)
          && T.length digest == 64
          && T.all (`elem` (['0' .. '9'] <> ['a' .. 'f'])) digest
      _ -> False
setDeploymentImages _ _ = Left "image override targets a non-Deployment object"

-- | Append arguments to named containers of a Deployment. Each container must
-- exist and must not already carry the argument's flag.
appendDeploymentArgs :: Map Text [Text] -> Value -> Either Text Value
appendDeploymentArgs extra (Object root)
  | KM.lookup "kind" root == Just (String "Deployment") = do
      spec <- field "spec" root
      template <- field "template" spec
      podSpec <- field "spec" template
      containers <- case KM.lookup "containers" podSpec of
        Just (Array entries) -> Right entries
        _ -> Left "container argument Deployment has no container array"
      let named = [name | Object container <- V.toList containers, Just (String name) <- [KM.lookup "name" container]]
      unless (Map.keysSet extra `Set.isSubsetOf` Set.fromList named) (Left "container argument names a container absent from the Deployment")
      updated <- traverse append containers
      let podSpec' = KM.insert "containers" (Array updated) podSpec
          template' = KM.insert "spec" (Object podSpec') template
      pure (Object (KM.insert "spec" (Object (KM.insert "template" (Object template') spec)) root))
  where
    field name parent = case KM.lookup name parent of
      Just (Object value) -> Right value
      _ -> Left ("container argument Deployment lacks " <> Key.toText name)
    append (Object container) = case KM.lookup "name" container >>= \case String name -> Map.lookup name extra; _ -> Nothing of
      Nothing -> Right (Object container)
      Just added -> do
        existing <- case KM.lookup "args" container of
          Nothing -> Right []
          Just (Array values) -> traverse (\case String arg -> Right arg; _ -> Left "container argument is not a string") (V.toList values)
          Just _ -> Left "container args are not a list"
        let flag = T.takeWhile (/= '=')
        when (any ((`elem` map flag existing) . flag) added) (Left "container argument repeats a flag the pinned release sets")
        pure (Object (KM.insert "args" (toJSON (existing <> added)) container))
    append _ = Left "container argument Deployment has a malformed container"
appendDeploymentArgs _ _ = Left "container argument targets a non-Deployment object"

mergeConfigMapData :: Map Text (Maybe Text) -> Value -> Either Text Value
mergeConfigMapData entries (Object root)
  | KM.lookup "kind" root == Just (String "ConfigMap") = do
      current <- case KM.lookup "data" root of
        Just (Object dataFields) -> Right dataFields
        _ -> Left "configured upstream ConfigMap has no data object"
      let changed =
            foldl'
              ( \fields (key, value) -> case value of
                  Just textValue -> KM.insert (Key.fromText key) (String textValue) fields
                  Nothing -> KM.delete (Key.fromText key) fields
              )
              current
              (Map.toAscList entries)
      pure (Object (KM.insert "data" (Object changed) root))
mergeConfigMapData _ _ = Left "upstream data overlay targets a non-ConfigMap object"
