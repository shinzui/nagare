-- | The disk snapshot drill (EP-299 M5): on a disposable cloud context, turn the
-- capability on, give an application a disk of its own, copy it, restore the copy beside
-- it, prune, and prove by Google's numeric identities that nothing else changed and that
-- only the application's own disk is left.
--
-- Everything goes through public commands of the packaged nagarectl. The run directory
-- keeps each review, answer and observation, and a rerun with it continues at the first
-- unfinished step. The context must be bootstrapped and must not have the capability yet.
module Nagare.Harness.CsiSnapshots
  ( CsiDrillOptions (..)
  , csiSnapshotDrill
  )
where

import Control.Monad (void)
import Data.Aeson (FromJSON, Value (..), eitherDecodeStrict, object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.Foldable (toList)
import Data.Generics.Labels ()
import Data.List (sort)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.IO qualified as TIO
import Data.Time (addUTCTime, defaultTimeLocale, diffUTCTime, formatTime, parseTimeM)
import Nagare.Harness.Prelude hiding ((.=))
import Nagare.Harness.Release.Process
import Nagare.Harness.Release.Records (writeSorted)
import Nagare.Harness.Release.Review
import System.Directory (createDirectoryIfMissing, doesFileExist, removePathForcibly)
import System.FilePath ((</>))

data CsiDrillOptions = CsiDrillOptions
  { context :: !Text
  , project :: !Text
  -- ^ Typed by the operator and compared with the context's own: every step below
  -- applies reviews without asking again.
  , runDirectory :: !(Maybe FilePath)
  , nagarectl :: !FilePath
  , attempt :: !Int
  -- ^ Names this round's snapshot and restore; an ID is never reused.
  }
  deriving stock (Eq, Show, Generic)

data Drill = Drill
  { runtime :: !Runtime
  , options :: !CsiDrillOptions
  , root :: !FilePath
  , target :: !Target
  }
  deriving stock (Generic)

data Target = Target
  { zone :: !Text
  , instance' :: !Text
  , registry :: !Text
  , baseDomain :: !Text
  , kubeconfig :: !FilePath
  }
  deriving stock (Generic)

-- | One Google listing's entries, by numeric ID and name.
type Listing = [(Text, Text)]

namespace, app, volume, legacyApp, example, config, legacyConfig :: String
namespace = "personal"
app = "uploads-csi"
volume = "uploads"
legacyApp = "uploads-volume"
example = "cluster/examples/uploads-volume"
config = example </> "nagare/CsiConfig.hs"
legacyConfig = example </> "nagare/Config.hs"

-- | SHA-256 of the bytes @before@ and @after@.
beforeDigest, afterDigest :: Text
beforeDigest = "6db7d803e74f1ffa7d8f5adc0bf95b3e15bf4c8373fffadf546227cc6c6742cb"
afterDigest = "f39592393ef0859cb196a52693d2cea00fb2df784b3c04ae54aa7cadb8e562f8"

-- | The snapshot and restore IDs of this attempt.
pointName, copyName :: CsiDrillOptions -> String
pointName options = "point" <> show (options ^. #attempt)
copyName options = "copy" <> show (options ^. #attempt)

csiSnapshotDrill :: Runtime -> CsiDrillOptions -> IO ()
csiSnapshotDrill runtime options = do
  drill <- open
  let ctl arguments = nagare drill arguments
      say' = note drill
  -- 1. what is there before, with a volume on the shared disk that must not change
  image <- publish drill
  _ <- reviewed drill "legacy-deploy" (deploy legacyConfig [volume] image)
  _ <- once drill "legacy-upload" (upload drill legacyApp "legacy")
  legacyClaim <- once drill "legacy-claim" (claimUid drill legacyApp)
  disksBefore <- listing drill "disks-before" "disks"
  copiesBefore <- listing drill "snapshots-before" "snapshots"
  attachedBefore <- once drill "attachments-before" (attachments drill)
  -- 2. turn the capability on
  number <- once drill "project-number" (captureText runtime "the project cannot be read" (invocation "gcloud" ["projects", "describe", T.unpack (options ^. #project), "--format=value(projectNumber)"]))
  _ <- once drill "enable" $ do
    let review = root' drill "reviews/context"
    removePathForcibly review
    require' drill "the context review was refused" (ctl ["context", "create", T.unpack (options ^. #context), "--force", "--enable-csi-snapshots", "--project-number", T.unpack number, "--save-plan", review])
    require' drill "the context review was not applied" (ctl ["context", "apply", review, "--yes"])
    pure "enabled"
  bootstrap drill
  require' drill "the disk snapshot driver is not ready" (ctl ["storage", "csi-status"])
  say' "CSI ready"
  same "the shared-disk volume's claim" legacyClaim =<< claimUid drill legacyApp
  -- 3. an application on a disk of its own
  _ <- reviewed drill "deploy" (deploy config [volume, "scratch"] image)
  source <- once drill "source-disk" (claimDisk drill ("nagare-vol-" <> app <> "-" <> volume))
  _ <- converged drill "attached-replan"
  say' ("source disk " <> source <> " attached; the replan is empty")
  -- 4. copy, change the live file, restore the copy beside it
  _ <- once drill "upload-before" (upload drill app "before")
  expiry <- once drill "expiry" (T.pack . formatTime defaultTimeLocale timeFormat . addUTCTime lifetime <$> runtime ^. #now)
  _ <- reviewed drill "capture" ["storage", "snapshot", app, volume, "--config", config, "--backend", "csi", "--snapshot-id", point, "--expires-at", T.unpack expiry, "--save-plan"]
  listed <- captureText runtime "the snapshots cannot be listed" (ctl ["storage", "snapshots", app, volume, "--config", config, "--backend", "csi"])
  unless (any (\line -> take 2 (T.words line) == [T.pack point, "ready"]) (T.lines listed)) (refuse ("the snapshot is not listed as ready: " <> listed))
  _ <- once drill "copy-policy" $ do
    content <- kubectl drill ["get", "volumesnapshot", "nagare-snap-" <> app <> "-" <> volume <> "-" <> point, "-o", "jsonpath={.status.boundVolumeSnapshotContentName}"] "the snapshot's content cannot be read"
    policy <- kubectl drill ["get", "volumesnapshotcontent", T.unpack content, "-o", "jsonpath={.spec.deletionPolicy}"] "the copy's deletion policy cannot be read"
    policy <$ same "the copy's deletion policy" "Retain" policy
  say' "snapshot ready, source disk verified, Google's copy kept"
  _ <- once drill "upload-after" (upload drill app "after")
  _ <- reviewed drill "restore" ["storage", "restore", app, volume, point, "--config", config, "--backend", "csi", "--restore-id", copy, "--verify-upload-probe", "--save-plan"]
  scratch <- once drill "scratch-disk" (claimDisk drill ("nagare-csi-restore-" <> app <> "-" <> volume <> "-" <> copy))
  when (scratch == source) (refuse "the restore did not get a disk of its own")
  restored <- once drill "restored-probe" (probeDigest drill)
  same "the restored file" beforeDigest restored
  same "the live file" "after" =<< download drill app
  say' "scratch=before live=after"
  -- 5. prune is refused early, then while the restore uses the copy
  _ <- once drill "early-prune" (pruneRefused drill "early" "does not expire until")
  untilExpiry drill expiry
  _ <- once drill "dependent-prune" (pruneRefused drill "dependent" restoreScope)
  -- 6. remove the restore in order, then the copy
  _ <- reviewed drill "retire" ["inventory", "retire", "--scope", restoreScope, "--out"]
  forM_ ["verify", "scratch", "policy"] $ \role ->
    reviewed drill ("collect-" <> role) ["inventory", "collect", "--resource", restoreScope <> "/" <> copy <> "/" <> role, "--out"]
  _ <- reviewed drill "prune" ["storage", "prune-snapshot", app, volume, point, "--config", config, "--backend", "csi", "--save-plan"]
  -- 7. the archive backend still protects the same volume
  _ <- reviewed drill "archive" ["storage", "snapshot", app, volume, "--config", config, "--snapshot-id", "archive1", "--save-plan"]
  _ <- reviewed drill "archive-restore" ["storage", "restore", app, volume, "archive1", "--config", config, "--restore-id", "archivecopy", "--save-plan"]
  _ <- once drill "archive-manifest" (archiveManifest drill)
  -- 8. what is left
  same "the live file" "after" =<< download drill app
  same "the shared-disk volume's file" "legacy" =<< download drill legacyApp
  same "the shared-disk volume's claim" legacyClaim =<< claimUid drill legacyApp
  same "the application's disk" source =<< claimDisk drill ("nagare-vol-" <> app <> "-" <> volume)
  disksAfter <- google drill "disks"
  copiesAfter <- google drill "snapshots"
  let extra = [entry | entry@(identity, _) <- disksAfter, identity `notElem` map fst disksBefore]
  unless (map fst extra == [source] && all (`elem` disksAfter) disksBefore) (refuse ("the project's disks differ from the baseline by more than the application's own: " <> showText extra))
  unless (copiesAfter == copiesBefore) (refuse ("the project's snapshots differ from the baseline: " <> showText copiesAfter))
  attachedAfter <- attachments drill
  unless (all (`elem` T.lines attachedAfter) (T.lines attachedBefore)) (refuse "a disk attached before the drill is no longer attached the same way")
  _ <- converged drill "recheck"
  writeSorted
    False
    (root' drill "record.json")
    ( object
        [ "schemaVersion" .= (1 :: Int)
        , "context" .= (options ^. #context)
        , "zone" .= (drill ^. #target . #zone)
        , "image" .= image
        , "sourceDisk" .= source
        , "scratchDisk" .= scratch
        , "expiry" .= expiry
        , "restored" .= restored
        , "retained" .= object ["disks" .= map snd extra, "archive" .= ("archive1" :: Text), "archiveScratch" .= ("archivecopy" :: Text)]
        ]
    )
  say' ("scratch disk and snapshot removed, source unchanged; still billed: " <> T.intercalate ", " (map snd extra) <> " and the archive1 archive with its scratch restore")
  say' ("CSI snapshot drill OK: record in " <> T.pack (root' drill "record.json"))
  where
    restoreScope :: String
    restoreScope = "standalone:csi-restore-" <> intercalate' [namespace, app, volume, copy]
    lifetime = 1800
    point = pointName options
    copy = copyName options
    deploy file volumes image =
      ["deploy", "--file", file]
        <> concat [["--service-volume-recovery", name <> "=uploads-backup:uploads-key:v1"] | name <- volumes]
        <> ["--tag", T.unpack (T.takeWhileEnd (/= ':') (T.takeWhile (/= ' ') image)), "--image-resource", T.unpack (T.drop 1 (T.dropWhile (/= ' ') image)), "--save-plan"]

    open = do
      settings <- readContext runtime options
      run' <- maybe (T.unpack <$> captureText runtime "mktemp failed" (invocation "mktemp" ["-d", "/private/tmp/nagare-csi-drill.XXXXXX"])) pure (options ^. #runDirectory)
      forM_ ["steps", "reviews"] (createDirectoryIfMissing True . (run' </>))
      let owner = run' </> "context.txt"
          identity = options ^. #context <> " " <> options ^. #project
      known <- doesFileExist owner
      if known
        then TIO.readFile owner >>= \found -> unless (found == identity) (refuse (T.pack run' <> " belongs to another context: " <> found))
        else TIO.writeFile owner identity
      let drill = Drill runtime options run' settings
      note drill ("run directory " <> T.pack run')
      pure drill

intercalate' :: [String] -> String
intercalate' = T.unpack . T.intercalate "-" . map T.pack

timeFormat :: String
timeFormat = "%Y-%m-%dT%H:%M:%SZ"

-- | The stored context, read as the shell exports it is; the drill then names the context
-- and the project in every command.
readContext :: Runtime -> CsiDrillOptions -> IO Target
readContext runtime options = do
  let configuration = fromMaybe (fromMaybe "" (lookupVariable runtime "HOME") </> ".config") (lookupVariable runtime "XDG_CONFIG_HOME") </> "nagare"
      name = T.unpack (options ^. #context)
      file = configuration </> "contexts" </> (name <> ".env")
  present <- doesFileExist file
  unless present (refuse ("no context at " <> T.pack file))
  stored <- T.lines <$> TIO.readFile file
  let setting key = case [T.dropAround (`elem` ("'\"" :: String)) (T.strip value) | line <- stored, Just value <- [T.stripPrefix ("export " <> key <> "=") line]] of
        value : _ | not (T.null value) -> pure value
        _ -> refuse ("context " <> options ^. #context <> " sets no " <> key)
  when (any ("export NAGARE_MODE=local" `T.isPrefixOf`) stored) (refuse "the disk snapshot drill needs a cloud context")
  project' <- setting "CLOUDSDK_CORE_PROJECT"
  unless (project' == options ^. #project) (refuse ("context " <> options ^. #context <> " targets project " <> project' <> ", not " <> options ^. #project))
  zone' <- setting "CLOUDSDK_COMPUTE_ZONE"
  host <- setting "NAGARE_REGISTRY_HOST"
  repository <- setting "NAGARE_ARTIFACT_REGISTRY_ID"
  Target zone' <$> setting "NAGARE_INSTANCE_NAME" <*> pure (T.intercalate "/" [host, project', repository]) <*> setting "NAGARE_BASE_DOMAIN" <*> pure (configuration </> "kubeconfigs" </> (name <> ".yaml"))

note :: Drill -> Text -> IO ()
note drill message = do
  moment <- drill ^. #runtime . #now
  (drill ^. #runtime . #say) (stampedLine "%H:%M:%SZ" moment "csi-snapshot-drill" message)

root' :: Drill -> FilePath -> FilePath
root' drill = (drill ^. #root </>)

nagare :: Drill -> [String] -> Invocation
nagare drill arguments = invocation (drill ^. #options . #nagarectl) (["--context", T.unpack (drill ^. #options . #context)] <> arguments)

require' :: Drill -> Text -> Invocation -> IO ()
require' drill = require (drill ^. #runtime)

showText :: (Show a) => a -> Text
showText = T.pack . show

same :: Text -> Text -> Text -> IO ()
same what wanted found = unless (wanted == found) (refuse (what <> " changed: expected " <> wanted <> ", found " <> found))

-- * Steps a rerun does not repeat

-- | An observation or an unreviewed step, kept once it succeeded.
once :: Drill -> String -> IO Text -> IO Text
once drill name action = do
  let file = root' drill ("steps" </> name)
  done <- doesFileExist file
  if done
    then TIO.readFile file
    else do
      value <- action
      TIO.writeFile file value
      pure value

-- | Plan a review into the run directory and apply it, returning what the plan printed.
reviewed :: Drill -> String -> [String] -> IO Text
reviewed drill name plan = do
  let review = root' drill ("reviews" </> name)
      planLog = review <> ".plan.log"
  opened <- begun drill name
  unless opened $ do
    removePathForcibly review
    planned <- invoke (drill ^. #runtime) (nagare drill (plan <> [review]) & #stdoutTo .~ WriteTo planLog & #stderrTo .~ SameAsStdout)
    logged <- TIO.readFile planLog
    unless (planned ^. #exit == 0) (refuse (T.pack name <> " plan refused: " <> lastLines 3 (trimEnd logged)))
  applying drill name ["inventory", "apply", review]
  TIO.readFile planLog

-- | Whether a review's apply was started, by this run or an earlier one.
begun :: Drill -> String -> IO Bool
begun drill name = doesFileExist (root' drill ("reviews" </> (name <> ".apply.json")))

-- | Apply a planned review once. An ambiguous stop is resumed as the operator would; a
-- rerun first resumes the transaction an earlier run left open.
applying :: Drill -> String -> [String] -> IO ()
applying drill name command = void . once drill ("applied-" <> name) $ do
  opened <- begun drill name
  if opened
    then
      readApplyOutcome outcome >>= \case
        (AppliedConverged, _, _) -> pure ()
        (_, Just transaction, _) -> resume 1 transaction
        (AppliedStopped reason, _, _) -> stopped reason
        (AppliedAmbiguous transaction, _, _) -> resume 1 transaction
    else BS.writeFile outcome "" >> first' >>= settle 1
  note drill (T.pack name <> " applied")
  pure "applied"
  where
    review = root' drill ("reviews" </> name)
    outcome = review <> ".apply.json"
    -- A bootstrap stage's apply prints no outcome document; its stop line names the
    -- transaction, and every resume then answers with a document.
    first'
      | take 2 command == ["platform", "bootstrap"] = do
          let printed = review <> ".apply.log"
          result <- invoke (drill ^. #runtime) (nagare drill (command <> ["--yes"]) & #stdoutTo .~ WriteTo printed & #stderrTo .~ SameAsStdout)
          logged <- TIO.readFile printed
          pure $
            if result ^. #exit == 0
              then (AppliedConverged, Nothing, "converged")
              else maybe (AppliedStopped (lastLines 3 (trimEnd logged)), Nothing, "stopped") (\found -> (AppliedAmbiguous found, Just found, "ambiguous")) (ambiguousTransaction logged)
      | otherwise = transact command
    transact arguments = do
      let document = review <> ".outcome.json"
      _ <- invoke (drill ^. #runtime) (nagare drill (arguments <> ["--yes", "--contract", "1"]) & #stdoutTo .~ WriteTo document & #stderrTo .~ AppendTo (review <> ".apply.log"))
      answer@(result, transaction, _) <- readApplyOutcome document
      -- Only an answer that names what to resume replaces the last one.
      when (result == AppliedConverged || isJust transaction) (BS.readFile document >>= BS.writeFile outcome)
      pure answer
    settle :: Int -> (ApplyOutcome, Maybe Text, Text) -> IO ()
    settle attempt = \case
      (AppliedConverged, _, _) -> pure ()
      (AppliedAmbiguous transaction, _, _)
        | attempt <= 12 -> (drill ^. #runtime . #pause) 20 >> resume attempt transaction
        | otherwise -> stopped ("still ambiguous: " <> transaction)
      (AppliedStopped reason, _, _) -> stopped reason
    resume attempt transaction = do
      note drill ("resume " <> transaction)
      transact ["inventory", "resume", T.unpack transaction] >>= settle (attempt + 1)
    stopped reason =
      refuse (T.pack name <> " stopped: " <> reason <> "; rerun with this run directory to resume it. If you finished it by hand, create " <> T.pack (root' drill ("steps/applied-" <> name)))

-- | Bootstrap stages until a plan is empty; an unchanged stage after an apply is a stop.
bootstrap :: Drill -> IO ()
bootstrap drill = go (1 :: Int) Nothing
  where
    go n previous
      | n > 12 = refuse "the bootstrap did not converge in 12 stages"
      | otherwise = do
          let name = "stage-" <> show n
              review = root' drill ("reviews" </> name)
          opened <- begun drill name
          counts <- if opened then readReviewCounts review >>= either refuse pure else planBootstrap drill name
          work <- readReviewWork review >>= either refuse pure
          unless (isConverged AllOperations counts) $ do
            when (previous == Just work) (refuse (noProgress "bootstrap" n work))
            applying drill name ["platform", "bootstrap", "apply", review]
            go (n + 1) (Just work)

planBootstrap :: Drill -> String -> IO ReviewCounts
planBootstrap drill name = do
  let review = root' drill ("reviews" </> name)
  removePathForcibly review
  require' drill (T.pack name <> " was refused") (nagare drill ["platform", "bootstrap", "plan", "--out", review])
  readReviewCounts review >>= either refuse pure

-- | A bootstrap plan must have nothing to do.
converged :: Drill -> String -> IO ()
converged drill name = do
  counts <- planBootstrap drill name
  unless (isConverged AllOperations counts) (refuse (T.pack name <> " is not empty: " <> showText (counts ^. #actions)))

-- * The application

-- | Build and publish the example once; the answer is @IMAGE:TAG RESOURCE@.
publish :: Drill -> IO Text
publish drill = once drill "image" $ do
  moment <- drill ^. #runtime . #now
  tag <- once drill "tag" (pure (T.pack ("csi-" <> formatTime defaultTimeLocale "%Y%m%d%H%M%S" moment)))
  let image = drill ^. #target . #registry <> "/uploads-volume:" <> tag
      archive = root' drill "image.tar"
      docker arguments = require' drill ("docker " <> T.pack (concat (take 1 arguments)) <> " failed") (invocation "docker" arguments)
  docker ["build", "--platform", "linux/amd64", "-t", T.unpack image, example]
  docker ["save", T.unpack image, "-o", archive]
  printed <- reviewed drill "image" ["app", "image-plan", "--archive", archive, "--destination", T.unpack image, "--key", T.unpack tag, "--save-plan"]
  case [resource | line <- T.lines printed, Just resource <- [T.stripPrefix "Image resource: " line]] of
    [resource] -> pure (image <> " " <> T.strip resource)
    _ -> refuse "the image review named no single resource"

-- | curl the application by name at the VM's address, so the drill needs no public DNS.
request :: Drill -> String -> String -> [String] -> IO Text
request drill name path extra = do
  let target' = drill ^. #target
  address <-
    once drill "address" $
      captureText (drill ^. #runtime) "the VM's address cannot be read" $
        invocation "gcloud" ["compute", "instances", "describe", T.unpack (target' ^. #instance'), "--project=" <> T.unpack (drill ^. #options . #project), "--zone=" <> T.unpack (target' ^. #zone), "--format=value(networkInterfaces[0].accessConfigs[0].natIP)"]
  let host = name <> "." <> namespace <> "." <> T.unpack (target' ^. #baseDomain)
  captureText (drill ^. #runtime) (T.pack host <> path' <> " did not answer") $
    invocation "curl" (["-fsS", "--retry", "10", "--retry-all-errors", "--max-time", "60", "--resolve", host <> ":80:" <> T.unpack address] <> extra <> ["http://" <> host <> path])
  where
    path' = T.pack path

upload :: Drill -> String -> String -> IO Text
upload drill name content = do
  _ <- request drill name "/upload/probe" ["--data-binary", content]
  same "the uploaded file" (T.pack content) =<< download drill name
  pure (T.pack content)

download :: Drill -> String -> IO Text
download drill name = request drill name "/files/probe" []

pruneRefused :: Drill -> String -> String -> IO Text
pruneRefused drill phase reason = do
  let review = root' drill ("reviews/rejected-" <> phase)
      logged = review <> ".log"
  answered <- invoke (drill ^. #runtime) (nagare drill ["storage", "prune-snapshot", app, volume, pointName (drill ^. #options), "--config", config, "--backend", "csi", "--save-plan", review] & #stdoutTo .~ WriteTo logged & #stderrTo .~ SameAsStdout)
  printed <- TIO.readFile logged
  issued <- doesFileExist (review </> "review.json")
  when (answered ^. #exit == 0 || issued) (refuse ("the " <> T.pack phase <> " prune was not refused"))
  unless (T.pack reason `T.isInfixOf` printed) (refuse ("the " <> T.pack phase <> " prune was refused for another reason: " <> lastLines 3 (trimEnd printed)))
  pure printed

untilExpiry :: Drill -> Text -> IO ()
untilExpiry drill expiry = do
  moment <- drill ^. #runtime . #now
  deadline <- maybe (refuse ("the recorded expiry is unreadable: " <> expiry)) pure (parseTimeM True defaultTimeLocale timeFormat (T.unpack expiry))
  let left = ceiling (diffUTCTime deadline moment) + 1 :: Int
  when (left > 1) $ do
    note drill ("waiting " <> showText left <> " s for the snapshot to expire")
    (drill ^. #runtime . #pause) left

-- * Observations

kubectl :: Drill -> [String] -> Text -> IO Text
kubectl drill arguments message =
  captureText (drill ^. #runtime) message $
    withVariable "KUBECONFIG" (drill ^. #target . #kubeconfig) (invocation "kubectl" (["-n", namespace, "--request-timeout=30s"] <> arguments))

claimUid :: Drill -> String -> IO Text
claimUid drill name = kubectl drill ["get", "persistentvolumeclaim", "nagare-vol-" <> name <> "-" <> volume, "-o", "jsonpath={.metadata.uid}"] (T.pack name <> "'s claim cannot be read")

-- | The numeric ID of the Google disk behind a claim.
claimDisk :: Drill -> String -> IO Text
claimDisk drill claim = do
  bound <- kubectl drill ["get", "persistentvolumeclaim", claim, "-o", "jsonpath={.spec.volumeName}"] (T.pack claim <> " cannot be read")
  handle <- kubectl drill ["get", "persistentvolume", T.unpack bound, "-o", "jsonpath={.spec.csi.volumeHandle}"] ("the volume of " <> T.pack claim <> " cannot be read")
  disks <- google drill "disks"
  case [identity | (identity, name) <- disks, name == T.takeWhileEnd (/= '/') handle] of
    [identity] -> pure identity
    _ -> refuse (T.pack claim <> " has no single Google disk: " <> handle)

-- | What the restore's Job found in the scratch copy, from its termination message.
probeDigest :: Drill -> IO Text
probeDigest drill = do
  message <- kubectl drill ["get", "pods", "-l", "job-name=nagare-csi-verify-" <> app <> "-" <> volume <> "-" <> copyName (drill ^. #options), "-o", "jsonpath={.items[*].status.containerStatuses[*].state.terminated.message}"] "the restore's report cannot be read"
  decoded "the restore's report" message >>= \case
    Object fields | Just (String digest) <- KeyMap.lookup "probe" fields -> pure digest
    _ -> refuse ("the restore's report holds no digest: " <> message)

-- | The archive restore prints each restored file's digest and size.
archiveManifest :: Drill -> IO Text
archiveManifest drill = do
  jobs <- kubectl drill ["get", "jobs", "-o", "jsonpath={range .items[*]}{.metadata.name}{\"\\n\"}{end}"] "the restore Jobs cannot be listed"
  job <- case filter ("archivecopy" `T.isInfixOf`) (T.lines jobs) of
    [single] -> pure single
    found -> refuse ("expected one archive restore Job, found " <> showText found)
  logged <- kubectl drill ["logs", "job/" <> T.unpack job, "-c", "restore"] "the archive restore's log cannot be read"
  let wanted = ["NAGARE_VOLUME_RESTORE_FILE", afterDigest, "5"]
  unless (any (\line -> take 3 (T.words line) == wanted && "probe" `T.isSuffixOf` line) (T.lines logged)) (refuse "the archive restore does not hold the live file")
  note drill "archive restore=after"
  pure logged

attachments :: Drill -> IO Text
attachments drill =
  captureText (drill ^. #runtime) "the VM's disks cannot be read" $
    invocation "gcloud" ["compute", "instances", "describe", T.unpack (drill ^. #target . #instance'), "--project=" <> T.unpack (drill ^. #options . #project), "--zone=" <> T.unpack (drill ^. #target . #zone), "--flatten=disks[]", "--format=value(disks.deviceName,disks.source,disks.autoDelete)"]

listing :: Drill -> String -> String -> IO Listing
listing drill name kind =
  once drill name (T.unlines . map (\(identity, found) -> identity <> " " <> found) <$> google drill kind)
    <&> map (fmap (T.drop 1) . T.breakOn " ")
    . T.lines

google :: Drill -> String -> IO Listing
google drill kind = do
  printed <- captureText (drill ^. #runtime) ("Google's " <> T.pack kind <> " cannot be listed") (invocation "gcloud" ["compute", kind, "list", "--project=" <> T.unpack (drill ^. #options . #project), "--format=json(id,name)"])
  entries <- decoded ("Google's " <> T.pack kind) printed
  let field name = \case
        Object fields | Just (String value) <- KeyMap.lookup (Key.fromText name) fields -> Just value
        _ -> Nothing
  case traverse (\entry -> (,) <$> field "id" entry <*> field "name" entry) (toList (entries :: [Value])) of
    Just found -> pure (sort found)
    Nothing -> refuse ("Google's " <> T.pack kind <> " listing has an entry without an ID")

decoded :: (FromJSON a) => Text -> Text -> IO a
decoded what text = either (\reason -> refuse (what <> " did not decode: " <> T.pack reason)) pure (eitherDecodeStrict (TE.encodeUtf8 text))
