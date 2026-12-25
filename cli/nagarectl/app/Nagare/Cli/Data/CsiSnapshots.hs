-- | Data / CsiSnapshots. Executable-private CLI boundary.
--
-- Disk snapshots (EP-299): reviewed capture, scratch restore and prune, and their list.
-- Ownership comes from the accepted inventory; a config file only names a volume.
module Nagare.Cli.Data.CsiSnapshots
  ( csiSubject
  , listCsiSnapshots
  , planCsiSnapshot
  , planCsiRestore
  , planCsiPrune
  )
where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty (NonEmpty (..))
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (getCurrentTime)
import Nagare.Cli.Application.Config (resolveStorageDep)
import Nagare.Cli.Inventory.Planning (inventoryPlanRegistryWithNative)
import Nagare.Cli.Options (CsiChoice (..), StoreCommonOpts (..))
import Nagare.Cli.Runtime.CsiReads (contextCsiTarget)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.Target (activeTarget, resolvePlatformWorkspace)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (pvcName)
import Nagare.Dsl.Types (namespaceText, serviceNameText, volumeNameText)
import Nagare.Inventory.Adapter (ObservationSet)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.CsiEvidence (SnapshotRecord)
import Nagare.Inventory.CsiPrune (decidePrune, pruneChanges)
import Nagare.Inventory.CsiRecords (CsiRecords, storedCsiRecords)
import Nagare.Inventory.CsiRestore
import Nagare.Inventory.CsiScopes (csiSnapshotScopeId, isCsiSnapshotScope, prunable)
import Nagare.Inventory.CsiSnapshot
import Nagare.Inventory.Plan qualified as Plan
import Nagare.Inventory.Status qualified as Status
import Nagare.Inventory.Store (HeadManifest (headIncarnations), InventoryStore, ScopeRevision)
import Nagare.Resource.Inventory
import Nagare.Resource.Types
import Nagare.Storage.CsiList (csiSnapshotRows, formatCsiSnapshots)
import Nagare.Target (ActiveTarget, Mode (Cloud))
import System.Directory (doesFileExist)

