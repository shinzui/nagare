-- | EP-299 M1: the persistent disk CSI controller's keyless Google identity.
--
-- The controller runs as one Kubernetes account, 'csiControllerSubject', and the
-- context's workload identity pool federates it to its own Google account
-- (@infra/pulumi/src/components/NagareCsiSnapshots.ts@). Every name is derived
-- here from the context, so two contexts of one project never share an account,
-- a role or a disk.
--
-- The grant trusts whoever may create that Kubernetes account, so its namespace is
-- reserved: 'csiReservationConflicts' is checked when a review is planned and
-- again at admission.
module Nagare.Inventory.CsiCloudAccess
  ( csiNamespace
  , csiControllerAccount
  , csiControllerSubject
  , csiPlatformScope
  , csiAccountId
  , csiAccountEmail
  , csiResourcePrefix
  , validateCsiSnapshots
  , CsiCloudPhase (..)
  , csiCloudPhase
  , csiCloudDeclared
  , csiSnapshotsConfig
  , forgeVerifierSubject
  , forgeVerifierEmail
  , forgeVerifierConfig
  , ForgeNamespace (..)
  , forgeSelection
  , forgeCloudDeclared
  , forgeNamespaceKept
  , acceptedForgeNamespace
  , holdsCsiIdentity
  , csiFederationAccepted
  , csiReservationConflicts
  , csiProposalConflicts
  , LiveCsiIdentity (..)
  , liveCsiConflicts
  )
where

import Data.Aeson (object, (.=))
import Data.Char (isAsciiLower, isDigit)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.CsiScopes (isCsiPinScope)
import Nagare.Inventory.DeployerDelegation (acceptedDelegations)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Inventory
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Target (Mode (Local), TargetProfile)

csiNamespace :: Text
csiNamespace = "nagare-csi"

csiControllerAccount :: Text
csiControllerAccount = "pd-controller"

csiControllerSubject :: Text
csiControllerSubject = "system:serviceaccount:" <> csiNamespace <> ":" <> csiControllerAccount

-- | The one scope that may own anything in 'csiNamespace' but a pin's record.
csiPlatformScope :: Text
csiPlatformScope = "csi-snapshots"

contextDigest :: Text -> Text
contextDigest = digestText . contentDigest . TE.encodeUtf8

csiAccountId :: Text -> Text
csiAccountId context = "nagare-csi-" <> T.take 16 (contextDigest context)

csiAccountEmail :: Text -> Text -> Text
csiAccountEmail project context = csiAccountId context <> "@" <> project <> ".iam.gserviceaccount.com"

-- | What every disk and snapshot of this context's controller is named after: the
-- sidecars add @-@ and a UID, within Google's 63 characters, and the grant's
-- condition admits only names that start with it.
csiResourcePrefix :: Text -> Text
csiResourcePrefix context = "nagare-csi-" <> T.take 10 (contextDigest context)

