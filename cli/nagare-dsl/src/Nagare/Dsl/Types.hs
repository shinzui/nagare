-- | The canonical typed deployment model with maximal-safety constructors.
--
-- Every newtype below hides its data constructor and exposes only a validating
-- smart constructor (@mkX :: ... -> Either Text X@) plus a read-only accessor.
-- Code outside this module therefore cannot construct an invalid value: a bad
-- DNS name, an out-of-range port, a malformed quantity, or a @max < min@ scale
-- is rejected at construction with a precise message — never silently written
-- down to fail at the cluster. The headline invariant, env values being a
-- literal /or/ a secret reference but never both, is enforced by the 'EnvVar'
-- sum type: it is impossible to construct a value that is simultaneously both.
module Nagare.Dsl.Types
  ( -- * ServiceName
    ServiceName
  , mkServiceName
  , serviceNameText

    -- * Namespace
  , Namespace
  , mkNamespace
  , defaultNamespace
  , namespaceText

    -- * ImageRef
  , ImageRef
  , mkImageRef
  , imageRefText

    -- * EnvName
  , EnvName
  , mkEnvName
  , envNameText

    -- * SecretName
  , SecretName
  , mkSecretName
  , secretNameText

    -- * EnvVar
  , EnvVar (..)
  , envVarSecret

    -- * EnvScope
  , EnvScope (..)

    -- * ScopedEnvVar
  , ScopedEnvVar (..)
  , runtimeScoped
  , scopedEnv

    -- * Port
  , Port
  , mkPort
  , defaultPort
  , portInt

    -- * Quantity
  , Quantity
  , mkQuantity
  , quantityText

    -- * Resources
  , Resources (..)

    -- * Web probes
  , HealthScheme (..)
  , HttpCheck (..)
  , mkHttpCheck
  , httpCheck
  , WebProbes (..)
  , readinessOnly

    -- * ServiceAccountName
  , ServiceAccountName
  , mkServiceAccountName
  , serviceAccountNameText

    -- * ManagedEnv
  , ManagedEnv (..)

    -- * Scale
  , Scale (..)
  , mkScale

    -- * Domain
  , Domain
  , mkDomain
  , domainText

    -- * DomainSpec
  , DomainTls (..)
  , DomainSpec (..)
  , mkDomains
  , withTlsSecret
  , canonicalDomain

    -- * VolumeName
  , VolumeName
  , mkVolumeName
  , volumeNameText

    -- * DatabaseName
  , DatabaseName
  , mkDatabaseName
  , databaseNameText

    -- * AppDatabaseName
  , AppDatabaseName
  , mkAppDatabaseName
  , ReaderName
  , mkReaderName
  , readerNameText
  , AppDatabaseReaderRef (..)
  , appDatabaseNameText
  , AppDatabaseBinding (..)
  , appDatabaseBinding
  , validateAppDatabaseBindings

    -- * BucketName
  , BucketName
  , mkBucketName
  , bucketNameText
  , BucketBinding (..)

    -- * MountPath
  , MountPath
  , mkMountPath
  , mountPathText

    -- * AccessMode
  , AccessMode (..)

    -- * RetentionPolicy
  , RetentionPolicy (..)

    -- * Volume
  , Volume (..)
  , VolumeStorage (..)
  , volumeStorage
  , checkVolumeSize

    -- * Deployment
  , Deployment (..)
  )
where

