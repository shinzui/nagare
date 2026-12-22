-- | One shared transport/ownership boundary for ordinary commands and migration.
module Nagare.Inventory.Store.Remote (remoteObjectOps, withCommandRemoteStores, BucketDiscovery (..), remoteDiscoveryOps, probeRemoteBucket, provenOwnership, remoteBackupReader) where

import Control.Concurrent.Async (concurrently)
import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Exception (bracket_)
import Data.Aeson (eitherDecodeStrict', withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.ByteString (ByteString)
import Data.Foldable (traverse_)
import Data.Generics.Labels ()
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Gogol qualified as G
import Gogol.Env qualified as Env
import Gogol.Storage qualified as S
import Nagare.Dsl.Prelude
import Nagare.Inventory.ScheduledStore (VersionedReader)
import Nagare.Inventory.Store.Counters (tracePhase)
import Nagare.Inventory.Store.GcloudAuth
import Nagare.Inventory.Store.Gogol
import Nagare.Inventory.Store.ObjectOps
import Nagare.Inventory.Store.ProjectNumbers
import Nagare.Ops.PulumiBackend (GcloudOps (..), bucketOwnershipVerdict, bucketProjectNumberArgs, gcsBucketOfUrl, ownershipReadPause, projectNumberArgs, readProjectNumber, realGcloudOps)
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafePerformIO)
import Text.Read (readMaybe)

data BucketDiscovery
  = BucketOwned !ByteString
  | BucketAbsent
  | BucketForeign !T.Text
  | BucketUnavailable !T.Text
  deriving stock (Eq, Show)

