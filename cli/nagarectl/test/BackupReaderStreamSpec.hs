{-# LANGUAGE OverloadedStrings #-}

-- | EP-281: both backup readers write a version to scratch as its body
-- arrives. The fixture sends half the body and waits until that half is on
-- disk before sending the rest, so a reader that holds the whole body before
-- writing never sees the second half. An archive, which may fit neither
-- scratch nor memory, is digested as it arrives, and never from part of it.
module BackupReaderStreamSpec (backupReaderStreamTests) where

import Control.Concurrent (threadDelay)
import Control.Exception (throwIO)
import Crypto.Hash (Digest, SHA256, hash)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteString)
import Data.Either (isLeft)
import Data.Foldable (for_)
import Data.IORef
import Data.Text qualified as T
import Gogol qualified as G
import Gogol.Env qualified as Env
import Gogol.Storage qualified as S
import Nagare.Dsl.Prelude
import Nagare.Inventory.ScheduledStore (ObjectDigest (..), StoredObject (..), VersionedReader (..))
import Nagare.Inventory.Store.Gogol (mediaStallLimit, newGogolVersionedReaderWithToken)
import Nagare.Inventory.Store.S3 (S3Credentials (..), s3HttpDownload, s3HttpTransport, s3VersionedReader)
import Network.HTTP.Types (status200)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (InvalidRequest (ConnectionClosedByPeer), testWithApplication)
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
          reader <- gcsReader mediaStallLimit port
          readVersionToFile reader "databases/mydb/run.sql.gz" "7" scratch
    , testCase "a GCS download may outlast the stall limit while bytes arrive, and fails once they stop (IR-68)" $
        withSystemTempDirectory "nagare-reader" $ \dir -> do
          let limit = 1000000
              serving parts rest port = do
                reader <- gcsReader limit port
                result <- timeout 30000000 (readVersionToFile reader "databases/mydb/run.sql.gz" "7" (dir </> "archive"))
                result @?= Just (if rest then Left "backup object generation could not be downloaded" else Right (StoredObject "7" (parts * 1000)))
          testWithApplication (pure (trickle 12 Ends)) (serving 12 False)
          testWithApplication (pure (trickle 3 Stalls)) (serving 3 True)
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
    , testCase "both readers digest every byte of an exact version" $
        for_ readers $ \reader ->
          testWithApplication (pure (trickle 4 Ends)) $ \port -> do
            result <- reader port >>= \r -> digestVersion r "databases/mydb/run.sql.gz" "7"
            result @?= Right (ObjectDigest (StoredObject "7" 4000) (T.pack (show (hash (BS.replicate 4000 97) :: Digest SHA256))))
    , testCase "a body cut short is unreadable, never the digest of what arrived" $
        for_ readers $ \reader ->
          testWithApplication (pure (trickle 2 Breaks)) $ \port -> do
            result <- reader port >>= \r -> digestVersion r "databases/mydb/run.sql.gz" "7"
            assertBool ("a partial body was digested: " <> show result) (isLeft result)
    , testCase "a GCS digest fails once bytes stop arriving, and the S3 reader digests no other version" $ do
        testWithApplication (pure (trickle 3 Stalls)) $ \port -> do
          reader <- gcsReader 1000000 port
          result <- timeout 15000000 (digestVersion reader "databases/mydb/run.sql.gz" "7")
          result @?= Just (Left "backup object generation could not be downloaded")
        testWithApplication (pure (trickle 1 Ends)) $ \port -> do
          reader <- s3Reader port
          digestVersion reader "databases/mydb/run.sql.gz" "8" >>= (@?= Left "object store answered another object version")
    ]
  where
    readers = [gcsReader mediaStallLimit, s3Reader]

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

data Finish = Ends | Stalls | Breaks
  deriving stock (Eq)

-- | Parts of 1,000 bytes a quarter of a second apart, then the end, silence
-- or a lost connection, by the one exception the test server keeps to itself.
trickle :: Int -> Finish -> Wai.Application
trickle parts finish _ respond =
  respond . Wai.responseStream status200 [("x-amz-version-id", "7"), ("Content-Type", "application/octet-stream")] $ \write flush -> do
    for_ [1 .. parts] $ \_ -> write (byteString (BS.replicate 1000 97)) >> flush >> threadDelay 250000
    when (finish == Stalls) (threadDelay 20000000)
    when (finish == Breaks) (throwIO ConnectionClosedByPeer)

gcsReader :: Int -> Int -> IO VersionedReader
gcsReader limit port = newGogolVersionedReaderWithToken limit (pure "fixture-token") configure "fixture-bucket" Nothing
  where
    configure = Env.override (S.storageService & G.serviceHost .~ "127.0.0.1" & G.servicePort .~ port & G.serviceSecure .~ False)

s3Reader :: Int -> IO VersionedReader
s3Reader port = do
  let endpoint = "127.0.0.1:" <> T.pack (show port)
      reach = pure (Right ("http://" <> endpoint, endpoint))
      credentials = S3Credentials "fixture-access" "fixture-secret"
  transport <- s3HttpTransport reach credentials
  download <- s3HttpDownload reach credentials
  pure (s3VersionedReader transport download "nagare-backups")
