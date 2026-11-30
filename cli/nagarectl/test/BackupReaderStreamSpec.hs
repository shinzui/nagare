{-# LANGUAGE OverloadedStrings #-}

-- | EP-281: both backup readers write an archive version to scratch as its
-- body arrives. The fixture sends half the body and waits until that half is
-- on disk before sending the rest, so a reader that holds the whole body
-- before writing never sees the second half.
module BackupReaderStreamSpec (backupReaderStreamTests) where

import Control.Concurrent (threadDelay)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteString)
import Data.IORef
import Data.Text qualified as T
import Gogol qualified as G
import Gogol.Env qualified as Env
import Gogol.Storage qualified as S
import Nagare.Dsl.Prelude
import Nagare.Inventory.ScheduledStore (StoredObject (..), VersionedReader (..))
import Nagare.Inventory.Store.Gogol (newGogolVersionedReaderWithToken)
import Nagare.Inventory.Store.S3 (S3Credentials (..), s3HttpDownload, s3HttpTransport, s3VersionedReader)
import Network.HTTP.Types (status200)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import System.Directory (doesFileExist, getFileSize)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Tasty
import Test.Tasty.HUnit

backupReaderStreamTests :: TestTree
backupReaderStreamTests =
  testGroup
    "Events.BackupReaderStream"
    [ testCase "the GCS reader writes an archive's first half before its second half is sent" $
        streamed $ \port scratch -> do
          let configure = Env.override (S.storageService & G.serviceHost .~ "127.0.0.1" & G.servicePort .~ port & G.serviceSecure .~ False)
          reader <- newGogolVersionedReaderWithToken (pure "fixture-token") configure "fixture-bucket" Nothing
          readVersionToFile reader "databases/mydb/run.sql.gz" "7" scratch
    , testCase "the S3 reader writes an archive's first half before its second half is sent" $
        streamed $ \port scratch -> do
          reader <- s3Reader port
          readVersionToFile reader "databases/mydb/run.sql.gz" "7" scratch
    , testCase "the S3 reader writes nothing when the store answers another version" $
        withSystemTempDirectory "nagare-reader" $ \dir -> do
          landed <- newIORef False
          testWithApplication (pure (archive (dir </> "archive") landed)) $ \port -> do
            reader <- s3Reader port
            result <- readVersionToFile reader "databases/mydb/run.sql.gz" "8" (dir </> "archive")
            result @?= Left "object store answered another object version"
            doesFileExist (dir </> "archive") >>= (@?= False)
    ]

-- | Two halves of 4 MiB each.
half :: Int
half = 4 * 1024 * 1024

streamed :: (Int -> FilePath -> IO (Either Text StoredObject)) -> Assertion
streamed readOnce = withSystemTempDirectory "nagare-reader" $ \dir -> do
  let scratch = dir </> "archive"
  landed <- newIORef False
  testWithApplication (pure (archive scratch landed)) $ \port -> do
    result <- timeout 60000000 (readOnce port scratch)
    result @?= Just (Right (StoredObject "7" (toInteger (2 * half))))
    readIORef landed >>= assertBool "the first half reached scratch before the second was sent"
    getFileSize scratch >>= (@?= toInteger (2 * half))

-- | Version 7 of one archive, for either provider's media read. After the
-- first half, the second waits up to ten seconds for the first to be on disk.
archive :: FilePath -> IORef Bool -> Wai.Application
archive scratch landed _ respond =
  respond . Wai.responseStream status200 [("x-amz-version-id", "7"), ("Content-Type", "application/octet-stream")] $ \write flush -> do
    write (byteString (BS.replicate half 97)) >> flush
    arrived <- timeout 10000000 waitForHalf
    writeIORef landed (arrived == Just ())
    write (byteString (BS.replicate half 98)) >> flush
  where
    waitForHalf = do
      exists <- doesFileExist scratch
      size <- if exists then getFileSize scratch else pure 0
      unless (size >= toInteger (half - 65536)) (threadDelay 20000 >> waitForHalf)

s3Reader :: Int -> IO VersionedReader
s3Reader port = do
  let endpoint = "127.0.0.1:" <> T.pack (show port)
      reach = pure (Right ("http://" <> endpoint, endpoint))
      credentials = S3Credentials "fixture-access" "fixture-secret"
  transport <- s3HttpTransport reach credentials
  download <- s3HttpDownload reach credentials
  pure (s3VersionedReader transport download "nagare-backups")