-- | The SDK supplies structured global-name absence even when the operator
-- selects the legacy object transport. Failed CLI descriptions are never proof.
remoteDiscoveryOps :: T.Text -> T.Text -> IO (Either T.Text (BucketDiscovery, ObjectOps, IO (Either T.Text Bool)))
remoteDiscoveryOps project url = case validateGogolLocation project url of
  Left reason -> pure (Left reason)
  Right () -> do
    session <- newGcloudSession project
    case session of
      Left reason -> pure (Left reason)
      Right auth -> case endpointOverride (sessionStorageEndpoint auth) of
        Left reason -> pure (Left reason)
        Right configure -> do
          numbers <- cachedProjectNumbers
          remembered <- (numbers ^. #recall) project
          let live = do
                number <- readProjectNumber ownershipReadPause (sessionCapture auth) (projectNumberArgs project)
                let numeric = number >>= numericProjectNumber
                traverse_ ((numbers ^. #remember) project) numeric
                pure numeric
          number <- maybe live (pure . Just) remembered
          case number of
            Just expected -> do
              created <- newGogolDiscoveryWithToken (sessionToken auth) configure project (quotaProjectFor project (sessionAccount auth)) url
              case created of
                Left reason -> pure (Left reason)
                Right sdk -> do
                  observed <- discoveryBucket sdk
                  selected <- lookupEnv "NAGARE_INVENTORY_GCS_TRANSPORT"
                  let ops = case fromMaybe "gogol" selected of
                        "gogol" -> Right (discoveryObjects sdk)
                        "gcloud" -> Right (discoveryObjects sdk)
                        _ -> Left "NAGARE_INVENTORY_GCS_TRANSPORT must be gogol or gcloud"
                      judge owned = case observed of
                        Left reason -> BucketUnavailable reason
                        Right Nothing -> BucketAbsent
                        Right (Just bytes) -> case eitherDecodeStrict' bytes >>= parseEither (withObject "bucket" (.: "projectNumber")) of
                          Right owner | owner == owned -> BucketOwned bytes
                          Right (_ :: T.Text) -> BucketForeign "bucket belongs to another provider project"
                          Left _ -> BucketUnavailable "bucket metadata has no valid owning project number"
                  -- A remembered number never refuses on its own: reread it live.
                  verdict <- case judge expected of
                    BucketForeign _
                      | isJust remembered -> maybe (BucketUnavailable "selected provider project number is unavailable") judge <$> live
                    result -> pure result
                  pure ((\objects -> (verdict, objects, discoveryPrefixEmpty sdk)) <$> ops)
            Nothing -> pure (Left "selected provider project number is unavailable")

probeRemoteBucket :: T.Text -> T.Text -> IO BucketDiscovery
probeRemoteBucket project bucket = do
  result <- remoteDiscoveryOps project ("gs://" <> bucket <> "/inventory-discovery")
  pure $ either BucketUnavailable (\(verdict, _, _) -> verdict) result

-- | The remote stores a running command has opened, by project and URL
-- (EP-224 M3). Like its cluster sessions, a command proves a bucket's
-- ownership and starts its gcloud session once, however often it opens the
-- store; outside 'withCommandRemoteStores' every open is proved afresh.
commandRemoteStores :: IORef (Maybe (MVar (Map (T.Text, T.Text) ObjectOps)))
commandRemoteStores = unsafePerformIO (newIORef Nothing)
{-# NOINLINE commandRemoteStores #-}

-- | Run a command with its own opened remote stores. A nested call shares
-- the outer command's.
withCommandRemoteStores :: IO a -> IO a
withCommandRemoteStores body =
  readIORef commandRemoteStores >>= \case
    Just _ -> body
    Nothing -> do
      opened <- newMVar Map.empty
      bracket_ (writeIORef commandRemoteStores (Just opened)) (writeIORef commandRemoteStores Nothing) body

-- | The command's store for this project and URL, opened on first use. A
-- refusal is not kept: the next open proves ownership again.
remoteObjectOps :: T.Text -> T.Text -> IO (Either T.Text ObjectOps)
remoteObjectOps project url =
  readIORef commandRemoteStores >>= \case
    Nothing -> openRemoteObjectOps project url
    Just opened -> modifyMVar opened $ \known -> case Map.lookup (project, url) known of
      Just ops -> pure (known, Right ops)
      Nothing -> do
        result <- openRemoteObjectOps project url
        pure (either (const known) (\ops -> Map.insert (project, url) ops known) result, result)

openRemoteObjectOps :: T.Text -> T.Text -> IO (Either T.Text ObjectOps)
openRemoteObjectOps project url = do
  selected <- lookupEnv "NAGARE_INVENTORY_GCS_TRANSPORT"
  case fromMaybe "gogol" selected of
    "gcloud" -> legacy
    "gogol" -> case validateGogolLocation project url of
      Left reason -> pure (Left reason)
      Right () -> do
        session <- newGcloudSession project
        case session of
          Left reason -> pure (Left reason)
          Right auth -> case endpointOverride (sessionStorageEndpoint auth) of
            Left reason -> pure (Left reason)
            Right configureEnv -> do
              owned <- ownership (tracePhase "gcloud ownership read" . sessionCapture auth)
              case owned of
                Left reason -> pure (Left reason)
                Right () -> tracePhase "transport setup" (newGogolObjectOpsWithToken (sessionToken auth) configureEnv project (quotaProjectFor project (sessionAccount auth)) url)
    _ -> pure (Left "NAGARE_INVENTORY_GCS_TRANSPORT must be gogol or gcloud")
  where
    legacy = do
      owned <- ownership (capture realGcloudOps)
      pure (owned >> gcloudObjectOps url)
    ownership capture = case gcsBucketOfUrl url of
      Nothing -> pure (Left "inventory store URL has no GCS bucket")
      Just bucket -> do
        numbers <- cachedProjectNumbers
        provenOwnership numbers ownershipReadPause capture bucket project

-- | In-process reads of a backup bucket (EP-233), opened only after the
-- bucket is proved to belong to the project, as the inventory's is.
remoteBackupReader :: T.Text -> T.Text -> IO (Either T.Text VersionedReader)
remoteBackupReader project bucket = do
  session <- newGcloudSession project
  case session of
    Left reason -> pure (Left reason)
    Right auth -> case endpointOverride (sessionStorageEndpoint auth) of
      Left reason -> pure (Left reason)
      Right configureEnv -> do
        numbers <- cachedProjectNumbers
        owned <- provenOwnership numbers ownershipReadPause (sessionCapture auth) bucket project
        case owned of
          Left reason -> pure (Left reason)
          Right () -> Right <$> newGogolVersionedReaderWithToken mediaStallLimit (sessionToken auth) configureEnv bucket (quotaProjectFor project (sessionAccount auth))

-- | EP-221: the bucket's owning project number and the project's own number
-- are independent reads, so both run at once, each with its own retries.
-- Both must answer and agree before any store exists; the verdict is the
-- one every path uses. EP-226 M4: a remembered project number replaces the
-- project read only when the live bucket owner equals it; any disagreement
-- rereads the project live before the verdict.
provenOwnership :: ProjectNumbers -> (Int -> IO ()) -> ([String] -> IO (Maybe T.Text)) -> T.Text -> T.Text -> IO (Either T.Text ())
provenOwnership numbers pause capture bucket project = do
  remembered <- (numbers ^. #recall) project
  case remembered of
    Just number -> do
      bucketNumber <- bucketRead
      if (bucketNumber >>= numericProjectNumber) == Just number
        then pure (Right ())
        else bucketOwnershipVerdict bucket project bucketNumber <$> projectRead
    Nothing -> do
      (bucketNumber, projectNumber) <- concurrently bucketRead projectRead
      pure (bucketOwnershipVerdict bucket project bucketNumber projectNumber)
  where
    bucketRead = tracePhase "bucket ownership" (readProjectNumber pause capture (bucketProjectNumberArgs bucket))
    projectRead = do
      number <- tracePhase "project ownership" (readProjectNumber pause capture (projectNumberArgs project))
      traverse_ ((numbers ^. #remember) project) (number >>= numericProjectNumber)
      pure number

-- The ordinary Google endpoint and explicit loopback emulators are supported.
-- Do not silently ignore a configured custom endpoint or forward tokens to an
-- arbitrary host. Both JSON and upload routes retain their SDK paths.
endpointOverride :: T.Text -> Either T.Text (StorageEnv -> StorageEnv)
endpointOverride value
  | value `elem` ["", "https://storage.googleapis.com/storage/v1/"] = Right id
  | Just suffix <- T.stripPrefix "http://127.0.0.1:" value
  , Just portText <- T.stripSuffix "/storage/v1/" suffix
  , Just port <- readMaybe (T.unpack portText)
  , port > 0 && port <= 65535 =
      Right (Env.override (S.storageService & G.serviceHost .~ TE.encodeUtf8 "127.0.0.1" & G.servicePort .~ port & G.serviceSecure .~ False))
  | otherwise = Left "inventory SDK requires the default Storage endpoint or an explicit loopback emulator; set NAGARE_INVENTORY_GCS_TRANSPORT=gcloud for other endpoints"
