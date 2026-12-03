-- | The reusable, typed probe layer behind the @nagarectl server status@ /
-- @doctor@ / @domains@ / @cleanup@ operator commands (MasterPlan 8).
--
-- This module owns the Integration-Point types and helpers the sibling plans
-- build on:
--
--   * __IP1__ — the typed check/status model ('ProbeStatus', 'Probe') and the
--     pure 'renderInventory'/'statusLabel' formatters. @nagarectl doctor@
--     (@docs/plans/39-...@) re-grades the same 'Probe' values; @domains@/@cleanup@
--     reuse the formatting.
--   * __IP4__ — the external-tool wrappers ('captureTool', 'runMaybe') and the
--     graceful-degradation convention: a probe whose data source is unreachable
--     yields a 'StatusUnknown' line, never an uncaught exception.
--
-- The pure parsers ('parseNodeReady', 'parseDeploymentReady', 'parseKourierIp',
-- 'parseConfigDomain', 'parseClusterIssuerReady', 'parseNewestBackupAge',
-- 'parseDfUsage') are separated from the @kubectl@/@gcloud@/@gsutil@ IO so they
-- are unit-testable without a live cluster (see @test/Spec.hs@,
-- @testGroup "Nagare.Ops"@). The probes that call them live in
-- "Nagare.Ops.Status".
module Nagare.Ops.Probe
  ( -- * The typed probe model (Integration Point IP1)
    ProbeStatus (..)
  , Probe (..)
  , InventoryOpts (..)

    -- * Rendering
  , renderInventory
  , statusLabel

    -- * Tool wrappers (Integration Point IP4)
  , captureTool
  , runMaybe
  , lookupPath
  , textAt

    -- * Pure parsers (unit-tested)
  , parseNodeReady
  , parseDeploymentReady
  , parseKourierIp
  , parseConfigDomain
  , parseClusterIssuerReady
  , parseNewestBackupAge
  , backupPrefixes
  , recoveryPointProbe
  , retiredRecoveryPointProbe
  , quiescedRecoveryPointProbe
  , serverRecoveryPointProbe
  , retentionProbe
  , parseDfUsage

    -- * EP-4 doctor-correctness helpers (unit-tested)
  , parseNodeExternalIp
  , KourierEvidence (..)
  , gradeKourier
  , TunnelEvidence (..)
  , gradeTunnelIngress
  , parseServiceType
  , parseReadyReplicas
  , parseSkipTagResolvingHosts
  , parseNodeArch
  , gradeArch
  )
where

import Control.Exception (IOException, catch)
import Cradle
import Data.Aeson (decodeStrict)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List (find)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Vector qualified as V
import Nagare.Dsl.Prelude
import Nagare.Inventory.BackupFreshness (BackupFreshness (..), RecoveryPointGrade (RecoveryPointGrade), recoveryPointDetail)
import Nagare.Inventory.BackupRetention (RetentionPolicy, retentionDetail)
import System.Exit (ExitCode (..))

-- ---------------------------------------------------------------------------
-- The typed probe model (Integration Point IP1)

-- | The grade of a single inspected platform facet. The field names here are
-- final and read back verbatim by EP-39/40/41.
data ProbeStatus = StatusOk | StatusWarn | StatusUnknown | StatusFail
  deriving stock (Eq, Show)

-- | One inspected platform facet and its observed state. @name@ is the
-- left-column label (e.g. @"VM"@, @"k3s node"@, @"Kourier ingress"@);
-- @detail@ is the right-column human description (e.g. @"RUNNING"@,
-- @"EXTERNAL-IP 34.x = publicIp"@).
data Probe = Probe
  { name :: !Text
  , status :: !ProbeStatus
  , detail :: !Text
  }
  deriving stock (Generic, Eq, Show)

