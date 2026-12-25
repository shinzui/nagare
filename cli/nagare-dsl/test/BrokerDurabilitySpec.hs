module BrokerDurabilitySpec (durabilityTests) where

import Data.Aeson (Result (..), Value (..), fromJSON)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy (fromStrict, toStrict)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Yaml qualified as Yaml
import Nagare.Dsl.Broker
import Nagare.Dsl.Broker.Render
import Nagare.Dsl.Config (encodeBroker)
import Nagare.Dsl.Load (LoadError (..), decodeBroker)
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (Resources (..), mkQuantity)
import System.Exit (ExitCode (..))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcessWithExitCode)
import Test.Tasty
import Test.Tasty.Golden (goldenVsString)
import Test.Tasty.HUnit

durabilityTests :: Broker -> TestTree
durabilityTests legacy =
  testGroup
    "broker durability"
    [ goldenVsString "durable Redpanda" "test/golden/broker-redpanda-durable.statefulset.yaml" (pure (fromStrict rendered))
    , testCase "only the StatefulSet changes" $ do
        withBrokerDurability BrokerDevelopment durable @?= limited
        renderBrokerPvc durable @?= renderBrokerPvc limited
        renderBrokerService durable @?= renderBrokerService limited
        durable ^. #topics @?= legacy ^. #topics
        decodeBroker (toStrict (encodeBroker durable)) @?= Right durable
        assertBool "default must stay absent" (not (BS.isInfixOf "durability" encoded))
        decodeWith "\"development\"" @?= Right limited
        decodeWith "\"durable\"" @?= Right durable
        mapM_
          ( \v -> case decodeWith v of
              Left (MarshalError "durability" _) -> pure ()
              other -> assertFailure (show other)
          )
          ["null", "true", "0", "[]", "{}", "\"Durable\"", "\"\""]
    , testCase "preparation precedes start and preserves argument boundaries" $ do
        (start, _) <- scripts rendered
        case start of
          "/bin/sh" : "-ec" : script : zero : args -> do
            assertBool "no bypass or dev mode" (all (\arg -> not (any (`T.isInfixOf` arg) ["--mode", "dev-container", "bypass-fsync", "developer_mode"])) args)
            let extra = "literal $(exit 99) *"
                run stub = withStub stub $ \rpk -> readProcessWithExitCode "/bin/sh" (map T.unpack (["-ec", rpk script, zero] <> args <> [extra])) ""
            (code, out, _) <- run "printf '%s\\n' \"$@\""
            code @?= ExitSuccess
            T.lines (T.pack out) @?= ["redpanda", "config", "set", "redpanda.developer_mode", "false", "redpanda", "start"] <> args <> [extra]
            (failed, _, _) <- run "if [ \"$2\" = config ]; then exit 23; fi"
            failed @?= ExitFailure 23
          _ -> assertFailure "unexpected durable entrypoint"
    , testCase "cache hook reads back, never rewrites and fails closed" $ do
        (_, hook) <- scripts rendered
        case hook of
          ["timeout", "-k", "5", "180", "/bin/sh", "-ec", script] -> do
            let check replies expected calls = withStub (stubReplies replies) $ \rpk -> do
                  (code, out, err) <- readProcessWithExitCode "timeout" ["5", "/bin/sh", "-ec", "exec 3>&1\n" <> T.unpack (rpk (T.replace "sleep 1" ":" script))] ""
                  assertEqual err expected code
                  lines out @?= calls
                get = "get write_caching_default -X admin.hosts=127.0.0.1:9644"
                put = "set write_caching_default false -X admin.hosts=127.0.0.1:9644"
            check ["false"] ExitSuccess [get]
            check ["\"false\""] ExitSuccess [get]
            check ["fail", "\"true\"", "ok", "true", "false"] ExitSuccess [get, get, put, get, get]
            check ["true", "fail", "\"false\""] ExitSuccess [get, put, get]
            check ["disabled"] (ExitFailure 1) [get]
            check ["false extra"] (ExitFailure 1) [get]
            check ["true", "ok", "fail", "?"] (ExitFailure 1) [get, put, get, get]
            check ["true", "fail", "true", "?"] (ExitFailure 1) [get, put, get, get]
          _ -> assertFailure "unbounded or missing postStart"
    ]
  where
    limit = either (error . show) id (mkQuantity "1536Mi")
    limited = legacy & #sizing . #resources .~ Just (Resources Nothing Nothing Nothing (Just limit))
    durable = withBrokerDurability BrokerDurable limited
    rendered = renderBrokerStatefulSet durable
    encoded = toStrict (encodeBroker limited)
    decodeWith value = decodeBroker ("{\"durability\":" <> value <> "," <> BS.drop 1 encoded)

scripts :: BS.ByteString -> IO ([Text], [Text])
scripts bytes = do
  root <- either (fail . show) pure (Yaml.decodeEither' bytes)
  let at value [] = pure value
      at (Object o) (k : ks) | Just v <- KM.lookup k o = at v ks
      at _ _ = fail "missing broker field"
  Array containers <- at root ["spec", "template", "spec", "containers"]
  [container] <- pure (foldr (:) [] containers)
  let command path =
        at container path >>= \v -> case fromJSON v of
          Success args -> pure args
          Error e -> fail e
  (,) <$> command ["command"] <*> command ["lifecycle", "postStart", "exec", "command"]

withStub :: String -> ((Text -> Text) -> IO a) -> IO a
withStub body run = withSystemTempDirectory "rpk" $ \dir -> do
  let file = dir <> "/stub"
  writeFile file ("#!/bin/sh\nset -eu\n" <> body <> "\n")
  run (T.replace "/usr/bin/rpk" ("/bin/sh '" <> T.pack file <> "'"))

-- Separate stdout for the get response from the argv trace on descriptor 3.
stubReplies :: [String] -> String
stubReplies replies =
  unlines
    [ "cd \"$(dirname \"$0\")\""
    , "test \"$1 $2\" = 'cluster config'"
    , "shift 2"
    , "echo \"$*\" >&3"
    , "if [ \"$1\" = set ]; then exec >/dev/null; fi"
    , "test -e count || echo 0 > count"
    , "n=$(($(cat count)+1)); echo \"$n\" > count"
    , "case $n in"
    , unlines [show n <> ") " <> (if v == "fail" then "exit 1" else "echo '" <> v <> "'") <> " ;;" | (n, v) <- zip [1 :: Int ..] replies]
    , "*) echo unexpected ;;"
    , "esac"
    ]
