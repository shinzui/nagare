-- | @nagare-forge-verifier@: proves pinned snapshots and restored disks to Kotei's Forge
-- in one namespace (EP-300).
--
-- > nagare-forge-verifier --namespace kotei-qualify-1 --project my-project --region us-west1 \
-- >   --zone us-west1-a --disk-prefix nagare-csi-0123456789 --credentials /etc/nagare/google.json
--
-- It reads the cluster and Google and writes only @VolumeProof@s. While a request is
-- unfinished it looks every three seconds, because a build waits for its disk to detach;
-- otherwise every fifteen. @/health/ready@ says whether the last round could read everything.
module Main (main) where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, readMVar, tryPutMVar)
import Data.Aeson (Value (Null), decodeStrict, encode)
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (for_)
import Data.Generics.Labels ()
import Data.IORef
import Data.String (fromString)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as TE
import Data.Time (getCurrentTime)
import Nagare.Cluster.InCluster (ApiCall, inClusterApi)
import Nagare.Contract.Prelude
import Nagare.Forge.Google (openCompute)
import Nagare.Forge.Proof (Site (..))
import Nagare.Forge.Verifier
import Nagare.Inventory.CsiEvidence (CsiTarget (..))
import Network.HTTP.Types (status200, status404, status503)
import Network.Wai (Application, pathInfo, responseLBS)
import Network.Wai.Handler.Warp (defaultSettings, runSettings, setHost, setPort)
import Options.Applicative
import System.Exit (die)
import System.IO (BufferMode (..), hSetBuffering, stdout)
import System.Posix.Signals (Handler (Catch), installHandler, sigINT, sigTERM)
import System.Timeout (timeout)

data Options = Options
  { site :: !Site
  , credentials :: !FilePath
  , host :: !String
  , port :: !Int
  }
  deriving stock (Generic)

options :: Parser Options
options =
  Options
    <$> ( Site
            <$> ( CsiTarget
                    <$> text "project" "PROJECT" "The project of the context's disks"
                    <*> text "zone" "ZONE" "The zone of the context's disks"
                    <*> text "region" "REGION" "The region of the context's snapshots"
                    <*> text "disk-prefix" "PREFIX" "What the context's disk driver names its disks after"
                )
            <*> text "namespace" "NAMESPACE" "The one namespace this verifier speaks for"
            <*> strOption (long "verifier" <> metavar "NAME" <> value "nagare-csi-verifier" <> showDefault <> help "The name every proof carries")
        )
    <*> strOption (long "credentials" <> metavar "FILE" <> help "The verifier's external_account configuration, which holds no key")
    <*> strOption (long "host" <> metavar "ADDRESS" <> value "127.0.0.1" <> showDefault <> help "The address of the probe endpoints")
    <*> option auto (long "port" <> metavar "PORT" <> value 8087 <> showDefault <> help "The port of the probe endpoints")
  where
    text name meta about = strOption (long name <> metavar meta <> help about)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  opts <- execParser (info (options <**> helper) (fullDesc <> progDesc "Prove one namespace's pinned snapshots and restored disks to Kotei's Forge."))
  call <- inClusterApi >>= either (die . Text.unpack) pure
  google <- openCompute (opts ^. #site . #target) (opts ^. #credentials) >>= either (die . Text.unpack) pure
  memory <- newMemory
  health <- newIORef (Left "no round has finished yet")
  said <- newIORef []
  stopping <- newEmptyMVar
  let access = Access {api = jsonCall call, google, clock = getCurrentTime}
      settings = setHost (fromString (opts ^. #host)) (setPort (opts ^. #port) defaultSettings)
      stop = void (tryPutMVar stopping ())
      rounds = do
        -- A round that hangs is a failed one.
        result <- fromMaybe (Left "the round took over a minute") <$> timeout 60000000 (verifyOnce (opts ^. #site) access memory)
        writeIORef health (() <$ result)
        let problems = either (\reason -> [("round", reason)]) (^. #withheld) result
        before <- readIORef said
        for_ (filter (`notElem` before) problems) (\(name, reason) -> say (name <> ": not proved: " <> reason))
        writeIORef said problems
        for_ (either (const []) (^. #written) result) (say . (<> ": written"))
        let seconds = if either (const True) (^. #active) result then 3 else 15 :: Int
        stopped <- timeout (seconds * 1000000) (readMVar stopping)
        when (isNothing stopped) rounds
  withAsync (runSettings settings (probes health)) $ \server -> do
    link server
    _ <- installHandler sigTERM (Catch stop) Nothing
    _ <- installHandler sigINT (Catch stop) Nothing
    rounds
  say "stopped"
  where
    say line = putStrLn ("nagare-forge-verifier: " <> Text.unpack line)

jsonCall :: ApiCall -> ApiJson
jsonCall call method path body =
  fmap (fmap (fromMaybe Null . decodeStrict)) <$> call method path ((,) kind . LBS.toStrict . encode <$> body)
  where
    kind = if method == "PATCH" then "application/merge-patch+json" else "application/json"

probes :: IORef (Either Text ()) -> Application
probes health request respond = case pathInfo request of
  ["health", "live"] -> respond (responseLBS status200 [] "live")
  ["health", "ready"] -> do
    verdict <- readIORef health
    respond (either (responseLBS status503 [] . LBS.fromStrict . TE.encodeUtf8) (const (responseLBS status200 [] "ready")) verdict)
  _ -> respond (responseLBS status404 [] "")