import Data.Char (digitToInt, isAscii, isAsciiLower, isDigit, isLower, isSpace)
import Data.Generics.Labels ()
import Data.Map (Map)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Nagare.Dsl.Access (AccessPolicy)
import Nagare.Dsl.Broker.Types (BrokerBinding)
import Nagare.Dsl.Build (BuildSpec)
import Nagare.Dsl.Cdn.Types (Cdn)
import Nagare.Dsl.KeySet.Binding (KeySetBinding)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Quantity (canonicalQuantity)
import {-# SOURCE #-} Nagare.Dsl.Task (Task)
import Nagare.Resource.Types (LogicalKey)

-- | A Kubernetes / RFC 1123 DNS label used as the Knative Service name.
-- The constructor is hidden; use 'mkServiceName'.
newtype ServiceName = ServiceName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'ServiceName': 1–63 characters of lowercase
-- letters, digits, and hyphens, not starting or ending with a hyphen.
mkServiceName :: Text -> Either Text ServiceName
mkServiceName t
  | Text.null t = Left "service name must not be empty"
  | Text.length t > 63 =
      Left ("service name too long (" <> tshow (Text.length t) <> " chars, max 63)")
  | Text.isPrefixOf "-" t = Left "service name must not start with a hyphen"
  | Text.isSuffixOf "-" t = Left "service name must not end with a hyphen"
  | not (Text.all validLabelChar t) =
      Left ("service name contains invalid characters (allowed: a-z, 0-9, -): " <> t)
  | otherwise = Right (ServiceName t)

serviceNameText :: ServiceName -> Text
serviceNameText (ServiceName t) = t

-- | Kubernetes namespace name. The constructor is hidden; use 'mkNamespace' or
-- 'defaultNamespace'.
newtype Namespace = Namespace Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'Namespace' (same rules as 'mkServiceName').
mkNamespace :: Text -> Either Text Namespace
mkNamespace t
  | Text.null t = Left "namespace must not be empty"
  | Text.length t > 63 = Left "namespace too long (max 63)"
  | Text.isPrefixOf "-" t = Left "namespace must not start with a hyphen"
  | Text.isSuffixOf "-" t = Left "namespace must not end with a hyphen"
  | not (Text.all validLabelChar t) =
      Left ("namespace contains invalid characters: " <> t)
  | otherwise = Right (Namespace t)

-- | The default Nagare namespace: @"personal"@.
defaultNamespace :: Namespace
defaultNamespace = Namespace "personal"

namespaceText :: Namespace -> Text
namespaceText (Namespace t) = t

-- | Container image repository path, with no tag (e.g.
-- @"gcr.io/knative-samples/helloworld-go"@). Constructor hidden; use
-- 'mkImageRef'.
newtype ImageRef = ImageRef Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct an 'ImageRef': non-empty and carrying no tag (the tag
-- is appended separately by 'Nagare.Dsl.Render.renderService'). In a Docker image
-- reference @host[:port]/repository[:tag]@ the tag colon appears only in the final
-- path segment (after the last @\/@); a colon before the first @\/@ is the
-- registry's port. So a tag is detected by a colon in the last segment only —
-- this admits a ported registry host such as @k3d-registry.localhost:5000/...@
-- (EP-83/EP-82 local mode) while still rejecting a baked-in tag like
-- @gcr.io/foo/bar:latest@.
mkImageRef :: Text -> Either Text ImageRef
mkImageRef t
  | Text.null t = Left "image ref must not be empty"
  | Text.elem ':' (Text.takeWhileEnd (/= '/') t) =
      Left ("image ref must not include a tag (found ':' in: " <> t <> ")")
  | otherwise = Right (ImageRef t)

imageRefText :: ImageRef -> Text
imageRefText (ImageRef t) = t

-- | An environment variable name, e.g. @"DATABASE_URL"@. Constructor hidden;
-- use 'mkEnvName'.
newtype EnvName = EnvName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct an 'EnvName'. Must be non-empty.
mkEnvName :: Text -> Either Text EnvName
mkEnvName t
  | Text.null t = Left "env name must not be empty"
  | otherwise = Right (EnvName t)

envNameText :: EnvName -> Text
envNameText (EnvName t) = t

-- | A Kubernetes Secret name, used in 'EnvSecretRef'. Constructor hidden; use
-- 'mkSecretName'.
newtype SecretName = SecretName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'SecretName'. Must be non-empty.
mkSecretName :: Text -> Either Text SecretName
mkSecretName t
  | Text.null t = Left "secret name must not be empty"
  | otherwise = Right (SecretName t)

secretNameText :: SecretName -> Text
secretNameText (SecretName t) = t

-- | The value of an environment variable: either a literal text value or a
-- reference to a Kubernetes Secret.
--
-- This is the headline safety invariant. The YAML schema allows both a
-- @value:@ key and a @secretRef:@ key to appear in one entry, producing an
-- invalid manifest. Modelling env values as a sum type makes it impossible to
-- construct a value that is simultaneously literal and a secret reference — you
-- pick exactly one branch, enforced by the compiler with no runtime check.
data EnvVar
  = -- | A literal value, rendered as @value: <text>@.
    EnvLiteral Text
  | -- | A Secret reference, rendered as @valueFrom.secretKeyRef@ with @name@ =
    -- the secret and @key@ = the env var's own name (see
    -- 'Nagare.Dsl.Render.renderService').
    EnvSecretRef SecretName
  | -- | A Secret reference reading a key other than the variable's own name,
    -- rendered as @valueFrom.secretKeyRef@ with @name@ = the secret and @key@ =
    -- the given key. Only an app database binding with a @urlVariable@
    -- produces one (EP-259); a configuration cannot write it.
    EnvSecretKeyRef SecretName EnvName
  deriving stock (Generic, Eq, Show)

-- | The Secret an env value reads, if any.
envVarSecret :: EnvVar -> Maybe SecretName
envVarSecret = \case
  EnvLiteral _ -> Nothing
  EnvSecretRef secret -> Just secret
  EnvSecretKeyRef secret _ -> Just secret

-- | When an environment variable applies. 'Runtime' is present in the running
-- container; 'Build' is present during the image build; 'Preview' overlays
-- preview deployments. A variable may carry several scopes at once.
data EnvScope = Runtime | Build | Preview
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | An env value (literal or secret reference) together with the non-empty set
-- of scopes it applies to. The 'EnvVar' sum type is unchanged, preserving the
-- headline safety invariant (literal XOR secret ref). Invariant: 'scopes' is
-- non-empty; construct via 'runtimeScoped' (always 'Runtime') or 'scopedEnv'
-- (validates non-emptiness).
data ScopedEnvVar = ScopedEnvVar
  { value :: !EnvVar
  , scopes :: !(Set EnvScope)
  }
  deriving stock (Generic, Eq, Show)

-- | The backward-compatible default: a single 'Runtime' scope. A bare variable
-- with no scope decoration behaves exactly as before this change.
runtimeScoped :: EnvVar -> ScopedEnvVar
runtimeScoped v = ScopedEnvVar {value = v, scopes = Set.singleton Runtime}

