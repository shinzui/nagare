-- | EP-299 M1: the disk CSI controller's derived identity, when it is declared, and
-- what may not already hold its Kubernetes account.
module CsiCloudAccessSpec (csiCloudAccessTests) where

import Data.Aeson (Value (..), eitherDecodeStrict, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.Either (isLeft, isRight)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.BucketCloudAccess (CloudAppBucket (..), catalogAppBucketGrants)
import Nagare.Inventory.Cloud
import Nagare.Inventory.CsiCloudAccess
import Nagare.Inventory.DelegatedPlanning (reservedNamespaceAdmits)
import Nagare.Inventory.DeployerDelegation (DelegationState (..), DeployerDelegation (..), acceptedDelegations, compileDelegationScope)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.FederationAccess
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (DataPolicy (Stateless), LifecyclePolicy (Retain), Sensitivity (Private))
import Nagare.Resource.Types
import Nagare.Test.Delegation (teamDelegation)
import ObjectBucketSpec (publications)
import Test.Tasty
import Test.Tasty.HUnit

csiCloudAccessTests :: TestTree
csiCloudAccessTests =
  testGroup
    "CSI cloud access"
    [ testCase "two contexts never share an account, a role or a disk prefix, whatever their length" $ do
        let long = T.replicate 60 "c"
        csiAccountId "intranet" /= csiAccountId "staging" @?= True
        csiResourcePrefix "intranet" /= csiResourcePrefix "staging" @?= True
        T.length (csiAccountId long) @?= 27
        -- The sidecars append "-" and a 36-character UID; Google allows 63.
        assertBool "a volume name is too long" (T.length (csiResourcePrefix long) + 37 <= 63)
        csiAccountEmail "acme" "intranet" @?= csiAccountId "intranet" <> "@acme.iam.gserviceaccount.com"
    , testCase "the derived config admits one subject and refuses a project number that is not one" $ do
        (key, value) <- either (assertFailure . T.unpack) pure (csiSnapshotsConfig "intranet" "123456789012")
        key @?= "nagare:csiSnapshots"
        case eitherDecodeStrict (TE.encodeUtf8 value) of
          Right (Object config) -> do
            KM.lookup "subject" config @?= Just (String "system:serviceaccount:nagare-csi:pd-controller")
            KM.lookup "projectNumber" config @?= Just (String "123456789012")
          other -> assertFailure (show other)
        [isLeft (csiSnapshotsConfig "intranet" number) | number <- ["", "acme-prod", "0123"]] @?= [True, True, True]
    , testCase "the identity waits for an accepted cluster, and once accepted outlives the flag" $ do
        let cluster = platform "kubeconfig" []
            installed = platform "cloud" [cloudMember "nagare-csi-snapshots"]
            unrelated = platform "cloud" [cloudMember "nagare-workload-identity"]
        csiCloudPhase False [cluster] @?= CsiCloudOff
        csiCloudPhase True [] @?= CsiCloudAwaitingCluster
        csiCloudPhase True [unrelated] @?= CsiCloudAwaitingCluster
        csiCloudPhase True [cluster, unrelated] @?= CsiCloudRequested
        csiCloudPhase False [cluster, installed] @?= CsiCloudInstalled
        map csiCloudDeclared [CsiCloudOff, CsiCloudAwaitingCluster, CsiCloudRequested, CsiCloudInstalled] @?= [False, False, True, True]
        csiFederationAccepted [installed] @?= False
        csiFederationAccepted [platform "cloud" [cloudMember "nagare-csi-snapshots-federation"]] @?= True
    , testCase "only the platform scope may hold the reserved namespace, and only once opted in" $ do
        let squatter = scopeOf Application "web" [kubernetes Application "web" "configmap" (Just "nagare-csi") "web"]
            creator = scopeOf Application "ns" [kubernetes Application "ns" "namespace" Nothing "nagare-csi"]
            driver = platform csiPlatformScope [kubernetes Platform csiPlatformScope "serviceaccount" (Just "nagare-csi") "pd-controller"]
            neighbour = scopeOf Application "web" [kubernetes Application "web" "configmap" (Just "nagare-csi-tools") "web"]
            installed = platform "cloud" [cloudMember "nagare-csi-snapshots"]
            conflicts requested scopes = length (csiReservationConflicts requested (byId scopes) [])
        conflicts False [squatter, creator] @?= 0
        conflicts True [squatter, creator] @?= 2
        conflicts False [installed, squatter] @?= 1
        conflicts True [installed, driver, neighbour] @?= 0
        let pinned kind name = scopeOf Standalone "csi-pin-personal-base" [kubernetes Standalone "csi-pin-personal-base" kind (Just "nagare-csi") name]
        conflicts True [installed, driver, pinned "configmap" "nagare-pin-0123"] @?= 0
        conflicts True [installed, driver, pinned "configmap" "pd-controller"] @?= 1
        conflicts True [installed, driver, pinned "serviceaccount" "nagare-pin-0123"] @?= 1
        length (csiReservationConflicts True Map.empty [kubernetes Application "old" "serviceaccount" (Just "nagare-csi") "pd-controller"]) @?= 1
        -- The head a review leaves is judged, not the one it starts from.
        length (csiProposalConflicts False (byId [installed]) [] [squatter] []) @?= 1
        length (csiProposalConflicts False (byId [squatter]) [] [installed] []) @?= 1
        length (csiProposalConflicts False (byId [squatter]) [] [installed] [scopeId squatter]) @?= 0
    , testCase "a delegation of the reserved namespace still decodes, and conflicts only once opted in" $ do
        let cluster = ok (mkResourceId "platform:cluster/cluster/local")
            system = ok (mkResourceId "platform:foundation/bootstrap/nagare-system")
            taken = teamDelegation & #namespaces .~ ("nagare-csi" :| [])
        (scope, _) <- either (assertFailure . T.unpack) pure (compileDelegationScope cluster system Nothing taken)
        Map.keys (acceptedDelegations (byId [scope])) @?= [taken ^. #name]
        csiReservationConflicts False (byId [scope]) [] @?= []
        assertBool "the delegation is not a conflict" (("delegation " <> taken ^. #name <> " owns the reserved namespace nagare-csi") `elem` csiReservationConflicts True (byId [scope]) [])
    , testCase "while only requested, a review may not add a holder; one already there blocks the identity alone" $ do
        let squatter = scopeOf Application "web" [kubernetes Application "web" "configmap" (Just "nagare-csi") "web"]
            other = scopeOf Application "api" [kubernetes Application "api" "configmap" (Just "personal") "api"]
            identity = platform "cloud" [cloudMember "nagare-csi-snapshots"]
            admits requested accepted change = isRight (reservedNamespaceAdmits requested (byId accepted) Map.empty (candidateOf accepted change))
        admits False [] squatter @?= True
        admits True [] squatter @?= False
        admits True [squatter] other @?= True
        admits True [squatter] identity @?= False
        admits False [identity] squatter @?= False
    , testCase "a fresh context declares the identity only after its cluster; buckets keep their intent and one pool" $ do
        raw <- BS.readFile "../../infra/pulumi/resource-catalog.json" >>= either (assertFailure . show) pure . decodeCloudCatalog
        let cluster = platform "kubeconfig" []
            issuer keyId = ("https://kubernetes.default.svc.cluster.local", object ["keys" .= [String keyId]])
            bucket = CloudAppBucket publications False
            stage requested buckets keyId scopes = do
              let csi = csiCloudDeclared (csiCloudPhase requested scopes)
              catalog <- withCsiSnapshots csi <$> withAppBuckets (catalogAppBucketGrants buckets) raw
              keys <- if csi || not (null buckets) then federationKeys "acme" "intranet" "123456789012" buckets csi False (issuer keyId) else Right noFederation
              pure (federationConfig keys, [(nameText (catalogNativeName entry), federationEntryKeys catalog keys entry) | entry <- selectedCloudCatalog False False False False False catalog])
            run requested buckets keyId scopes = either (assertFailure . T.unpack) pure (stage requested buckets keyId scopes)
            changed old new = [name | (name, keys) <- snd new, lookup name (snd old) /= Just keys]
            pools planned = length (filter ((== "nagare-workload-identity-pool") . fst) (snd planned))
        off <- run False [] "k1" []
        -- Before the kubeconfig, requesting changes neither the config nor one entry.
        waiting <- run True [] "k1" []
        waiting @?= off
        fst off @?= []
        csiOnly <- run True [] "k1" [cluster]
        bucketOnly <- run False [bucket] "k1" [cluster]
        shared <- run True [bucket] "k1" [cluster]
        map fst (fst csiOnly) @?= ["nagare:csiSnapshots", "nagare:workloadIdentity"]
        map fst (fst shared) @?= ["nagare:appBuckets", "nagare:csiSnapshots", "nagare:workloadIdentity"]
        map pools [off, csiOnly, bucketOnly, shared] @?= [0, 1, 1, 1]
        -- Enabling beside a bucket moves none of its entries, and nothing added hashes nothing.
        assertBool "an entry other than the controller's moved" (all ("nagare-csi-snapshots" `T.isPrefixOf`) (changed bucketOnly shared))
        length [() | (_, []) <- snd shared] @?= length (snd off)
        -- Accepted, it is planned the same again, with the flag or without it.
        let installed = platform "cloud" [cloudMember "nagare-csi-snapshots"]
        again <- run True [] "k1" [cluster, installed]
        kept <- run False [] "k1" [cluster, installed]
        again @?= csiOnly
        kept @?= csiOnly
        -- A rotated signing key rewrites the pool's entries, not the account or its roles.
        rotated <- run True [] "k2" [cluster, installed]
        changed csiOnly rotated @?= ["nagare-workload-identity", "nagare-workload-identity-pool", "nagare-workload-identity-provider"]
    , testCase "the Forge verifier's identity comes with the controller's, moves none of its entries, and is kept" $ do
        raw <- BS.readFile "../../infra/pulumi/resource-catalog.json" >>= either (assertFailure . show) pure . decodeCloudCatalog
        let cluster = platform "kubeconfig" []
            driver = platform "cloud" [cloudMember "nagare-csi-snapshots"]
            both = platform "cloud" [cloudMember "nagare-csi-snapshots", cloudMember "nagare-forge-verifier"]
            declares requested csi scopes = forgeCloudDeclared requested (csiCloudPhase csi scopes) scopes
            entries forge = do
              let catalog = withForgeVerifier forge (withCsiSnapshots True raw)
              keys <- federationKeys "acme" "intranet" "123456789012" [] True forge ("https://kubernetes.default.svc.cluster.local", object ["keys" .= [String "k1"]])
              pure [(nameText (catalogNativeName entry), federationEntryKeys catalog keys entry) | entry <- selectedCloudCatalog False False False False False catalog]
        [declares True True [], declares True True [cluster], declares True True [cluster, driver], declares False True [cluster, driver], declares False True [cluster, both], declares True False [cluster]] @?= [False, True, True, False, True, False]
        off <- either (assertFailure . T.unpack) pure (entries False)
        on <- either (assertFailure . T.unpack) pure (entries True)
        take (length off) on @?= off
        [map fst keys | (_, keys) <- drop (length off) on] @?= replicate 4 ["nagare:forgeVerifier"]
    , testCase "a live object or another pool provider refuses the first install" $ do
        let clean = LiveCsiIdentity {namespacePresent = False, accountPresent = False, roleBindings = [], poolProviders = ["kubernetes"]}
            claimed = LiveCsiIdentity {namespacePresent = True, accountPresent = True, roleBindings = ["admin"], poolProviders = ["kubernetes", "other"]}
        liveCsiConflicts False clean @?= []
        length (liveCsiConflicts False claimed) @?= 4
        length (liveCsiConflicts True claimed) @?= 1
    ]

candidateOf :: [ScopeDeclaration] -> ScopeDeclaration -> CompositionCandidate
candidateOf accepted change = ok (composeInventory (ok (mkScopeSnapshot fixtureBinding (Map.map (ok (mkScopeGeneration 1),) (byId accepted)) Map.empty)) (ReplaceScope change :| []))

byId :: [ScopeDeclaration] -> Map.Map ScopeId ScopeDeclaration
byId scopes = Map.fromList [(scopeId scope, scope) | scope <- scopes]

platform :: Text -> [ManagedResource] -> ScopeDeclaration
platform = scopeOf Platform

scopeOf :: ScopeKind -> Text -> [ManagedResource] -> ScopeDeclaration
scopeOf kind name members = ok (mkScopeDeclaration (ok (mkScopeId kind name)) [ResourceBundle (map Managed members) [] [] [] [] []])

cloudMember :: Text -> ManagedResource
cloudMember name = member Platform "cloud" name PulumiExecutor (PulumiUrn ("urn:pulumi:dev::nagare::nagare:env:NagareCsiSnapshots::" <> name))

kubernetes :: ScopeKind -> Text -> Text -> Maybe Text -> Text -> ManagedResource
kubernetes kind owner nativeKind namespace name =
  member kind owner (nativeKind <> "-" <> name) KubernetesExecutor (Kubernetes (ok (mkResourceId "platform:cluster/cluster/local")) "" (ok (mkName nativeKind)) (ok . mkName <$> namespace) (ok (mkName name)))

member :: ScopeKind -> Text -> Text -> Executor -> ProviderAddress -> ManagedResource
member kind owner role executor address =
  ManagedResource
    (mintResourceId scope (ok (mkLogicalKey "fixture")) (ok (mkName role)))
    scope
    executor
    address
    []
    (NativeObject (contentDigest (TE.encodeUtf8 role)))
    Retain
    Stateless
    Private
    []
    []
    (SourceLocation "test" "csi")
  where
    scope = ok (mkScopeId kind owner)

ok :: (Show e) => Either e a -> a
ok = either (error . show) id