-- | CSI snapshots are Google persistent disks, and federation names the project by
-- its number.
validateCsiSnapshots :: TargetProfile -> Either Text ()
validateCsiSnapshots tp
  | not (tp ^. #csiSnapshotsEnabled) = void (forgeSelection tp)
  | tp ^. #mode == Local = Left "NAGARE_CSI_SNAPSHOTS_ENABLED=1 is cloud-only; disable it for local contexts"
  | not (isProjectNumber (tp ^. #projectNumber)) =
      Left "CSI snapshots need the project's numeric number; pass --project-number"
  | otherwise = void (forgeSelection tp)

isProjectNumber :: Text -> Bool
isProjectNumber number = not (T.null number) && T.all isDigit number && not ("0" `T.isPrefixOf` number)

-- | Whether the cloud review declares the controller's identity.
data CsiCloudPhase
  = CsiCloudOff
  | -- | Requested, but no cluster is accepted yet, so there is no issuer to trust.
    -- The cloud, host and kubeconfig stages come first.
    CsiCloudAwaitingCluster
  | -- | Requested on an accepted cluster and not installed.
    CsiCloudRequested
  | -- | Accepted. Kept whatever the profile says, until an explicit teardown.
    CsiCloudInstalled
  deriving stock (Eq, Show, Generic)

csiCloudPhase :: Bool -> [ScopeDeclaration] -> CsiCloudPhase
csiCloudPhase requested scopes
  | any holdsCsiIdentity scopes = CsiCloudInstalled
  | not requested = CsiCloudOff
  | any (platformScope "kubeconfig") scopes = CsiCloudRequested
  | otherwise = CsiCloudAwaitingCluster

csiCloudDeclared :: CsiCloudPhase -> Bool
csiCloudDeclared = (`elem` [CsiCloudRequested, CsiCloudInstalled])

platformScope :: Text -> ScopeDeclaration -> Bool
platformScope name scope = scopeKind (scopeId scope) == Platform && nameText (scopeName (scopeId scope)) == name

holdsCsiIdentity :: ScopeDeclaration -> Bool
holdsCsiIdentity = holdsMember "nagare-csi-snapshots"

-- | Whether Google already trusts the controller's subject. Until it does, each cloud
-- stage checks that nothing else holds that subject.
csiFederationAccepted :: [ScopeDeclaration] -> Bool
csiFederationAccepted = any (holdsMember "nagare-csi-snapshots-federation")

holdsMember :: Text -> ScopeDeclaration -> Bool
holdsMember member scope =
  platformScope "cloud" scope
    && or
      [ ("::" <> member) `T.isSuffixOf` urn
      | bundle <- scopeBundles scope
      , Managed resource <- bundle ^. #declarations
      , PulumiUrn urn <- [resource ^. #address]
      ]

-- | @nagare:csiSnapshots@. The recorded project number is compared with the
-- project's own by the Pulumi program.
csiSnapshotsConfig :: Text -> Text -> Either Text (Text, Text)
csiSnapshotsConfig context projectNumber = do
  unless
    (isProjectNumber projectNumber)
    (Left "CSI snapshots need the project's number: set it with nagarectl context create NAME --force --project-number NUMBER --save-plan DIR")
  value <-
    canonicalValue
      ( object
          [ "projectNumber" .= projectNumber
          , "subject" .= csiControllerSubject
          , "accountId" .= csiAccountId context
          , "roleSuffix" .= T.take 16 (contextDigest context)
          , "resourcePrefix" .= csiResourcePrefix context
          ]
      )
  pure ("nagare:csiSnapshots", TE.decodeUtf8 value)

-- | The verifier's own Kubernetes account, in the namespace reserved for federated ones.
forgeVerifierSubject :: Text
forgeVerifierSubject = "system:serviceaccount:" <> csiNamespace <> ":forge-verifier"

forgeAccountId :: Text -> Text
forgeAccountId context = "nagare-forge-" <> T.take 16 (contextDigest context)

forgeVerifierEmail :: Text -> Text -> Text
forgeVerifierEmail project context = forgeAccountId context <> "@" <> project <> ".iam.gserviceaccount.com"

-- | @nagare:forgeVerifier@: a read-only account beside the controller's, using its read role.
forgeVerifierConfig :: Text -> Text -> Either Text (Text, Text)
forgeVerifierConfig context projectNumber = do
  unless (isProjectNumber projectNumber) (Left "the Forge verifier needs the project's number")
  value <-
    canonicalValue
      ( object
          [ "projectNumber" .= projectNumber
          , "subject" .= forgeVerifierSubject
          , "accountId" .= forgeAccountId context
          , "roleSuffix" .= T.take 16 (contextDigest context)
          ]
      )
  pure ("nagare:forgeVerifier", TE.decodeUtf8 value)

-- | The one namespace whose builds may use restored disks, and Kotei's Kubernetes account.
data ForgeNamespace = ForgeNamespace
  { namespace :: !Text
  , accountNamespace :: !Text
  , accountName :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | NAGARE_FORGE_NAMESPACE and NAGARE_FORGE_ACCOUNT, both or neither.
forgeSelection :: TargetProfile -> Either Text (Maybe ForgeNamespace)
forgeSelection tp = case (tp ^. #forgeNamespace, T.splitOn "/" (tp ^. #forgeAccount)) of
  ("", [""]) -> Right Nothing
  (_, [""]) -> Left "NAGARE_FORGE_NAMESPACE needs NAGARE_FORGE_ACCOUNT, Kotei's service account as NAMESPACE/NAME"
  ("", _) -> Left "NAGARE_FORGE_ACCOUNT needs NAGARE_FORGE_NAMESPACE"
  (namespace, [accountNamespace, accountName]) -> do
    unless (tp ^. #csiSnapshotsEnabled) (Left "a Forge namespace needs NAGARE_CSI_SNAPSHOTS_ENABLED=1")
    unless (all label [namespace, accountNamespace, accountName]) (Left "NAGARE_FORGE_NAMESPACE and NAGARE_FORGE_ACCOUNT must be Kubernetes names")
    when (namespace `elem` ["default", csiNamespace] || "kube-" `T.isPrefixOf` namespace || "nagare-" `T.isPrefixOf` namespace) (Left ("the Forge namespace may not be " <> namespace))
    Right (Just ForgeNamespace {namespace, accountNamespace, accountName})
  _ -> Left "NAGARE_FORGE_ACCOUNT must be Kotei's service account as NAMESPACE/NAME"
  where
    label name = not (T.null name) && T.length name <= 40 && T.all (\c -> isAsciiLower c || isDigit c || c == '-') name && T.head name /= '-' && T.last name /= '-'

-- | Whether the cloud review declares the verifier's identity: once accepted it is kept.
forgeCloudDeclared :: Bool -> CsiCloudPhase -> [ScopeDeclaration] -> Bool
forgeCloudDeclared requested phase scopes = csiCloudDeclared phase && (requested || any (holdsMember "nagare-forge-verifier") scopes)

-- | An installed Forge namespace holds builds and their disks, so a changed or cleared
-- setting may not remove it.
forgeNamespaceKept :: Maybe ForgeNamespace -> [ScopeDeclaration] -> Either Text ()
forgeNamespaceKept wanted scopes = case [name | (name, _, _) <- concatMap installedForge scopes, Just name /= fmap (^. #namespace) wanted] of
  [] -> Right ()
  name : _ -> Left ("the Forge namespace " <> name <> " is installed and holds Kotei's builds; set NAGARE_FORGE_NAMESPACE back to it")

-- | The accepted Forge namespace as its cluster and identity. The workload whose disk becomes
-- the pinned snapshot runs there, because a snapshot is restored only in its own namespace.
acceptedForgeNamespace :: ScopeSnapshot -> Text -> Either Text (ResourceId, ResourceId)
acceptedForgeNamespace snapshot requested =
  case [(cluster, identity) | (_, scope) <- Map.elems (snapshotScopes snapshot), (name, cluster, identity) <- installedForge scope, name == requested] of
    [found] -> Right found
    _ -> Left (requested <> " is not the accepted Forge namespace")

installedForge :: ScopeDeclaration -> [(Text, ResourceId, ResourceId)]
installedForge scope =
  [ (nameText name, cluster, resource ^. #identity)
  | platformScope csiPlatformScope scope
  , bundle <- scopeBundles scope
  , Managed resource <- bundle ^. #declarations
  , Kubernetes cluster "" kind Nothing name <- [resource ^. #address]
  , nameText kind == "namespace"
  , nameText name /= csiNamespace
  ]

-- | What in these scopes, or among the retained members, could control the
-- controller's Kubernetes account, one line each. Empty unless the identity is
-- installed or @requested@: a context that never opted in reserves nothing.
csiReservationConflicts :: Bool -> Map ScopeId ScopeDeclaration -> [ManagedResource] -> [Text]
csiReservationConflicts requested scopes retained
  | not (requested || any holdsCsiIdentity (Map.elems scopes)) = []
  | otherwise =
      [ "delegation " <> delegation ^. #name <> " owns the reserved namespace " <> csiNamespace
      | delegation <- Map.elems (acceptedDelegations scopes)
      , csiNamespace `elem` (NE.toList (delegation ^. #namespaces) <> maybe [] pure (delegation ^. #buildNamespace))
      ]
        <> [ resourceIdText (resource ^. #identity) <> " is in the reserved namespace " <> csiNamespace
           | scope <- Map.elems scopes
           , not (platformScope csiPlatformScope scope)
           , bundle <- scopeBundles scope
           , Managed resource <- bundle ^. #declarations
           , occupies resource
           , not (isPinRecord (scopeId scope) resource)
           ]
        <> [ "retained " <> resourceIdText (resource ^. #identity) <> " is in the reserved namespace " <> csiNamespace
           | resource <- retained
           , resource ^. #owner `notElem` [scope | Right scope <- [mkScopeId Platform csiPlatformScope]]
           , occupies resource
           ]
  where
    -- A pin's ConfigMap cannot control an account, and only a pin's review compiles one.
    isPinRecord owner resource = case resource ^. #address of
      Kubernetes _ "" kind _ name -> isCsiPinScope owner && T.toLower (nameText kind) == "configmap" && "nagare-pin-" `T.isPrefixOf` nameText name
      _ -> False
    occupies resource = case resource ^. #address of
      Kubernetes _ _ _ (Just namespace) _ -> nameText namespace == csiNamespace
      Kubernetes _ "" kind Nothing name -> T.toLower (nameText kind) == "namespace" && nameText name == csiNamespace
      _ -> False

-- | 'csiReservationConflicts' of the head a review would leave: the accepted scopes with
-- the replaced ones in place and the retired ones gone.
csiProposalConflicts :: Bool -> Map ScopeId ScopeDeclaration -> [ManagedResource] -> [ScopeDeclaration] -> [ScopeId] -> [Text]
csiProposalConflicts requested accepted retained replaced retired =
  csiReservationConflicts requested (Map.union (Map.fromList [(scopeId scope, scope) | scope <- replaced]) (foldr Map.delete accepted retired)) retained

-- | What the live cluster and pool hold before the first install.
data LiveCsiIdentity = LiveCsiIdentity
  { namespacePresent :: !Bool
  , accountPresent :: !Bool
  , roleBindings :: ![Text]
  -- ^ Role and cluster role bindings that name an account of the namespace.
  , poolProviders :: ![Text]
  }
  deriving stock (Eq, Show, Generic)

-- | Why the first install refuses. @owned@ says the platform scope is accepted, so
-- the Kubernetes names are this installation's. The pool may hold only Nagare's
-- provider: another one could issue the controller's subject.
liveCsiConflicts :: Bool -> LiveCsiIdentity -> [Text]
liveCsiConflicts owned live =
  ["namespace " <> csiNamespace <> " already exists and this installation does not own it" | not owned, live ^. #namespacePresent]
    <> ["service account " <> csiNamespace <> "/" <> csiControllerAccount <> " already exists and this installation does not own it" | not owned, live ^. #accountPresent]
    <> ["role binding " <> binding <> " already grants an account of namespace " <> csiNamespace | not owned, binding <- live ^. #roleBindings]
    <> ["the workload identity pool has another provider, " <> provider <> ", which could issue the controller's subject" | provider <- live ^. #poolProviders, provider /= "kubernetes"]