-- | Construct a 'ScopedEnvVar' from an explicit scope set, rejecting the empty
-- set so the non-empty invariant cannot be violated.
scopedEnv :: Set EnvScope -> EnvVar -> Either Text ScopedEnvVar
scopedEnv ss v
  | Set.null ss = Left "env scopes must not be empty"
  | otherwise = Right (ScopedEnvVar {value = v, scopes = ss})

-- | A TCP port number. Constructor hidden; use 'mkPort' or 'defaultPort'.
newtype Port = Port Int
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'Port'. Valid range is 1–65535.
mkPort :: Int -> Either Text Port
mkPort n
  | n < 1 = Left ("port must be >= 1, got: " <> tshow n)
  | n > 65535 = Left ("port must be <= 65535, got: " <> tshow n)
  | otherwise = Right (Port n)

-- | The default container port: @8080@.
defaultPort :: Port
defaultPort = Port 8080

portInt :: Port -> Int
portInt (Port n) = n

-- | A Kubernetes quantity string for CPU and memory requests. Examples:
-- @"250m"@, @"512Mi"@, @"1"@, @"2Gi"@. Constructor hidden; use 'mkQuantity'.
newtype Quantity = Quantity Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'Quantity': an integer (or decimal fraction)
-- optionally followed by a recognised suffix (@m k M G T P E Ki Mi Gi Ti Pi
-- Ei@). It is kept in the API server's canonical form (G7, RES-4 U7), so
-- @1024Mi@ is @1Gi@ and the stored object matches what Nagare declared.
mkQuantity :: Text -> Either Text Quantity
mkQuantity t
  | Text.null t = Left "quantity must not be empty"
  | otherwise =
      let (digits, rest0) = Text.span isDigit t
       in if Text.null digits
            then Left ("quantity must start with a digit: " <> t)
            else
              let (_frac, rest1) = parseFraction rest0
               in if validSuffix rest1
                    then Right (Quantity (fromMaybe t (canonicalQuantity t)))
                    else Left ("unrecognised quantity suffix: " <> rest1 <> " (in: " <> t <> ")")
  where
    parseFraction s =
      case Text.uncons s of
        Just ('.', rest) -> let (d, r) = Text.span isDigit rest in (Just d, r)
        _ -> (Nothing, s)
    validSuffix s =
      s
        `elem` [ ""
               , "m"
               , "k"
               , "M"
               , "G"
               , "T"
               , "P"
               , "E"
               , "Ki"
               , "Mi"
               , "Gi"
               , "Ti"
               , "Pi"
               , "Ei"
               ]

quantityText :: Quantity -> Text
quantityText (Quantity t) = t

-- | CPU and memory resource quantities for the container. The 'cpu' and
-- 'memory' fields are the /requests/ (the guaranteed amount the pod is
-- scheduled against); 'cpuLimit' and 'memoryLimit' are the optional /limits/
-- (the ceiling the container may not exceed). All four are optional; the
-- renderer emits @requests@ and/or @limits@ sub-blocks only for the quantities
-- present.
data Resources = Resources
  { cpu :: !(Maybe Quantity)
  , memory :: !(Maybe Quantity)
  , cpuLimit :: !(Maybe Quantity)
  , memoryLimit :: !(Maybe Quantity)
  }
  deriving stock (Generic, Eq, Show)

-- | The HTTP scheme an HTTP probe uses.
data HealthScheme = HTTP | HTTPS
  deriving stock (Generic, Eq, Show, Enum, Bounded)

-- | One HTTP check against the web container. All timings are in seconds.
-- Construct through 'mkHttpCheck' or 'httpCheck'.
data HttpCheck = HttpCheck
  { path :: !Text
  -- ^ HTTP path, e.g. @"/healthz"@. Must be non-empty and start with @"/"@.
  , checkPort :: !(Maybe Port)
  -- ^ Port to probe; 'Nothing' means the container port.
  , scheme :: !HealthScheme
  -- ^ HTTP or HTTPS.
  , initialDelay :: !Int
  -- ^ Seconds before the first probe. Must be @>= 0@.
  , period :: !Int
  -- ^ Seconds between probes. Must be @>= 1@.
  , timeout :: !Int
  -- ^ Per-probe timeout seconds. Must be @>= 1@.
  , failureThreshold :: !Int
  -- ^ Consecutive failures before unhealthy. Must be @>= 1@.
  }
  deriving stock (Generic, Eq, Show)

