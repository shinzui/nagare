module ContextReviewSpec (contextReviewTests) where

import Data.ByteString qualified as BS
import Data.Either (isLeft, isRight)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Context.Review
import Nagare.Dsl.Prelude
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Store (HeadManifest (..), MigrationTombstone (..), ScopeRevision (..))
import Nagare.Resource.Types
import Nagare.Target (ContextName, Mode (Cloud), imageDestinationAllowed, mkContextName, parseContextEnv, profileFromContextMap)
import Nagare.Test.Support.Profiles (tnbProfile)
import System.Directory (createDirectoryIfMissing, createDirectoryLink, createFileLink, doesFileExist, doesPathExist, pathIsSymbolicLink, removeFile)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcessWithExitCode)
import Test.Tasty
import Test.Tasty.HUnit

contextReviewTests :: TestTree
contextReviewTests =
  testGroup
    "local context review"
    [ testCase "operational update and receipt replay preserve later local inputs" $
        withSystemTempDirectory "context-review" $ \root -> do
          let path = root </> "fixture.env"
          BS.writeFile path (TE.encodeUtf8 original)
          plan <- right (prepareProfileReviewAt name path original (Just updated) headValue)
          applyProfileReview path observe plan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 updated)
          bytes <- right (profileReviewBytes plan)
          let receipt = path <> ".reviews" </> T.unpack (digestText (contentDigest bytes)) </> "completed"
          removeFile receipt
          applyProfileReview path (const (pure (Left "history unavailable after local effect"))) plan >>= (@?= Right ())
          BS.writeFile path "later profile"
          applyProfileReview path observe plan >>= (@?= Right ())
          BS.readFile path >>= (@?= "later profile")
    , testCase "F126: a reviewed change applies through a linked context and keeps the link" $
        withSystemTempDirectory "context-review-linked" $ \root -> do
          let real = root </> "real"
              contexts = root </> "contexts"
              target = real </> "fixture.env"
              path = contexts </> "fixture.env"
          createDirectoryIfMissing True (real </> "fixture.env.reviews")
          createDirectoryIfMissing True contexts
          BS.writeFile target (TE.encodeUtf8 original)
          createFileLink target path
          createDirectoryLink (real </> "fixture.env.reviews") (path <> ".reviews")
          plan <- right (prepareProfileReviewAt name path original (Just updated) headValue)
          applyProfileReview path observe plan >>= (@?= Right ())
          pathIsSymbolicLink path >>= (@?= True)
          BS.readFile target >>= (@?= TE.encodeUtf8 updated)
          bytes <- right (profileReviewBytes plan)
          doesFileExist (real </> "fixture.env.reviews" </> T.unpack (digestText (contentDigest bytes)) </> "completed") >>= (@?= True)
          removal <- right (prepareProfileReviewAt name path updated Nothing headValue)
          applyProfileReview path observe removal >>= assertBool "linked removal" . isLeft
          BS.readFile target >>= (@?= TE.encodeUtf8 updated)
          let dangling = contexts </> "dangling.env"
          createFileLink (real </> "missing.env") dangling
          danglingPlan <- right (prepareProfileReviewAt name dangling original (Just updated) headValue)
          applyProfileReview dangling observe danglingPlan >>= assertBool "dangling link" . isLeft
          doesPathExist (real </> "missing.env") >>= (@?= False)
    , testCase "removal retains authority and restores exact bytes" $
        withSystemTempDirectory "context-remove" $ \root -> do
          let path = root </> "fixture.env"
          BS.writeFile path (TE.encodeUtf8 original)
          plan <- right (prepareProfileReviewAt name path original Nothing headValue)
          applyProfileReview path observe plan >>= (@?= Right ())
          doesFileExist path >>= (@?= False)
          doesFileExist (profileRemovalMarker path) >>= (@?= True)
          restoreProfileReview path observe plan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 original)
          doesFileExist (profileRemovalMarker path) >>= (@?= False)
          bytes <- right (profileReviewBytes plan)
          BS.writeFile (profileRemovalMarker path) bytes
          restoreProfileReview path observe plan >>= (@?= Right ())
          doesFileExist (profileRemovalMarker path) >>= (@?= False)
          applyProfileReview path observe plan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 original)
          restoreProfileReview path observe plan >>= (@?= Right ())
    , testCase "builder transport values survive update and exact removal restoration" $
        withSystemTempDirectory "context-builder-inputs" $ \root -> do
          let path = root </> "fixture.env"
              before = original <> "NAGARE_BUILDER_PROJECT=project\nNAGARE_BUILDER_ZONE=zone\nNAGARE_BUILDER_INSTANCE=builder\nNIX_BUILDER_SSH_KEY=/private/key\nNIX_BUILDER_HOST_KEY_B64=cHVibGlj\nNIX_BUILDER_TUNNEL_PORT=28157\n"
          after <- right (renderProfileReplacementPreserving before (profileFromContextMap (parseContextEnv updated)))
          plan <- right (prepareProfileReviewAt name path before (Just after) headValue)
          assertBool "stripped builder inputs accepted" (isLeft (prepareProfileReviewAt name path before (Just updated) headValue))
          assertBool "changed builder accepted" (isLeft (prepareProfileReviewAt name path before (Just (T.replace "='builder'" "='foreign'" after)) headValue))
          BS.writeFile path (TE.encodeUtf8 before)
          applyProfileReview path observe plan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 after)
          removal <- right (prepareProfileReviewAt name path after Nothing headValue)
          applyProfileReview path observe removal >>= (@?= Right ())
          restoreProfileReview path observe removal >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 after)
    , testCase "settings of other programs keep their lines, and the review never holds their values" $
        withSystemTempDirectory "context-foreign-settings" $ \root -> do
          let path = root </> "fixture.env"
              settings = ["export PORTAL_SWITCH=true", "MEIBO_TOKEN='hunter two'"]
              before = original <> T.unlines settings
              edited = T.replace "hunter two" "hunter three" before
          after <- right (renderProfileReplacementPreserving before (profileFromContextMap (parseContextEnv updated)))
          plan <- right (prepareProfileReviewAt name path before (Just after) headValue)
          profileReviewWithheld plan @?= ["PORTAL_SWITCH", "MEIBO_TOKEN"]
          bytes <- right (profileReviewBytes plan)
          assertBool "a value was recorded" (not ("hunter" `BS.isInfixOf` bytes))
          decoded <- right (decodeProfileReview bytes)
          BS.writeFile path (TE.encodeUtf8 edited)
          applyProfileReview path observe decoded >>= assertBool "a changed setting was accepted" . isLeft
          BS.readFile path >>= (@?= TE.encodeUtf8 edited)
          BS.writeFile path (TE.encodeUtf8 before)
          applyProfileReview path observe decoded >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 (updated <> T.unlines settings))
          removeFile (path <> ".reviews" </> T.unpack (digestText (contentDigest bytes)) </> "completed")
          applyProfileReview path (const (pure (Left "history unavailable after local effect"))) decoded >>= (@?= Right ())
    , testCase "a setting that cannot be left out safely is refused" $ do
        let refused label line = do
              let before = original <> line <> "\n"
              after <- right (renderProfileReplacementPreserving before (profileFromContextMap (parseContextEnv updated)))
              assertBool label (isLeft (prepareProfileReviewAt name "/fixture.env" before (Just after) headValue))
        refused "an unknown Nagare field" "export NAGARE_MISSPELT=1"
        refused "a value continued on the next line" "export PORTAL_KEY='first\nsecond'"
        refused "a command" "export PORTAL_KEY=$(cat key)"
        refused "a second command" "export PORTAL_KEY=1; exit 9"
        let before = original <> "export PORTAL_SWITCH=true\n"
        after <- right (renderProfileReplacementPreserving before (profileFromContextMap (parseContextEnv updated)))
        assertBool "a dropped setting" (isLeft (prepareProfileReviewAt name "/fixture.env" before (Just updated) headValue))
        assertBool "a changed setting" (isLeft (prepareProfileReviewAt name "/fixture.env" before (Just (T.replace "=true" "=false" after)) headValue))
        assertBool "a removal that could not be restored" (isLeft (prepareProfileReviewAt name "/fixture.env" before Nothing headValue))
    , testCase "foreign profile and changed history refuse without writing" $
        withSystemTempDirectory "context-refuse" $ \root -> do
          let path = root </> "fixture.env"
          BS.writeFile path (TE.encodeUtf8 original)
          plan <- right (prepareProfileReviewAt name path original (Just updated) headValue)
          applyProfileReview path (const (pure (Right headValue {headGeneration = 2}))) plan >>= assertBool "stale history" . isLeft
          BS.readFile path >>= (@?= TE.encodeUtf8 original)
          BS.writeFile path "foreign"
          applyProfileReview path observe plan >>= assertBool "foreign profile" . isLeft
          BS.readFile path >>= (@?= "foreign")
    , testCase "authority changes and active history cannot be reviewed" $ do
        assertBool "project" (isLeft (prepareProfileReviewAt name "/fixture.env" original (Just "CLOUDSDK_CORE_PROJECT=foreign\nNAGARE_MODE=local\n") headValue))
        assertBool "store" (isLeft (prepareProfileReviewAt name "/fixture.env" original (Just (original <> "NAGARE_INVENTORY_STORE_URL=gs://foreign/history\n")) headValue))
        assertBool "transaction" (isLeft (prepareProfileReviewAt name "/fixture.env" original Nothing headValue {headActiveTransaction = Just "active"}))
    , testCase "the Attic NAR size threshold is an operational input (BUG-11)" $ do
        let next = either (error . show) id (renderProfileReplacement (profileFromContextMap (parseContextEnv (original <> "NAGARE_NIX_CACHE_NAR_SIZE_THRESHOLD=0\n"))))
        assertBool "threshold change refused" (isRight (prepareProfileReviewAt name "/fixture.env" original (Just next) headValue))
    , testCase "removal restore refuses occupying bytes and foreign roots" $
        withSystemTempDirectory "context-restore-conflict" $ \root -> do
          let path = root </> "fixture.env"
          BS.writeFile path (TE.encodeUtf8 original)
          plan <- right (prepareProfileReviewAt name path original Nothing headValue)
          applyProfileReview path observe plan >>= (@?= Right ())
          BS.writeFile path "foreign"
          restoreProfileReview path observe plan >>= assertBool "occupied" . isLeft
          removeFile path
          restoreProfileReview (root </> "other.env") observe plan >>= assertBool "root" . isLeft
    , testCase "replacement decoder rejects extra executable lines and invalid shapes" $ do
        assertBool "extra command" (isLeft (prepareProfileReviewAt name "/fixture.env" original (Just (updated <> "exit 99\n")) headValue))
        let invalid = either (error . show) id (renderProfileReplacement (profileFromContextMap (parseContextEnv (original <> "NAGARE_BOOT_DISK_SIZE_GB=broken\n"))))
        assertBool "invalid shape" (isLeft (prepareProfileReviewAt name "/fixture.env" original (Just invalid) headValue))
    , testCase "canonical quoted replacement preserves shell substitution as literal data" $
        withSystemTempDirectory "context-shell-data" $ \root -> do
          let path = root </> "fixture.env"
              email = "a$(false)@example.com"
              profile = profileFromContextMap (Map.insert "NAGARE_ACME_EMAIL" email (parseContextEnv original))
          replacement <- right (renderProfileReplacement profile)
          plan <- right (prepareProfileReviewAt name path original (Just replacement) headValue)
          BS.writeFile path (TE.encodeUtf8 original)
          applyProfileReview path observe plan >>= (@?= Right ())
          (status, output, _) <- readProcessWithExitCode "bash" ["-c", "source \"$1\"; printf '%s' \"$NAGARE_ACME_EMAIL\"", "profile-test", path] ""
          status @?= ExitSuccess
          output @?= T.unpack email
    , testCase "local foundation authority excludes other scopes and migration" $ do
        let cloud = "CLOUDSDK_CORE_PROJECT=project\nNAGARE_MODE=cloud\nNAGARE_INVENTORY_STORE=gcs\n"
            other = either (error . show) id (mkScopeId Platform "host")
            generation = either (error . show) id (mkScopeGeneration 1)
            revision = ScopeRevision generation (contentDigest "other")
        void (right (prepareProfileReviewAt name "/fixture.env" cloud Nothing headValue))
        assertBool "foreign scope" (isLeft (prepareProfileReviewAt name "/fixture.env" cloud Nothing headValue {headAccepted = Map.singleton other revision}))
        assertBool "migration" (isLeft (prepareProfileReviewAt name "/fixture.env" cloud Nothing headValue {headMigration = Just (MigrationTombstone "gs://elsewhere/history" (contentDigest "old"))}))
    , testCase "fresh request permits returning to a previous profile without replaying old reviews" $
        withSystemTempDirectory "context-repeat-inputs" $ \root -> do
          let path = root </> "fixture.env"
          BS.writeFile path (TE.encodeUtf8 original)
          firstPlan <- right (prepareProfileReview "first" name path original (Just updated) (Just "/fixture-history") headValue)
          applyProfileReview path observe firstPlan >>= (@?= Right ())
          BS.writeFile path (TE.encodeUtf8 original)
          applyProfileReview path observe firstPlan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 original)
          secondPlan <- right (prepareProfileReview "second" name path original (Just updated) (Just "/fixture-history") headValue)
          applyProfileReview path observe secondPlan >>= (@?= Right ())
          BS.readFile path >>= (@?= TE.encodeUtf8 updated)
    , testCase "review roundtrip validates version and binding" $ do
        plan <- right (prepareProfileReviewAt name "/fixture.env" original Nothing headValue)
        bytes <- right (profileReviewBytes plan)
        decoded <- right (decodeProfileReview bytes)
        profileReviewBytes decoded @?= Right bytes
        assertBool "invalid wire" (isLeft (decodeProfileReview "{}"))
    , testCase "a cloud deployer plans images in its delegation's repository of the context's project" $ do
        let operator = tnbProfile & #mode .~ Cloud & #deployer .~ Nothing
            deployer = operator & #deployer .~ Just "kotei-ci"
            own = "us-west1-docker.pkg.dev/tan-nb-exp/kotei-ci/site:kotei-1"
        assertBool "the operator publishes to the platform repository" (imageDestinationAllowed operator "us-west1-docker.pkg.dev/tan-nb-exp/nagare/site:kotei-1")
        assertBool "the operator is held to the platform repository" (not (imageDestinationAllowed operator own))
        assertBool "a deployer publishes to its delegation's repository" (imageDestinationAllowed deployer own)
        assertBool "a deployer stays in the context's project" (not (imageDestinationAllowed deployer "us-west1-docker.pkg.dev/other/kotei-ci/site:kotei-1"))
        assertBool "a deployer's destination is tagged" (not (imageDestinationAllowed deployer "us-west1-docker.pkg.dev/tan-nb-exp/kotei-ci/site"))
        assertBool "a deployer's destination has no digest" (not (imageDestinationAllowed deployer (own <> "@sha256:00")))
    ]
  where
    observe _ = pure (Right headValue)

original, updated :: Text
original = "CLOUDSDK_CORE_PROJECT=project\nNAGARE_MODE=local\n"
updated = either (error . show) id (renderProfileReplacement (profileFromContextMap (parseContextEnv (original <> "NAGARE_MACHINE_TYPE=e2-standard-4\n"))))

name :: ContextName
name = either (error . show) id (mkContextName "fixture")

headValue :: HeadManifest
headValue =
  HeadManifest
    1
    1
    0
    (ContextBinding (either (error . show) id (mkContextId "fixture")) (either (error . show) id (mkName "project")))
    "fixture"
    Map.empty
    Map.empty
    Map.empty
    Map.empty
    Nothing
    Nothing
    Nothing
    Nothing
    Map.empty
    Nothing
    Nothing

right :: (Show e) => Either e a -> IO a
right = either (\err -> assertFailure (show err) >> error "unreachable") pure

prepareProfileReviewAt :: ContextName -> FilePath -> Text -> Maybe Text -> HeadManifest -> Either Text ProfileReview
prepareProfileReviewAt context location before after head =
  prepareProfileReview "fixture-request" context location before after (Just "/fixture-history") head
