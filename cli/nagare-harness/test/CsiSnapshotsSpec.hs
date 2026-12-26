-- | EP-299 M5: the disk snapshot drill against a simulated cluster and project, whose
-- answers follow from the commands before them.
module CsiSnapshotsSpec (csiSnapshotsTests) where

import Data.Aeson (object, toJSON, (.=))
import Data.Generics.Labels ()
import Data.IORef
import Data.List (isInfixOf, isPrefixOf, isSuffixOf)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Nagare.Contract.V1 (Outcome (..))
import Nagare.Harness.CsiSnapshots
import Nagare.Harness.Prelude hiding ((.=))
import Nagare.Harness.Release.Process
import ReleaseFake
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeFileName, (</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Tasty
import Test.Tasty.HUnit

-- | What the project and the cluster hold.
data Cloud = Cloud
  { stages :: !Int
  , disks :: ![(Text, Text)]
  , copies :: ![(Text, Text)]
  , files :: ![(String, Text)]
  , applied :: ![String]
  , leftover :: !Bool
  , interrupted :: !Bool
  }
  deriving stock (Generic)

csiSnapshotsTests :: TestTree
csiSnapshotsTests =
  testGroup
    "disk snapshot drill (EP-299)"
    [ testCase "runs from the baseline to the empty replan and leaves only the application's disk" $ drilling $ \root cloud -> do
        (runtime, world) <- simulated root cloud
        csiSnapshotDrill runtime (options root)
        said' <- T.unlines <$> lines' world
        mapM_ (`assertMentions` said') ["CSI ready", "snapshot ready, source disk verified", "scratch=before live=after", "archive restore=after", "still billed: pvc-source"]
        names' <- (^. #applied) <$> readIORef cloud
        names' @?= ["image", "legacy-deploy", "stage-1", "stage-2", "deploy", "capture", "restore", "retire", "collect-verify", "collect-scratch", "collect-policy", "prune", "archive", "archive-restore"]
        record <- doesFileExist (root </> "run/record.json")
        assertBool "a record is written" record
    , testCase "an interrupted apply is resumed by a rerun, and finished steps are not repeated" $ drilling $ \root cloud -> do
        modifyIORef' cloud (#interrupted .~ True)
        (runtime, _) <- simulated root cloud
        reason <- refused (csiSnapshotDrill runtime (options root))
        assertMentions "capture stopped" reason
        (again, world) <- simulated root cloud
        csiSnapshotDrill again (options root)
        commands <- rendered root <$> recorded world
        assertBool "the open transaction is resumed" (any ("inventory resume tx-capture" `isInfixOf`) commands)
        assertBool "nothing is deployed twice" (not (any (" deploy --file" `isInfixOf`) commands))
        length . filter (== "capture") . (^. #applied) <$> readIORef cloud >>= (@?= 1)
    , testCase "a disk that outlives the drill is reported, not accepted" $ drilling $ \root cloud -> do
        modifyIORef' cloud (#leftover .~ True)
        (runtime, _) <- simulated root cloud
        refused (csiSnapshotDrill runtime (options root)) >>= assertMentions "differ from the baseline"
    , testCase "another project than the context's is refused before any command" $ drilling $ \root cloud -> do
        (runtime, world) <- simulated root cloud
        refused (csiSnapshotDrill runtime (options root & #project .~ "other")) >>= assertMentions "targets project sandbox"
        length <$> recorded world >>= (@?= 0)
    ]
  where
    options root = CsiDrillOptions {context = "drill", project = "sandbox", runDirectory = Just (root </> "run"), nagarectl = "nagarectl", attempt = 1}
    drilling :: (FilePath -> IORef Cloud -> Assertion) -> Assertion
    drilling body = withSystemTempDirectory "csi-drill" $ \root -> do
      createDirectoryIfMissing True (root </> "config/nagare/contexts")
      TIO.writeFile (root </> "config/nagare/contexts/drill.env") . T.unlines $
        map
          ("export " <>)
          ["NAGARE_MODE=cloud", "CLOUDSDK_CORE_PROJECT=sandbox", "CLOUDSDK_COMPUTE_ZONE=us-central1-a", "NAGARE_REGISTRY_HOST=us-docker.pkg.dev", "NAGARE_ARTIFACT_REGISTRY_ID=nagare", "NAGARE_INSTANCE_NAME=vm", "NAGARE_BASE_DOMAIN='apps.example.com'"]
      newIORef (Cloud 2 [("1", "vm"), ("2", "nagare-data")] [] [] [] False False) >>= body root

simulated :: FilePath -> IORef Cloud -> IO (Runtime, World)
simulated root cloud = fake [("HOME", root), ("XDG_CONFIG_HOME", root </> "config")] $ \command -> do
  state <- readIORef cloud
  let words' = command ^. #arguments
      has needed = needed `isInfixOf` words'
      listing entries = encodeText (toJSON [object ["id" .= identity, "name" .= name] | (identity, name) <- entries])
      ok text = pure (0, text)
      change = modifyIORef' cloud
      land name = do
        change (#applied %~ (<> [name]))
        case name of
          "deploy" -> change (#disks %~ (<> [("3", "pvc-source")]))
          "capture" -> change (#copies .~ [("4", "snap")])
          "restore" -> change (#disks %~ (<> [("5", "pvc-scratch")]))
          "collect-scratch" -> change (#disks %~ (if state ^. #leftover then id else filter ((/= "5") . fst)))
          "prune" -> change (#copies .~ [])
          _ | "stage-" `isPrefixOf` name -> change (#stages %~ subtract 1)
          _ -> pure ()
        ok (outcomeDocument OutcomeConverged ("tx-" <> T.pack name) Nothing)
      review = takeFileName (last words')
      plans tags = writeReview (last words') tags 0 >> ok (if has ["image-plan"] then "Image resource: image:one\n" else "saved\n")
  case command ^. #program of
    "gcloud"
      | has ["projects"] -> ok "123\n"
      | has ["disks", "list"] -> ok (listing (state ^. #disks))
      | has ["snapshots", "list"] -> ok (listing (state ^. #copies))
      | "--flatten=disks[]" `elem` words' -> ok (T.unlines [name <> "\tTrue" | (_, name) <- state ^. #disks, name /= "pvc-scratch"])
      | otherwise -> ok "203.0.113.7\n"
    "docker" -> ok ""
    "curl" -> do
      let host = takeWhile (/= '/') (drop 7 (last words'))
      if "--data-binary" `elem` words'
        then change (#files %~ ((host, T.pack (last (init words'))) :)) >> ok "stored\n"
        else ok (fromMaybe "none" (lookup host (state ^. #files)))
    "kubectl"
      | has ["jsonpath={.metadata.uid}"] -> ok (T.pack ("uid-" <> words' !! 5))
      | has ["jsonpath={.spec.volumeName}"] -> ok (if "restore" `isInfixOf` unwords words' then "pvc-scratch" else "pvc-source")
      | has ["jsonpath={.status.boundVolumeSnapshotContentName}"] -> ok "snapcontent-1"
      | has ["jsonpath={.spec.deletionPolicy}"] -> ok "Retain"
      | has ["persistentvolume"] -> ok ("projects/sandbox/zones/us-central1-a/disks/" <> T.pack (words' !! 5))
      | has ["pods"] -> ok ("{\"version\":1,\"probe\":\"" <> digest "before" <> "\"}")
      | has ["jobs"] -> ok "nagare-csi-verify\nnagare-restore-archivecopy\n"
      | otherwise -> ok ("NAGARE_VOLUME_RESTORE_FILE " <> digest "after" <> " 5 probe\n")
    _
      | has ["bootstrap", "plan"] -> plans (replicate (state ^. #stages) "CreateResource")
      | has ["bootstrap", "apply"], "--contract" `elem` words' -> pure (1, "Invalid option `--contract'")
      | has ["bootstrap", "apply"], takeFileName (words' !! 5) == "stage-1" -> pure (1, "ambiguous tx-1 at op-1: timed out\n")
      | has ["bootstrap", "apply"] -> land (takeFileName (words' !! 5))
      | has ["inventory", "resume"], words' !! 4 == "tx-1" -> land "stage-1"
      | has ["inventory", "apply"]
      , words' !! 4 == root </> "run/reviews/capture"
      , state ^. #interrupted -> do
          change (#interrupted .~ False)
          pure (1, outcomeDocument OutcomeStopped "tx-capture" (Just "connection lost"))
      | has ["inventory", "apply"] -> land (takeFileName (words' !! 4))
      | has ["inventory", "resume"] -> land (drop 3 (words' !! 4))
      | has ["storage", "prune-snapshot"], "rejected-" `isPrefixOf` review -> pure (1, if review == "rejected-early" then "point1 does not expire until later" else "still used by standalone:csi-restore-personal-uploads-csi-uploads-copy1")
      | has ["deploy", "--file"], length (filter (== "--service-volume-recovery") words') /= (if "CsiConfig.hs" `isSuffixOf` (words' !! 4) then 2 else 1) -> pure (1, "service volume recovery must cover exactly the retained volumes")
      | has ["storage", "snapshots"] -> ok "ID STATUS\npoint1 ready 0h\n"
      | "--save-plan" `elem` words' || "--out" `elem` words' -> plans ["CreateResource"]
      | otherwise -> ok "ready\n"
  where
    digest name = if name == ("before" :: Text) then "6db7d803e74f1ffa7d8f5adc0bf95b3e15bf4c8373fffadf546227cc6c6742cb" else "f39592393ef0859cb196a52693d2cea00fb2df784b3c04ae54aa7cadb8e562f8"