-- | Validate an assembled 'HttpCheck': 'path' non-empty and starting with
-- @"/"@; 'initialDelay' @>= 0@; 'period', 'timeout', 'failureThreshold' all
-- @>= 1@.
mkHttpCheck :: HttpCheck -> Either Text HttpCheck
mkHttpCheck hc
  | Text.null (hc ^. #path) = Left "http check path must not be empty"
  | not (Text.isPrefixOf "/" (hc ^. #path)) =
      Left ("http check path must start with '/': " <> hc ^. #path)
  | hc ^. #initialDelay < 0 =
      Left ("http check initialDelay must be >= 0, got: " <> tshow (hc ^. #initialDelay))
  | hc ^. #period < 1 =
      Left ("http check period must be >= 1, got: " <> tshow (hc ^. #period))
  | hc ^. #timeout < 1 =
      Left ("http check timeout must be >= 1, got: " <> tshow (hc ^. #timeout))
  | hc ^. #failureThreshold < 1 =
      Left ("http check failureThreshold must be >= 1, got: " <> tshow (hc ^. #failureThreshold))
  | otherwise = Right hc

-- | Build an 'HttpCheck' from just a path, filling sensible defaults:
-- @scheme = HTTP@, @initialDelay = 0@, @period = 10@, @timeout = 1@,
-- @failureThreshold = 3@, @checkPort = Nothing@. Validates via 'mkHttpCheck'.
httpCheck :: Text -> Either Text HttpCheck
httpCheck p =
  mkHttpCheck
    HttpCheck
      { path = p
      , checkPort = Nothing
      , scheme = HTTP
      , initialDelay = 0
      , period = 10
      , timeout = 1
      , failureThreshold = 3
      }

-- | The web container's probes. Each is its own check: readiness withdraws the
-- Pod from routing, liveness restarts the container, and startup holds liveness
-- back until the process has started once. A probe that is absent is not
-- rendered, so readiness can fail without any restart.
data WebProbes = WebProbes
  { readiness :: !HttpCheck
  , liveness :: !(Maybe HttpCheck)
  , startup :: !(Maybe HttpCheck)
  }
  deriving stock (Generic, Eq, Show)

-- | Probes with only a readiness check.
readinessOnly :: HttpCheck -> WebProbes
readinessOnly check = WebProbes {readiness = check, liveness = Nothing, startup = Nothing}

-- | A Kubernetes ServiceAccount a workload runs as (a DNS-1123 label). Nagare
-- does not create the account or its RBAC. Constructor hidden; use
-- 'mkServiceAccountName'.
newtype ServiceAccountName = ServiceAccountName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'ServiceAccountName': the 'mkServiceName' rules,
-- and never @default@. A workload with no account runs without a Kubernetes API
-- token, and naming the namespace's default account would hand that credential
-- back to every Pod that asks for it by accident.
mkServiceAccountName :: Text -> Either Text ServiceAccountName
mkServiceAccountName t
  | t == "default" =
      Left "service account must be a dedicated account, not the namespace's 'default' account"
  | otherwise = case mkServiceName t of
      Left err -> Left ("invalid service account: " <> err)
      Right _ -> Right (ServiceAccountName t)

serviceAccountNameText :: ServiceAccountName -> Text
serviceAccountNameText (ServiceAccountName t) = t

-- | Whether a workload inherits its app's Runtime-scoped managed ConfigMap and
-- Secret (the store @nagarectl env@ and @nagarectl secret@ write). A workload
-- that opts out receives only what its own configuration names: inline
-- variables, explicit Secret references and bindings.
data ManagedEnv = InheritManagedEnv | NoManagedEnv
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | Knative autoscaling bounds: 'minScale' (minimum pods; 0 means
-- scale-to-zero) and 'maxScale' (maximum pods). Use 'mkScale' to construct;
-- direct record construction bypasses validation.
data Scale = Scale
  { minScale :: !Int
  , maxScale :: !Int
  }
  deriving stock (Generic, Eq, Show)

-- | Validate and construct a 'Scale'. Rejects negative values and requires
-- @min <= max@.
mkScale :: Int -> Int -> Either Text Scale
mkScale mn mx
  | mn < 0 = Left ("scale min must be >= 0, got: " <> tshow mn)
  | mx < 0 = Left ("scale max must be >= 0, got: " <> tshow mx)
  | mx < mn =
      Left ("scale max (" <> tshow mx <> ") must be >= scale min (" <> tshow mn <> ")")
  | otherwise = Right (Scale {minScale = mn, maxScale = mx})

-- | A custom public hostname for a DomainMapping, e.g. @"notes.example.com"@.
-- Constructor hidden; use 'mkDomain'.
newtype Domain = Domain Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a normalized RFC 1123 hostname. One terminal dot is
-- accepted and removed, ASCII letters are lowercased, and the result must have
-- at least two labels. Wildcards, IP literals, Unicode input, empty labels, and
-- labels with leading/trailing hyphens are rejected.
mkDomain :: Text -> Either Text Domain
mkDomain raw
  | Text.null raw = Left "domain must not be empty"
  | not (Text.all isAscii raw) =
      Left "domain must contain only ASCII; supply internationalized names as IDNA A-labels (punycode)"
  | Text.any isSpace raw = Left ("domain must not contain spaces: " <> raw)
  | "://" `Text.isInfixOf` raw =
      Left ("domain must not include a URI scheme (http://, https://): " <> raw)
  | "*" `Text.isInfixOf` raw = Left ("domain must not be a wildcard: " <> raw)
  | ":" `Text.isInfixOf` raw = Left ("domain must not be an IPv6 literal: " <> raw)
  | Text.null normalized = Left "domain must not be empty"
  | Text.length normalized > 253 =
      Left ("domain too long (" <> tshow (Text.length normalized) <> " bytes, max 253)")
  | length labels < 2 = Left ("domain must contain at least two labels: " <> normalized)
  | any Text.null labels = Left ("domain must not contain empty labels: " <> normalized)
  | isIpv4Literal labels = Left ("domain must not be an IPv4 literal: " <> normalized)
  | Just err <- firstLabelError labels = Left err
  | otherwise = Right (Domain normalized)
  where
    withoutTerminalDot = fromMaybe raw (Text.stripSuffix "." raw)
    normalized = Text.toLower withoutTerminalDot
    labels = Text.splitOn "." normalized

    firstLabelError = foldr (\label rest -> labelError label <|> rest) Nothing

    labelError label
      | Text.length label > 63 =
          Just ("domain label too long (" <> tshow (Text.length label) <> " bytes, max 63): " <> label)
      | Text.isPrefixOf "-" label = Just ("domain label must not start with a hyphen: " <> label)
      | Text.isSuffixOf "-" label = Just ("domain label must not end with a hyphen: " <> label)
      | not (Text.all validLabelChar label) =
          Just ("domain contains invalid characters (allowed: a-z, 0-9, -, .): " <> normalized)
      | otherwise = Nothing

    isIpv4Literal domainLabels = length domainLabels == 4 && all validOctet domainLabels
    validOctet part =
      not (Text.null part)
        && Text.all isDigit part
        && Text.length part <= 3
        && maybe False (<= (255 :: Int)) (readMaybeInt part)
    readMaybeInt part = case reads (Text.unpack part) of
      [(n, "")] -> Just n
      _ -> Nothing

domainText :: Domain -> Text
domainText (Domain t) = t

-- | How origin TLS is provided for a custom domain.
data DomainTls
  = AutomaticTls
  | SuppliedTlsSecret !SecretName
  deriving stock (Generic, Eq, Show)

-- | A custom domain, its canonical (advertised) marker, and its origin TLS
-- policy. Construct lists through 'mkDomains', which enforces the "exactly one
-- canonical" invariant for a non-empty list and defaults TLS to automatic.
data DomainSpec = DomainSpec
  { domain :: !Domain
  , logicalKey :: !(Maybe LogicalKey)
  -- ^ Pin before a hostname rename to preserve the DomainMapping identity.
  -- A new key is a new resource and still needs reviewed lifecycle handling.
  , canonical :: !Bool
  , tls :: !DomainTls
  }
  deriving stock (Generic, Eq, Show)

-- | Build a domain list from @(hostname, isCanonical)@ pairs. An empty list is
-- allowed (no custom domain). A non-empty list must mark /exactly one/ entry
-- canonical. Each hostname is validated through 'mkDomain'.
mkDomains :: [(Text, Bool)] -> Either Text [DomainSpec]
mkDomains [] = Right []
mkDomains pairs = do
  specs <- traverse toSpec pairs
  case firstDuplicate (map (domainText . (^. #domain)) specs) of
    Just duplicate -> Left ("duplicate domain after normalization: " <> duplicate)
    Nothing -> do
      let canonicalCount = length (filter (^. #canonical) specs)
      if canonicalCount == 1
        then Right specs
        else
          Left
            ( "a non-empty domain list must mark exactly one domain canonical, found "
                <> tshow canonicalCount
            )
  where
    toSpec (host, isCanon) = do
      d <- mkDomain host
      Right (DomainSpec {domain = d, logicalKey = Nothing, canonical = isCanon, tls = AutomaticTls})
    firstDuplicate = go Set.empty
    go _ [] = Nothing
    go seen (x : xs)
      | x `Set.member` seen = Just x
      | otherwise = go (Set.insert x seen) xs

-- | Select a namespace-local Kubernetes TLS Secret for one domain.
withTlsSecret :: SecretName -> DomainSpec -> DomainSpec
withTlsSecret secret spec = spec {tls = SuppliedTlsSecret secret}

-- | The canonical entry's domain, or 'Nothing' for an empty list. For a list
-- built by 'mkDomains' there is at most one canonical entry.
canonicalDomain :: [DomainSpec] -> Maybe Domain
canonicalDomain specs = (^. #domain) <$> find (^. #canonical) specs
  where
    find p = foldr (\x acc -> if p x then Just x else acc) Nothing

-- | A durable-disk volume name: a DNS-1123 label (same character rules as
-- 'ServiceName'), unique within an app. Constructor hidden; use 'mkVolumeName'.
newtype VolumeName = VolumeName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'VolumeName': 1–63 characters of lowercase
-- letters, digits, and hyphens, not starting or ending with a hyphen.
mkVolumeName :: Text -> Either Text VolumeName
mkVolumeName t
  | Text.null t = Left "volume name must not be empty"
  | Text.length t > 63 =
      Left ("volume name too long (" <> tshow (Text.length t) <> " chars, max 63)")
  | Text.isPrefixOf "-" t = Left "volume name must not start with a hyphen"
  | Text.isSuffixOf "-" t = Left "volume name must not end with a hyphen"
  | not (Text.all validLabelChar t) =
      Left ("volume name contains invalid characters (allowed: a-z, 0-9, -): " <> t)
  | otherwise = Right (VolumeName t)

volumeNameText :: VolumeName -> Text
volumeNameText (VolumeName t) = t

-- | A managed-database name: a DNS-1123 label (same character rules as
-- 'ServiceName'), unique within its namespace. Lives here (a leaf newtype with
-- no dependency on the database 'Nagare.Dsl.Database.Engine'/'Database' types) so
-- that 'Deployment' can carry a @databases@ reference field without a module
-- import cycle; 'Nagare.Dsl.Database' re-exports it. Constructor hidden; use
-- 'mkDatabaseName'.
newtype DatabaseName = DatabaseName Text
  deriving stock (Generic, Eq, Ord, Show)

-- | A DNS label of 1–36 characters that starts with a letter. The bound keeps
-- the backup CronJob name @nagare-dbbackup-\<name\>@ within Kubernetes' 52
-- characters and the derived user names within PostgreSQL's 63. Constructor
-- hidden; use 'mkAppDatabaseName'.
-- | An app database reader's name (EP-206), @[a-z][a-z0-9]{0,15}@, never
-- @runtime@ or @migration@: its user is @\<appdb\>_reader_\<name\>@, at
-- most 60 characters.
newtype ReaderName = ReaderName Text
  deriving stock (Eq, Ord, Show)

mkReaderName :: Text -> Either Text ReaderName
mkReaderName t
  | t `elem` ["runtime", "migration"] = Left ("reader name is reserved: " <> t)
  | Text.null t || Text.length t > 16 = Left ("reader name is 1 to 16 characters: " <> t)
  | not (maybe False (isAsciiLower . fst) (Text.uncons t)) || not (Text.all (\c -> isAsciiLower c || isDigit c) t) =
      Left ("reader name is a lowercase letter then letters or digits: " <> t)
  | otherwise = Right (ReaderName t)

readerNameText :: ReaderName -> Text
readerNameText (ReaderName t) = t

-- | A workload's binding of one app database reader (EP-206): only a reader
-- whose declaration lists the workload's app as a consumer binds.
data AppDatabaseReaderRef = AppDatabaseReaderRef
  { appDatabase :: !AppDatabaseName
  , reader :: !ReaderName
  }
  deriving stock (Generic, Eq, Ord, Show)

newtype AppDatabaseName = AppDatabaseName Text
  deriving stock (Eq, Ord, Show)

mkAppDatabaseName :: Text -> Either Text AppDatabaseName
mkAppDatabaseName t
  | Text.null t = Left "app database name must not be empty"
  | Text.length t > 36 =
      Left ("app database name too long (" <> tshow (Text.length t) <> " chars, max 36)")
  | not (maybe False (isAsciiLower . fst) (Text.uncons t)) = Left ("app database name must start with a letter: " <> t)
  | Text.isSuffixOf "-" t = Left "app database name must not end with a hyphen"
  | not (Text.all (\c -> isAsciiLower c || isDigit c || c == '-') t) =
      Left ("app database name contains invalid characters (allowed: a-z, 0-9, -): " <> t)
  | otherwise = Right (AppDatabaseName t)

appDatabaseNameText :: AppDatabaseName -> Text
appDatabaseNameText (AppDatabaseName t) = t

-- | An app object bucket's name (EP-283): a DNS label of 1 to 30 characters
-- that starts with a letter. The bound keeps the store bucket
-- @nagare-app-\<name\>@ and the per-workload object names within their
-- limits. Lives here, like 'AppDatabaseName', so 'Deployment' can carry a
-- @buckets@ field; 'Nagare.Dsl.ObjectBucket' re-exports it. Constructor
-- hidden; use 'mkBucketName'.
newtype BucketName = BucketName Text
  deriving stock (Eq, Ord, Show)

mkBucketName :: Text -> Either Text BucketName
mkBucketName t
  | Text.null t = Left "bucket name must not be empty"
  | Text.length t > 30 =
      Left ("bucket name too long (" <> tshow (Text.length t) <> " chars, max 30)")
  | not (maybe False (isAsciiLower . fst) (Text.uncons t)) = Left ("bucket name must start with a letter: " <> t)
  | Text.isSuffixOf "-" t = Left "bucket name must not end with a hyphen"
  | not (Text.all (\c -> isAsciiLower c || isDigit c || c == '-') t) =
      Left ("bucket name contains invalid characters (allowed: a-z, 0-9, -): " <> t)
  | otherwise = Right (BucketName t)

bucketNameText :: BucketName -> Text
bucketNameText (BucketName t) = t

-- | A workload's or task's binding of one app object bucket (EP-283). The
-- bucket must grant the workload, by namespace and name.
newtype BucketBinding = BucketBinding {name :: BucketName}
  deriving stock (Generic, Eq, Show)

-- | A workload's or task's binding of one app database (EP-259). Without a
-- 'urlVariable' it injects the engine's fixed connection variables; with one
-- it injects only that variable, holding the connection URL.
data AppDatabaseBinding = AppDatabaseBinding
  { name :: !AppDatabaseName
  , urlVariable :: !(Maybe EnvName)
  }
  deriving stock (Generic, Eq, Ord, Show)

-- | The common binding: the fixed connection variables.
appDatabaseBinding :: AppDatabaseName -> AppDatabaseBinding
appDatabaseBinding n = AppDatabaseBinding {name = n, urlVariable = Nothing}

-- | Refuse a 'urlVariable' that the given env already defines, that another
-- binding names, or that is reserved (@NAGARE_*@), and an app database bound
-- twice without one: two fixed sets would inject the same variables.
validateAppDatabaseBindings :: Set EnvName -> [AppDatabaseBinding] -> Either Text ()
validateAppDatabaseBindings env bindings
  | (v : _) <- [v | v <- named, Set.member v env] =
      Left ("app database binding urlVariable is already defined in the env: " <> envNameText v)
  | (v : _) <- [v | v <- named, "NAGARE_" `Text.isPrefixOf` envNameText v] =
      Left ("app database binding urlVariable uses the reserved NAGARE_ prefix: " <> envNameText v)
  | length named /= Set.size (Set.fromList named) =
      Left "two app database bindings name the same urlVariable"
  | length fixed /= Set.size (Set.fromList fixed) =
      Left "an app database is bound twice without a urlVariable"
  | otherwise = Right ()
  where
    named = [v | AppDatabaseBinding _ (Just v) <- bindings]
    fixed = [n | AppDatabaseBinding n Nothing <- bindings]

-- | Validate and construct a 'DatabaseName': 1–63 characters of lowercase
-- letters, digits, and hyphens, not starting or ending with a hyphen.
mkDatabaseName :: Text -> Either Text DatabaseName
mkDatabaseName t
  | Text.null t = Left "database name must not be empty"
  | Text.length t > 63 =
      Left ("database name too long (" <> tshow (Text.length t) <> " chars, max 63)")
  | Text.isPrefixOf "-" t = Left "database name must not start with a hyphen"
  | Text.isSuffixOf "-" t = Left "database name must not end with a hyphen"
  | not (Text.all validLabelChar t) =
      Left ("database name contains invalid characters (allowed: a-z, 0-9, -): " <> t)
  | otherwise = Right (DatabaseName t)

databaseNameText :: DatabaseName -> Text
databaseNameText (DatabaseName t) = t

-- | An in-container mount path. Unlike 'Nagare.Dsl.Path.FilePathText' (which
-- models a path inside the build context and so /rejects/ a leading @/@), a
-- mount path must be /absolute/: Kubernetes requires @volumeMounts[].mountPath@
-- to start with @/@. The @..@ and NUL guards are kept. Constructor hidden; use
-- 'mkMountPath'.
newtype MountPath = MountPath Text
  deriving stock (Generic, Eq, Ord, Show)

-- | Validate and construct a 'MountPath': absolute (leading @/@), no @..@
-- segment, no NUL.
mkMountPath :: Text -> Either Text MountPath
mkMountPath t
  | Text.null t = Left "mount path must not be empty"
  | not (Text.isPrefixOf "/" t) = Left ("mount path must be absolute (start with '/'): " <> t)
  | "\NUL" `Text.isInfixOf` t = Left ("mount path must not contain NUL characters: " <> t)
  | ".." `elem` Text.split (== '/') t = Left ("mount path must not contain a '..' segment: " <> t)
  | otherwise = Right (MountPath t)

mountPathText :: MountPath -> Text
mountPathText (MountPath t) = t

-- | Single-node access mode. Only 'ReadWriteOnce' today (Nagare is single-node;
-- @ReadWriteMany@ is out of scope). Modelled as a one-constructor sum so the
-- field is present in the type and JSON for forward-compatibility and a future
-- mode can be added without breaking exhaustive call sites.
data AccessMode = ReadWriteOnce
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | What happens to the underlying disk when the app is deleted. 'Retain' keeps
-- it (the default, safest); 'Delete' removes it. Read by EP-36 (backup
-- ownership) to drive retention and the include/exclude backup decision.
data RetentionPolicy = Retain | Delete
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

-- | A durable disk attached to an app. Every constrained field goes through a
-- smart constructor, so an illegal mount path or size cannot be written down.
-- Uniqueness of names and mount paths /within an app/ is a cross-field
-- invariant enforced at load time (see 'Nagare.Dsl.Load'), not here.
--
-- The constructor chooses the storage: 'Volume' is a directory on the node's shared
-- data disk, 'GcePdVolume' a Compute Engine persistent disk of its own, which can be
-- snapshotted (EP-299). Both have the same fields; read the choice with 'volumeStorage'.
data Volume
  = Volume
      { name :: !VolumeName
      , logicalKey :: !(Maybe LogicalKey)
      , size :: !Quantity
      , mountPath :: !MountPath
      , accessMode :: !AccessMode
      , readOnly :: !Bool
      , retention :: !RetentionPolicy
      }
  | GcePdVolume
      { name :: !VolumeName
      , logicalKey :: !(Maybe LogicalKey)
      , size :: !Quantity
      , mountPath :: !MountPath
      , accessMode :: !AccessMode
      , readOnly :: !Bool
      , retention :: !RetentionPolicy
      }
  deriving stock (Generic, Eq, Show)

data VolumeStorage = LocalPathStorage | GcePdStorage
  deriving stock (Generic, Eq, Ord, Show, Enum, Bounded)

volumeStorage :: Volume -> VolumeStorage
volumeStorage = \case
  Volume {} -> LocalPathStorage
  GcePdVolume {} -> GcePdStorage

-- | Any quantity for the shared disk. A persistent disk is billed and created in whole
-- GiB, from 10Gi to 65536Gi (64Ti) for the balanced type.
checkVolumeSize :: VolumeStorage -> Quantity -> Either Text ()
checkVolumeSize LocalPathStorage _ = Right ()
checkVolumeSize GcePdStorage quantity
  | Just gibibytes <- whole, gibibytes >= 10 && gibibytes <= 65536 = Right ()
  | otherwise = Left ("a gce-pd volume needs a whole size from 10Gi to 64Ti, not " <> text)
  where
    text = quantityText quantity
    whole = ((* 1024) <$> digitsBefore "Ti") <|> digitsBefore "Gi"
    digitsBefore unit = do
      digits <- Text.stripSuffix unit text
      if not (Text.null digits) && Text.length digits <= 6 && Text.all isDigit digits
        then Just (Text.foldl' (\total digit -> total * 10 + digitToInt digit) 0 digits)
        else Nothing

-- | A fully-specified Nagare deployment. Assemble with a record literal after
-- constructing each field through its smart constructor. There is no hidden
-- constructor for 'Deployment' — the safety guarantee comes from the field
-- types, not from hiding this record.
data Deployment = Deployment
  { name :: !ServiceName
  , logicalKey :: !(Maybe LogicalKey)
  , namespace :: !Namespace
  , image :: !ImageRef
  , build :: !BuildSpec
  -- ^ How the container image at 'image' is produced: a prebuilt image, a
  -- Dockerfile build, or a Nixpacks build. See 'Nagare.Dsl.Build.BuildSpec'.
  , domains :: ![DomainSpec]
  -- ^ Custom domains for the app, each with a canonical marker. An empty list
  -- means "no custom domain" (the Knative wildcard URL is used). Construct
  -- through 'mkDomains'.
  , port :: !Port
  , env :: !(Map EnvName ScopedEnvVar)
  -- ^ Env entries are stored by 'EnvName' so 'Data.Map.toAscList' yields a
  -- deterministic, name-sorted order for the renderer. Each value carries the
  -- set of scopes it applies to (see 'ScopedEnvVar'); a bare variable defaults
  -- to @{Runtime}@ via 'runtimeScoped'.
  , resources :: !(Maybe Resources)
  , scale :: !(Maybe Scale)
  , probes :: !(Maybe WebProbes)
  -- ^ Optional independent readiness, liveness and startup checks.
  , serviceAccount :: !(Maybe ServiceAccountName)
  -- ^ The account the Pod runs as. 'Nothing' runs the Pod with no Kubernetes
  -- API token.
  , managedEnv :: !ManagedEnv
  -- ^ Whether the container inherits the app's managed Runtime store.
  , volumes :: ![Volume]
  -- ^ Durable disks attached to the app. Empty (the backward-compatible
  -- default) means a stateless app. Each 'Volume' renders to a
  -- 'PersistentVolumeClaim' plus a container @volumeMount@ and pod @volume@
  -- (see 'Nagare.Dsl.Render'). Name/mount-path uniqueness is enforced at load.
  , databases :: ![DatabaseName]
  -- ^ Names of managed databases this app connects to (MasterPlan 9, IP5).
  -- Empty (the backward-compatible default) means the app uses no managed
  -- database. EP-46 resolves each name to its in-cluster DNS and managed Secret
  -- and injects the connection env at deploy time.
  , appDatabases :: ![AppDatabaseBinding]
  -- ^ App databases on shared servers this app connects to (EP-202). A deploy
  -- injects only each one's runtime Secret, under the fixed connection
  -- variables or one named URL variable (EP-259). Empty by default.
  , buckets :: ![BucketBinding]
  -- ^ app object buckets this workload binds (EP-283); each must grant it
  , keySets :: ![KeySetBinding]
  -- ^ signing key sets this workload binds (EP-286); a Sign binding mounts the private keys
  , appDatabaseReaders :: ![AppDatabaseReaderRef]
  -- ^ App database readers this app connects to (EP-206); each injects only
  -- its own reader Secret. Empty by default.
  , brokers :: ![BrokerBinding]
  -- ^ Names of messaging brokers and topics this app connects to.
  -- Empty (the backward-compatible default) means the app uses no brokers.
  , access :: !(Maybe AccessPolicy)
  -- ^ Optional identity-aware access policy. 'Nothing' means public; 'Just'
  -- means deploy-time wiring must route this web Service through the shared
  -- nagare-access enforcer. The renderer emits no YAML for this field.
  , tasks :: ![Task]
  -- ^ Scheduled tasks co-located with this app (MasterPlan 10, IP5). Empty (the
  -- backward-compatible default) means the app declares no tasks. Each 'Task'
  -- renders to a CronJob at deploy time; a task with @image = Nothing@
  -- inherits this app's resolved image tag and its managed runtime env/secret.
  -- EP-52 resolves the inherited values in @cli/nagarectl@.
  , cdn :: !(Maybe Cdn)
  -- ^ An optional edge CDN fronting the app (MasterPlan 11, EP-55). 'Nothing'
  -- (the backward-compatible default) means no CDN.
  }
  deriving stock (Generic, Eq, Show)

-- Internal: show an Int as Text for error messages.
tshow :: (Show a) => a -> Text
tshow = Text.pack . show

-- Internal: a valid RFC 1123 label character (lowercase alnum or hyphen).
validLabelChar :: Char -> Bool
validLabelChar c = isLower c || isDigit c || c == '-'
