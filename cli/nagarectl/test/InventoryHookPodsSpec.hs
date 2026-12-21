-- | IR-66: which hook Pods a converged deploy deletes, through the requests the
-- production code sends to a kubectl that holds the Jobs and Pods.
module InventoryHookPodsSpec (inventoryHookPodsTests) where

import Data.Aeson (Value (..), eitherDecodeStrict', encode, object, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Pair)
import Data.ByteString.Lazy.Char8 qualified as BLC
import Data.Generics.Labels ()
import Data.IORef
import Data.List (isPrefixOf)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.HookPods
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (KubernetesRuntimeConfig), runKubectlWith, withKubectlInterpreter)
import Nagare.Resource.Types (mkPhysicalIdentity)
import Nagare.Test.Model.Fixtures (ok)
import System.Exit (ExitCode (..))
import Test.Tasty
import Test.Tasty.HUnit

inventoryHookPodsTests :: TestTree
inventoryHookPodsTests =
  testGroup
    "superseded hook Pods (IR-66)"
    [ testCase "the earlier completed Jobs lose their Pods and the newest keeps its own" $ do
        (result, writes) <- retire [map hook ["v1", "v2", "v3"]] [complete "v1" 1, complete "v3" 3, complete "v2" 2] (map succeeded ["v1", "v2", "v3"])
        result @?= RetiredPods ["personal/v1-pod", "personal/v2-pod"] []
        writes @?= [("v1-pod", "uid-v1-pod"), ("v2-pod", "uid-v2-pod")]
    , testCase "a failed earlier attempt and an unfinished Job keep their Pods" $ do
        (result, _) <-
          retire
            [map hook ["v1", "failed", "running", "v2"]]
            [complete "v1" 1, job "failed" [condition "Failed"] [], job "running" [] [], complete "v2" 4]
            [succeeded "v1", podOf "failed" "failed-pod" "Failed", podOf "running" "running-pod" "Running", succeeded "v2"]
        result @?= RetiredPods ["personal/v1-pod"] []
    , testCase "a rollback to an earlier completed hook keeps the newest Job's Pod" $ do
        (result, _) <- retire [map hook ["v2", "v1"]] [complete "v1" 1, complete "v2" 2] [succeeded "v2"]
        result @?= mempty
    , testCase "every finished Pod of a superseded Job goes, and a running one stays" $ do
        (result, _) <-
          retire
            [map hook ["v1", "v2"]]
            [complete "v1" 1, complete "v2" 2]
            [podOf "v1" "v1-first" "Failed", podOf "v1" "v1-second" "Succeeded", podOf "v1" "v1-odd" "Running", succeeded "v2"]
        result @?= RetiredPods ["personal/v1-first", "personal/v1-second"] []
    , testCase "a replaced Job, a foreign Pod and another task's Job are left alone" $ do
        (result, _) <-
          retire
            [[hook "v1" & #uid .~ ok (mkPhysicalIdentity "uid-recorded"), hook "v2", hook "v3"], [hook "other"]]
            [complete "v1" 1, complete "v2" 2, complete "v3" 3, complete "other" 0]
            [succeeded "v1", podOf "stranger" "v2-pod" "Succeeded", succeeded "other"]
        result @?= mempty
    , testCase "a task with one completed hook costs no request" $ do
        asked <- newIORef (0 :: Int)
        let config = withKubectlInterpreter (runKubectlWith (\_ -> modifyIORef' asked (+ 1) >> pure (Left "asked"))) (KubernetesRuntimeConfig (fixtureBinding ^. #identity) "hook-pods" (modifyIORef' asked (+ 1) >> pure (Right ())))
        retireSupersededHookPods config [[hook "v1"]] >>= (@?= mempty)
        readIORef asked >>= (@?= 0)
    , testCase "a refused guard or Pod list deletes nothing and says why" $ do
        let config = withKubectlInterpreter (runKubectlWith (\_ -> pure (Right (ExitFailure 1, "", "Error from server (Forbidden): pods is forbidden\n")))) . KubernetesRuntimeConfig (fixtureBinding ^. #identity) "hook-pods" . pure
            jobs = [map hook ["v1", "v2"]]
        retireSupersededHookPods (config (Left "wrong cluster")) jobs >>= (@?= RetiredPods [] ["cluster guard refused: wrong cluster"])
        retireSupersededHookPods (config (Right ())) jobs >>= (@?= RetiredPods [] ["Error from server (Forbidden): pods is forbidden"])
    ]

hook :: Text -> HookJob
hook name' = HookJob "personal" "migrate" name' (ok (mkPhysicalIdentity ("uid-" <> name')))

-- | Retire against a cluster holding these Jobs and Pods: the result and each
-- DELETE's Pod with its UID precondition.
retire :: [[HookJob]] -> [Value] -> [Value] -> IO (RetiredPods, [(Text, Text)])
retire tasks jobs pods = do
  writes <- newIORef []
  let answer request = case request ^. #arguments of
        "get" : "job" : _ -> listed jobs
        "get" : "pods" : _ -> listed pods
        ["delete", "--raw", path, "-f", "-"]
          | "/api/v1/namespaces/personal/pods/" `isPrefixOf` path -> do
              modifyIORef' writes (<> [(T.takeWhileEnd (/= '/') (T.pack path), precondition (request ^. #input))])
              pure (Right (ExitSuccess, "{}", ""))
        other -> pure (Left ("unexpected kubectl call " <> T.pack (show other)))
      listed items = pure (Right (ExitSuccess, BLC.unpack (encode (object ["kind" .= ("List" :: Text), "items" .= items])), ""))
  result <- retireSupersededHookPods (withKubectlInterpreter (runKubectlWith answer) (KubernetesRuntimeConfig (fixtureBinding ^. #identity) "hook-pods" (pure (Right ())))) tasks
  (result,) <$> readIORef writes
  where
    precondition body = case eitherDecodeStrict' (TE.encodeUtf8 (T.pack body)) of
      Right (Object options) | Just (Object conditions) <- KM.lookup "preconditions" options, Just (String uid') <- KM.lookup "uid" conditions -> uid'
      _ -> ""

complete :: Text -> Int -> Value
complete name' hour = job name' [condition "Complete"] ["completionTime" .= ("2026-12-21T0" <> T.pack (show hour) <> ":00:00Z")]

condition :: Text -> Value
condition kind' = object ["type" .= kind', "status" .= ("True" :: Text)]

job :: Text -> [Value] -> [Pair] -> Value
job name' conditions status' =
  object
    [ "kind" .= ("Job" :: Text)
    , "metadata" .= object ["name" .= name', "uid" .= ("uid-" <> name')]
    , "status" .= object (("conditions" .= conditions) : status')
    ]

succeeded :: Text -> Value
succeeded owner = podOf owner (owner <> "-pod") "Succeeded"

podOf :: Text -> Text -> Text -> Value
podOf owner name' phase =
  object
    [ "kind" .= ("Pod" :: Text)
    , "metadata"
        .= object
          [ "name" .= name'
          , "uid" .= ("uid-" <> name')
          , "ownerReferences" .= [object ["kind" .= ("Job" :: Text), "name" .= owner, "uid" .= ("uid-" <> owner), "controller" .= True]]
          ]
    , "status" .= object ["phase" .= phase]
    ]