-- | The knobs 'Nagare.Ops.Status.gatherInventory' reads. Kept a record so EP-39
-- can add fields without breaking callers.
data InventoryOpts = InventoryOpts
  { zone :: !Text
  -- ^ compute zone, e.g. @"us-west1-a"@
  , instanceName :: !Text
  -- ^ VM instance name, e.g. @"nagare-01"@
  , pulumiDir :: !FilePath
  -- ^ Pulumi project dir, e.g. @"infra/pulumi"@
  , iapSsh :: !FilePath
  -- ^ resolved IAP helper, e.g. @"/share/nagare/scripts/iap-ssh.sh"@
  , skipVm :: !Bool
  -- ^ when 'True', skip the best-effort IAP-SSH disk probe
  }
  deriving stock (Generic, Show)

-- ---------------------------------------------------------------------------
-- Rendering

-- | The short uppercase label for a status, as it appears in the STATUS column.
statusLabel :: ProbeStatus -> Text
statusLabel = \case
  StatusOk -> "OK"
  StatusWarn -> "WARN"
  StatusUnknown -> "UNKNOWN"
  StatusFail -> "FAIL"

-- | Render probes as an aligned @STATUS / CHECK / DETAIL@ table. Pure and unit
-- tested. The @pad@ helper is copied verbatim from
-- 'Nagare.App.formatAppList' so the operator tables share one look.
renderInventory :: [Probe] -> Text
renderInventory ps = T.unlines (header : map row ps)
  where
    header = "  " <> pad 9 "STATUS" <> pad 25 "CHECK" <> "DETAIL"
    row p = "  " <> pad 9 (statusLabel (p ^. #status)) <> pad 25 (p ^. #name) <> p ^. #detail
    pad n t = let t' = T.take n t in t' <> T.replicate (max 1 (n - T.length t')) " "

-- ---------------------------------------------------------------------------
-- Tool wrappers (Integration Point IP4)

-- | Run a tool, capturing stdout and tolerating a non-zero exit; a missing
-- binary (an 'IOException' from @cradle@) yields 'Nothing' rather than throwing.
-- The @cradle@ 'run' already avoids throwing on a non-zero exit, so we only
-- guard the 'IOException' case. This is the foundation of the IP4 degradation
-- convention every later plan inherits.
captureTool :: String -> [String] -> IO (Maybe ByteString)
captureTool exe args =
  capture `catch` \(_ :: IOException) -> pure Nothing
  where
    capture = do
      (code, StdoutRaw out) <- run $ cmd exe & addArgs args & silenceStderr
      pure $ case code of
        ExitSuccess -> Just out
        ExitFailure _ -> Nothing

-- | Lift "no data" into a 'StatusUnknown' 'Probe' carrying a short hint; when
-- data is present, grade it with the supplied continuation. The canonical way a
-- probe degrades gracefully.
runMaybe :: Text -> Text -> Maybe a -> (a -> Probe) -> IO Probe
runMaybe name hint m k = pure $ maybe (Probe name StatusUnknown hint) k m

-- ---------------------------------------------------------------------------
-- Pure JSON walk helpers (copied from Nagare.App so this module stays
-- self-contained)

-- | Walk a chain of object keys, returning the value at the end (or 'Nothing'
-- if any key is missing or a non-object is hit).
lookupPath :: [Text] -> Aeson.Value -> Maybe Aeson.Value
lookupPath [] v = Just v
lookupPath (k : ks) (Aeson.Object o) = KeyMap.lookup (Key.fromText k) o >>= lookupPath ks
lookupPath _ _ = Nothing

-- | The 'Text' at an object path, or 'Nothing'.
textAt :: [Text] -> Aeson.Value -> Maybe Text
textAt path v = case lookupPath path v of
  Just (Aeson.String s) -> Just s
  _ -> Nothing

-- | Whether @.status.conditions[]@ contains a condition of the given @type@
-- whose @status@ is @"True"@.
conditionTrue :: Text -> Aeson.Value -> Bool
conditionTrue ty v =
  case lookupPath ["status", "conditions"] v of
    Just (Aeson.Array conds) ->
      case find (\c -> textAt ["type"] c == Just ty) (V.toList conds) of
        Just c -> textAt ["status"] c == Just "True"
        Nothing -> False
    _ -> False

-- ---------------------------------------------------------------------------
-- Pure parsers (unit-tested)

-- | 'True' iff the first node's @Ready@ condition has @status=="True"@, from
-- @kubectl get nodes -o json@. 'Nothing' on a shape that is not a node list
-- (e.g. a non-k3s context that returns something unexpected) or malformed JSON.
parseNodeReady :: ByteString -> Maybe Bool
parseNodeReady bs = do
  v <- decodeStrict bs
  Aeson.Array items <- lookupPath ["items"] v
  node <- items V.!? 0
  Aeson.Array conds <- lookupPath ["status", "conditions"] node
  ready <- find (\c -> textAt ["type"] c == Just "Ready") (V.toList conds)
  pure (textAt ["status"] ready == Just "True")

-- | 'True' iff the named Deployment is rolled out: @.status.availableReplicas
-- >= 1@ and its @Available@ condition is @"True"@. Accepts either a single
-- Deployment object (@kubectl get deploy NAME -o json@) or a list response,
-- selecting by @.metadata.name@ in the list case. 'Nothing' on malformed JSON.
parseDeploymentReady :: ByteString -> Text -> Maybe Bool
parseDeploymentReady bs name = do
  v <- decodeStrict bs
  dep <- selectByName name v
  let available = case lookupPath ["status", "availableReplicas"] dep of
        Just (Aeson.Number n) -> n >= 1
        _ -> False
  pure (available && conditionTrue "Available" dep)

-- | Select the matching Deployment from either a list response (find the item
-- whose @.metadata.name@ equals @name@) or a single object (returned as-is).
selectByName :: Text -> Aeson.Value -> Maybe Aeson.Value
selectByName name v =
  case lookupPath ["items"] v of
    Just (Aeson.Array items) ->
      find (\it -> textAt ["metadata", "name"] it == Just name) (V.toList items)
    _ -> Just v

-- | The Kourier @LoadBalancer@ Service's @EXTERNAL-IP@, from
-- @.status.loadBalancer.ingress[0].ip@. 'Nothing' before the IP is assigned.
parseKourierIp :: ByteString -> Maybe Text
parseKourierIp bs = do
  v <- decodeStrict bs
  Aeson.Array ingress <- lookupPath ["status", "loadBalancer", "ingress"] v
  first <- ingress V.!? 0
  textAt ["ip"] first

-- | The configured base domain: the single non-comment top-level key under
-- @.data@ of the @config-domain@ ConfigMap (its value is conventionally empty;
-- the /key/ is the domain). Keys beginning with @_@ (e.g. @_example@) are
-- skipped. 'Nothing' when no real domain key is present.
parseConfigDomain :: ByteString -> Maybe Text
parseConfigDomain bs = do
  v <- decodeStrict bs
  Aeson.Object dat <- lookupPath ["data"] v
  let keys = [k | k <- map Key.toText (KeyMap.keys dat), not ("_" `T.isPrefixOf` k)]
  find (const True) keys

-- | 'True' iff the @letsencrypt-dns@ ClusterIssuer's @Ready@ condition is
-- @"True"@, from @kubectl get clusterissuer letsencrypt-dns -o json@.
parseClusterIssuerReady :: ByteString -> Maybe Bool
parseClusterIssuerReady bs = do
  v <- decodeStrict bs
  Aeson.Array _ <- lookupPath ["status", "conditions"] v
  pure (conditionTrue "Ready" v)

-- | The newest object's timestamp (as raw RFC3339 text) from @gsutil ls -l@
-- output, ignoring the trailing @TOTAL:@ line. 'Nothing' when the prefix is
-- empty. Clock-free (the caller turns the timestamp into a human age), so this
-- stays testable.
parseNewestBackupAge :: Text -> Maybe Text
parseNewestBackupAge out =
  let stamps =
        [ t
        | ln <- T.lines out
        , not ("TOTAL:" `T.isPrefixOf` T.stripStart ln)
        , (_size : t : _) <- [T.words ln]
        , "T" `T.isInfixOf` t -- crude RFC3339 filter
        ]
   in if null stamps then Nothing else Just (maximum stamps)

-- | Object-store prefixes probed by @nagarectl server status@ by newest object
-- age. Managed databases and scheduled application volumes (EP-183 M3) are
-- graded by 'recoveryPointProbe' from signed receipts instead, so neither their
-- dump prefixes nor the legacy @volumes/@ prefix, which nothing writes, are
-- probed here. The removed host-Postgres flow's @postgres@ prefix is absent too.
backupPrefixes :: [Text] -> [Text]
backupPrefixes _ = ["litestream"]

-- | One managed database's recovery point, graded from verified signed
-- receipts (accepted, or verified and awaiting ingestion) against the accepted
-- schedule's objective. Object timestamps are not evidence. A source that
-- cannot be observed is unknown, never healthy.
recoveryPointProbe :: Text -> Either Text RecoveryPointGrade -> Probe
recoveryPointProbe database result = Probe "recovery point" grade (database <> ": " <> detail)
  where
    grade = case result of
      Left _ -> StatusUnknown
      Right (RecoveryPointGrade _ (Fresh _) _ _) -> StatusOk
      Right (RecoveryPointGrade _ (Deteriorating _) _ _) -> StatusWarn
      Right _ -> StatusFail
    detail = either ("receipts unobservable: " <>) recoveryPointDetail result

-- | F132: a retired app database's schedule is suspended, so it takes no
-- recovery points and is not stale.
retiredRecoveryPointProbe :: Text -> Probe
retiredRecoveryPointProbe source = Probe "recovery point" StatusOk (source <> ": retired; schedule suspended")

-- | EP-290: an app database on a server whose schedule is a chain takes its
-- recovery points from the server's chain, so it has the server's grade.
serverRecoveryPointProbe :: Text -> Text -> Either Text RecoveryPointGrade -> Probe
serverRecoveryPointProbe source server result =
  let Probe name grade detail = recoveryPointProbe source result
   in Probe name grade (detail <> "; from server " <> server)

-- | EP-205: a quiesced app database's schedule is paused until resume.
quiescedRecoveryPointProbe :: Text -> Probe
quiescedRecoveryPointProbe source = Probe "recovery point" StatusOk (source <> ": quiesced; schedule paused until resume")

-- | EP-183 M2: one source's accepted scheduled recovery points past the
-- retention policy (ADR 28). Points past policy are a warning, not a failure:
-- the reviewed prune is the operator's exit, and nothing deletes them in the
-- background. A source whose accepted receipts cannot be read is unknown.
retentionProbe :: Text -> Text -> Either Text (RetentionPolicy, Int) -> Probe
retentionProbe command source result = Probe "retention" grade (source <> ": " <> detail)
  where
    grade = case result of
      Left _ -> StatusUnknown
      Right (_, 0) -> StatusOk
      Right _ -> StatusWarn
    detail = either ("accepted receipts unreadable: " <>) (uncurry (retentionDetail command)) result

-- | Extract a @"<Use%> of <Size>"@ description for a given mountpoint from
-- @df -h@ output. The standard six columns are
-- @Filesystem Size Used Avail Use% MountedOn@, so we match the line whose final
-- word is the mountpoint and read columns 4 (Use%) and 1 (Size). 'Nothing' when
-- the mountpoint is absent.
parseDfUsage :: Text -> Text -> Maybe Text
parseDfUsage out mount = do
  let rows = [ws | ln <- T.lines out, let ws = T.words ln, length ws >= 6, last ws == mount]
  row <- find (const True) rows
  pure (row !! 4 <> " of " <> row !! 1)

-- ---------------------------------------------------------------------------
-- EP-4 (MasterPlan 13): doctor-correctness helpers

-- | The first node's @ExternalIP@ from @kubectl get nodes -o json@
-- (@.items[0].status.addresses[]@ where @type == "ExternalIP"@). 'Nothing' when
-- no ExternalIP is advertised — the normal k3s ServiceLB case.
parseNodeExternalIp :: ByteString -> Maybe Text
parseNodeExternalIp bs = do
  v <- decodeStrict bs
  Aeson.Array items <- lookupPath ["items"] v
  node <- items V.!? 0
  Aeson.Array addrs <- lookupPath ["status", "addresses"] node
  addr <- find (\a -> textAt ["type"] a == Just "ExternalIP") (V.toList addrs)
  textAt ["address"] addr

-- | The evidence the Kourier-ingress grader weighs (EP-4 M1). Gathered by the IO
-- probe in "Nagare.Ops.Status"; graded purely by 'gradeKourier' so every branch
-- is unit-testable without a cluster.
data KourierEvidence = KourierEvidence
  { loadBalancerExternalIp :: !(Maybe Text)
  -- ^ the Kourier LoadBalancer EXTERNAL-IP ('parseKourierIp')
  , publicIp :: !(Maybe Text)
  -- ^ the Pulumi @publicIp@ output
  , httpCode :: !(Maybe Text)
  -- ^ a curl @%{http_code}@ against @http://\<publicIp>/@; 'Nothing' if curl is
  -- absent or returned @000@
  , nodeExternalIp :: !(Maybe Text)
  -- ^ the node's advertised ExternalIP ('parseNodeExternalIp')
  }
  deriving stock (Generic, Eq, Show)

-- | Grade the Kourier ingress from gathered evidence (EP-4 M1). Reachability is
-- the ground truth: any HTTP response on the reserved public IP proves the
-- gateway serves (k3s ServiceLB assigns the NODE IP as the LB EXTERNAL-IP, so the
-- old @EXTERNAL-IP == publicIp@ equality false-FAILed a healthy cluster). When
-- curl is unavailable, fall back to confirming the node's ExternalIP equals the
-- public IP; if even that is inconclusive, WARN — never FAIL on a healthy
-- ServiceLB cluster.
gradeKourier :: KourierEvidence -> Probe
gradeKourier ev = case ev ^. #loadBalancerExternalIp of
  Nothing -> Probe nm StatusFail "no EXTERNAL-IP assigned to the Kourier LoadBalancer"
  Just lbIp -> case ev ^. #httpCode of
    Just code ->
      Probe nm StatusOk ("serving on " <> publicIpStr <> " (HTTP " <> code <> "; LB EXTERNAL-IP " <> lbIp <> ")")
    Nothing -> case (ev ^. #publicIp, ev ^. #nodeExternalIp) of
      (Just want, Just nodeExt)
        | nodeExt == want -> Probe nm StatusOk ("LB EXTERNAL-IP " <> lbIp <> " fronted by " <> want <> " (node ExternalIP)")
        | otherwise -> Probe nm StatusFail ("node ExternalIP " <> nodeExt <> " != publicIp " <> want)
      (Just want, Nothing) ->
        Probe nm StatusWarn ("LB EXTERNAL-IP " <> lbIp <> "; could not confirm it is fronted by publicIp " <> want <> " (curl unavailable, node ExternalIP not advertised)")
      (Nothing, _) ->
        Probe nm StatusWarn ("LB EXTERNAL-IP " <> lbIp <> " (publicIp unknown)")
  where
    nm = "Kourier ingress"
    publicIpStr = fromMaybe "the public IP" (ev ^. #publicIp)

-- | What a healthy tunnel context looks like from the cluster and from outside (ADR 34).
data TunnelEvidence = TunnelEvidence
  { gatewayServiceType :: !(Maybe Text)
  , connectorReadyReplicas :: !(Maybe Int)
  , publicHttpCode :: !(Maybe Text)
  -- ^ A curl of @http://\<publicIp>/@. 'Nothing' means closed, which is what a tunnel context wants.
  }
  deriving stock (Generic, Eq, Show)

-- | Unlike 'gradeKourier', reachability on the public IP is the failure here: a tunnel context
-- with an answering public address has not closed its perimeter.
gradeTunnelIngress :: TunnelEvidence -> Probe
gradeTunnelIngress ev
  | Just code <- ev ^. #publicHttpCode =
      Probe nm StatusFail ("the public IP still answers HTTP " <> code <> "; a tunnel context's perimeter must be closed")
  | ev ^. #gatewayServiceType /= Just "ClusterIP" =
      Probe nm StatusFail ("the kourier Service is " <> fromMaybe "absent" (ev ^. #gatewayServiceType) <> ", not ClusterIP")
  | maybe True (< 1) (ev ^. #connectorReadyReplicas) =
      Probe nm StatusFail "no Cloudflare Tunnel connector is ready"
  | otherwise =
      Probe nm StatusOk (T.pack (show (fromMaybe 0 (ev ^. #connectorReadyReplicas))) <> " connector(s) ready; kourier is ClusterIP; the public IP is closed")
  where
    nm = "Tunnel ingress"

parseServiceType :: ByteString -> Maybe Text
parseServiceType bs = decodeStrict bs >>= textAt ["spec", "type"]

parseReadyReplicas :: ByteString -> Maybe Int
parseReadyReplicas bs = do
  v <- decodeStrict bs
  case lookupPath ["status", "readyReplicas"] v of
    Just (Aeson.Number count) -> Just (round count)
    _ -> Just 0

-- | The registry hosts listed in @config-deployment@'s
-- @.data.registriesSkippingTagResolving@ (a comma-separated string), trimmed and
-- with empties dropped (EP-4 M2). @Just []@ when @.data@ is present but the key
-- is absent; 'Nothing' only on undecodable JSON.
parseSkipTagResolvingHosts :: ByteString -> Maybe [Text]
parseSkipTagResolvingHosts bs = do
  v <- decodeStrict bs
  pure $ case textAt ["data", "registriesSkippingTagResolving"] v of
    Just s -> filter (not . T.null) (map T.strip (T.splitOn "," s))
    Nothing -> []

-- | The first node's architecture from @kubectl get nodes -o json@
-- (@.items[0].status.nodeInfo.architecture@, e.g. @"amd64"@). 'Nothing' on
-- malformed JSON (EP-4 M3).
parseNodeArch :: ByteString -> Maybe Text
parseNodeArch bs = do
  v <- decodeStrict bs
  Aeson.Array items <- lookupPath ["items"] v
  node <- items V.!? 0
  textAt ["status", "nodeInfo", "architecture"] node

-- | Grade a Docker platform string (e.g. @"linux/arm64"@) against the node arch
-- (e.g. @"amd64"@), comparing the platform's arch token (segment after the first
-- @/@, ignoring any @/variant@) case-insensitively (EP-4 M3). OK on match, WARN
-- otherwise (a mismatch is advisory — it never gates @doctor@'s exit code).
gradeArch :: Text -> Text -> Probe
gradeArch platform nodeArch =
  if T.toLower archTok == T.toLower nodeArch
    then Probe nm StatusOk (platform <> " matches node " <> nodeArch)
    else Probe nm StatusWarn (platform <> " will not run on " <> nodeArch <> " node")
  where
    nm = "build platform"
    archTok = case T.splitOn "/" platform of
      (_os : arch : _) -> arch
      _ -> platform