-- | The application, namespace and volume a CSI command acts on. With @--namespace@ no
-- config is needed, so a volume whose repository is gone can still be listed and restored;
-- a config that was named must then agree.
csiSubject :: StoreCommonOpts -> CsiChoice -> Text -> IO (Text, Text, Text)
csiSubject copts choice volume = case T.pack <$> choice ^. #namespace of
  Nothing -> fromConfig
  Just namespace
    | copts ^. #file == defaultConfig -> pure (app, namespace, volume)
    | otherwise -> do
        present <- doesFileExist (copts ^. #file)
        unless present (dieT ("config " <> T.pack (copts ^. #file) <> " does not exist"))
        subject@(_, configured, _) <- fromConfig
        unless (configured == namespace) (dieT ("--namespace " <> namespace <> " differs from the config's namespace " <> configured))
        pure subject
  where
    defaultConfig = "nagare/Config.hs"
    app = T.pack (copts ^. #app)
    fromConfig = do
      dep <- resolveStorageDep copts
      unless
        (volume `elem` map (volumeNameText . (^. #name)) (dep ^. #volumes))
        (dieT ("app " <> serviceNameText (dep ^. #name) <> " declares no volume named '" <> volume <> "'"))
      pure (serviceNameText (dep ^. #name), namespaceText (dep ^. #namespace), volume)

data Opened = Opened
  { active :: !ActiveTarget
  , store :: !InventoryStore
  , records :: !CsiRecords
  , history :: !Plan.InventoryHistory
  , snapshot :: !ScopeSnapshot
  }
  deriving stock (Generic)

-- | An operator's own view of a cloud context; a deployer never reaches Google's disks.
opened :: Maybe String -> IO Opened
opened mctx = do
  active <- activeTarget mctx
  unless (active ^. #profile . #mode == Cloud) (dieT "CSI snapshots need a cloud context; use the default archive backend")
  when (isJust (active ^. #profile . #deployer)) (dieT "CSI snapshots need the operator's authority; this context acts as a deployer")
  store <- Inventory.openTargetStoreReadOnly active >>= either (dieT . T.pack . show) pure
  history <- Plan.loadInventoryHistory store >>= either (dieT . T.pack . show) pure
  snapshot <- Inventory.loadTargetSnapshotReadOnly active
  pure Opened {active, store, records = storedCsiRecords store, history, snapshot}

listCsiSnapshots :: Maybe String -> (Text, Text, Text) -> IO ()
listCsiSnapshots mctx (app, namespace, volume) = do
  session <- opened mctx
  now <- getCurrentTime
  scopes <- forScopes (snd <$> Plan.historyAccepted (session ^. #history)) $ \scope ->
    (scope,) <$> maybe (pure Nothing) (evidenceOf session) (if isCsiSnapshotScope (scopeId scope) then snapshotMember scope else Nothing)
  TIO.putStr (formatCsiSnapshots (csiSnapshotRows now (namespace, app, volume) scopes))
  where
    forScopes :: Map ScopeId a -> (a -> IO b) -> IO (Map ScopeId b)
    forScopes = flip traverse

-- | The accepted incarnation, or the exit when an interrupted write left none (ADR 27).
requireRecorded :: Opened -> ManagedResource -> IO PhysicalIdentity
requireRecorded session member =
  maybe
    (dieT (resourceIdText (member ^. #identity) <> " has no recorded incarnation, because the process that created it was interrupted; record it with a reviewed rebind (inventory adopt), then retry"))
    pure
    (Map.lookup (member ^. #identity) (headIncarnations (Plan.historyHead (session ^. #history))))

-- | The completed evidence of a member's accepted incarnation.
evidenceOf :: Opened -> ManagedResource -> IO (Maybe SnapshotRecord)
evidenceOf session member = case Map.lookup (member ^. #identity) (headIncarnations (Plan.historyHead (session ^. #history))) of
  Nothing -> pure Nothing
  Just uid -> (session ^. #records . #snapshotRecord) (physicalIdentityText uid) >>= either dieT pure

planCsiSnapshot :: Maybe String -> (Text, Text, Text) -> Text -> Maybe Text -> FilePath -> IO ()
planCsiSnapshot mctx (app, namespace, volume) identity expiresAt output = do
  expiry <- maybe (pure KeepUntilAsked) (either dieT pure . parseExpiry) expiresAt
  now <- getCurrentTime
  case expiry of
    ExpiresAt time | time <= now -> dieT "--expires-at must be in the future"
    _ -> pure ()
  session <- opened mctx
  (revision, source, claim) <- case [ (revision, scope, resource)
                                    | (revision, scope) <- Map.elems (Plan.historyAccepted (session ^. #history))
                                    , bundle <- scopeBundles scope
                                    , Managed resource <- bundle ^. #declarations
                                    , Kubernetes _ "" kind (Just space) name <- [resource ^. #address]
                                    , (nameText kind, nameText space, nameText name) == ("persistentvolumeclaim", namespace, pvcName app volume)
                                    ] of
    [single] -> pure single
    _ -> dieT ("no accepted volume " <> volume <> " of " <> namespace <> "/" <> app)
  uid <- physicalIdentityText <$> requireRecorded session claim
  binding <-
    (session ^. #records . #claimBinding) uid
      >>= either dieT pure
      >>= maybe (dieT "this volume has no recorded disk: it is not a gce-pd volume, or its application has not run since it was created; deploy it again or use the default archive backend") pure
  (scope, native) <-
    compiled $
      compileCsiSnapshotScope
        CsiSnapshotRequest
          { app
          , volume
          , namespace
          , snapshotId = identity
          , expiry
          , sourceRevision = revision
          , binding
          , target = contextCsiTarget (session ^. #active)
          , location = SourceLocation ("storage snapshot/" <> app <> "/" <> volume) identity
          }
        source
  candidate <- composed session (ReplaceScope scope :| [])
  saveReview session native (\_ _ -> Right Plan.noLifecycleDecisions) candidate output
  TIO.putStrLn "Saved CSI snapshot review. Apply it to capture the volume's disk; the copy is crash-consistent and billed until it is pruned."

planCsiRestore :: Maybe String -> (Text, Text, Text) -> Text -> Text -> Bool -> FilePath -> IO ()
planCsiRestore mctx subject identity restore probe output = do
  session <- opened mctx
  (revision, source, _, evidence) <- acceptedCopy session subject identity
  mapM_ (requireRecorded session) (snapshotMember source)
  recorded <- maybe (dieT ("CSI snapshot " <> identity <> " has no completed evidence, or was pruned")) pure evidence
  (scope, native) <-
    compiled $
      compileCsiRestoreScope
        CsiRestoreRequest {restoreId = restore, snapshotRevision = revision, record = recorded, verifyProbe = probe, location = SourceLocation ("storage restore/" <> scopeIdText (scopeId source)) restore}
        source
  candidate <- composed session (ReplaceScope scope :| [])
  saveReview session native (\_ _ -> Right Plan.noLifecycleDecisions) candidate output
  TIO.putStrLn ("Saved CSI restore review. Apply it to restore into the scratch claim " <> fromMaybe "" (restoreScratchName scope) <> "; the live volume is not touched.")

planCsiPrune :: Maybe String -> (Text, Text, Text) -> Text -> FilePath -> IO ()
planCsiPrune mctx subject identity output = do
  session <- opened mctx
  now <- getCurrentTime
  (_, _, owner, evidence) <- acceptedCopy session subject identity
  mapM_ (requireRecorded session) (Map.lookup owner (Plan.historyAccepted (session ^. #history)) >>= snapshotMember . snd)
  changes <- either dieT pure (pruneChanges now (session ^. #history) owner evidence)
  inventory <- either (dieT . T.pack . show) pure (composeSnapshot (session ^. #snapshot))
  let removing =
        Set.fromList $
          [resource | CollectRetained resource <- NE.toList changes]
            <> [resource ^. #identity | Just (_, scope) <- [Map.lookup owner (Plan.historyAccepted (session ^. #history))], Just resource <- [snapshotMember scope], prunable resource]
      load loader = fst <$> (loader >>= either dieT pure)
  acceptedNative <- load (Status.loadAcceptedNativeSelected removing (session ^. #store) (session ^. #history) inventory)
  retainedNative <- load (Status.loadRetainedNative (session ^. #store) (session ^. #history) inventory)
  candidate <- composed session changes
  saveReview session (Map.restrictKeys (Map.union acceptedNative retainedNative) removing) (decidePrune candidate) candidate output
  TIO.putStrLn ("Saved the prune of CSI snapshot " <> identity <> ". Apply it to delete the snapshot and Google's copy.")

-- | One accepted snapshot of this volume, by the fields its scope recorded.
acceptedCopy :: Opened -> (Text, Text, Text) -> Text -> IO (ScopeRevision, ScopeDeclaration, ScopeId, Maybe SnapshotRecord)
acceptedCopy session (app, namespace, volume) identity = do
  owner <- either dieT pure (csiSnapshotScopeId namespace app volume identity)
  (revision, scope) <- maybe (dieT ("no accepted CSI snapshot " <> identity <> " of " <> namespace <> "/" <> app <> " volume " <> volume)) pure (Map.lookup owner (Plan.historyAccepted (session ^. #history)))
  let named field = Map.lookup ("csi-snapshot." <> field) (scopeOverrides scope)
  unless
    (map named ["namespace", "app", "volume", "id"] == map Just [namespace, app, volume, identity])
    (dieT ("CSI snapshot " <> identity <> " belongs to another volume"))
  evidence <- maybe (pure Nothing) (evidenceOf session) (snapshotMember scope)
  pure (revision, scope, owner, evidence)

compiled :: Either (NonEmpty InventoryError) a -> IO a
compiled = either (dieT . T.intercalate "\n" . map (^. #message) . NE.toList) pure

composed :: Opened -> NonEmpty ScopeChange -> IO CompositionCandidate
composed session changes = either (dieT . T.pack . show) pure (composeInventory (session ^. #snapshot) changes)

saveReview :: Opened -> Map ResourceId (ManagedResource, ByteString) -> (Plan.InventoryHistory -> ObservationSet -> Either (NonEmpty Plan.PlanError) Plan.LifecycleDecisions) -> CompositionCandidate -> FilePath -> IO ()
saveReview session native decide candidate output = do
  (_, workspace) <- resolvePlatformWorkspace (session ^. #active . #contextName)
  Inventory.planInventoryCandidateWithDecider (inventoryPlanRegistryWithNative (session ^. #active) workspace native) decide (session ^. #active) candidate output
