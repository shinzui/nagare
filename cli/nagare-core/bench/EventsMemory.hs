{-# LANGUAGE OverloadedStrings #-}

-- | EP-281: a reproducible heap profile of the lifecycle worker's backup
-- collection. One activation and three collection cycles run the real
-- collector and a real backup reader, over HTTP, against an in-process fake
-- bucket at the intranet's scale: a listing of tens of thousands of live
-- objects and, in the second cycle, one archive of a gibibyte.
--
-- > cabal run -v1 events-memory --enable-benchmarks -- gcs 47922 1024 +RTS -T -hT -i0.5 -s -RTS
--
-- Arguments: the provider (@gcs@ or @s3@), the live objects already in the
-- bucket, and the large archive's size in MiB.
module Main (main) where

import Control.Monad (forM_, join)
import Crypto.Hash (Digest, SHA256, hashFinalize, hashInit, hashUpdate)
import Crypto.Hash qualified as Hash
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (byteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.IORef
import Data.List (foldl', sortOn)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import GHC.Stats (GCDetails (..), RTSStats (..), getRTSStats, getRTSStatsEnabled)
import Gogol qualified as G
import Gogol.Env qualified as Env
import Gogol.Storage qualified as S
import Nagare.Cluster.GcsJob (MinioRef (..), StoreBackend (..))
import Nagare.Database.Backup (renderInventoryDbBackupCronJob)
import Nagare.Dsl.Database (Engine (Postgres))
import Nagare.Dsl.Prelude
import Nagare.Events.Backup
import Nagare.Events.BackupCollector
import Nagare.Events.Materialize (enableFeed)
import Nagare.Events.Source (initialCheckpoint)
import Nagare.Events.Source.Facts (ResourceRef (..))
import Nagare.Events.Store (filesystemObjectOps, newFeedStore)
import Nagare.Inventory.Backup (scheduledReceiptExpectationFromCronJob)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (HourlyRecoveryPoint))
import Nagare.Inventory.ScheduledStore (VersionedReader)
import Nagare.Inventory.Store.Gogol (mediaStallLimit, newGogolVersionedReaderWithToken)
import Nagare.Inventory.Store.S3 (S3Credentials (..), s3HttpDownload, s3HttpTransport, s3VersionedReader)
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Network.HTTP.Types (status200, status404)
import Network.Wai qualified as Wai
import Network.Wai.Handler.Warp (testWithApplication)
import System.Environment (getArgs)
import System.IO.Temp (withSystemTempDirectory)
import System.Mem (performMajorGC)

-- | Hourly schedules, as on the intranet (about 1,250 objects a day).
scheduleCount :: Int
scheduleCount = 26

mib :: Int
mib = 1024 * 1024

data Content
  = Bytes !ByteString
  | -- | That many bytes of a fixed pattern, generated as they are sent.
    Pattern !Int

data Added = Added
  { version :: !Text
  , modified :: !UTCTime
  , content :: !Content
  }
  deriving stock (Generic)

data Bucket = Bucket
  { baseline :: !Int
  -- ^ Live objects present before activation, generated on each listing.
  , epoch :: !UTCTime
  , added :: !(IORef (Map Text Added))
  }
  deriving stock (Generic)

main :: IO ()
main = do
  (provider, objects, largeMiB) <-
    getArgs >>= \case
      [p, n, m] | p `elem` ["gcs", "s3"] -> pure (p, read n, read m)
      [] -> pure ("gcs", 47922, 1024)
      _ -> fail "usage: events-memory [gcs|s3 OBJECTS LARGE_MIB]"
  stats <- getRTSStatsEnabled
  unless stats (fail "run with +RTS -T")
  now <- getCurrentTime
  added' <- newIORef Map.empty
  let bucket = Bucket objects now added'
  testWithApplication (pure (server bucket)) $ \port -> withSystemTempDirectory "events-memory" $ \dir -> do
    reader <- readerFor provider port
    feed <- newFeedStore =<< filesystemObjectOps dir
    _ <- enableFeed feed binding "epoch-1" initialCheckpoint >>= either (fail . show) pure
    let ops = CollectorOps reader "s3://nagare-backups/" (\_ -> pure (Right (signingKeyHex, secretIncarnation))) getCurrentTime
    report "start"
    _ <- activateCollection feed binding ops schedules >>= either (fail . show) pure
    report "activation"
    forM_ (zip [1 :: Int ..] [[mib, mib, mib, mib], [largeMiB * mib, mib, mib, mib], [mib, mib, mib, mib]]) $ \(cycle', sizes) -> do
      at <- getCurrentTime
      forM_ (zip [0 ..] sizes) $ \(i, size) -> upload bucket (schedules !! i) (runId (cycle' * 100 + i)) at size
      outcome <- collectOnce feed binding ops defaultCollectBudget schedules >>= either (fail . show) pure
      putStrLn ("cycle " <> show cycle' <> ": listed " <> show (outcome ^. #listed) <> ", verified " <> show (outcome ^. #verified) <> ", deferred " <> show (outcome ^. #deferred) <> ", failures " <> show (outcome ^. #failures))
      report ("cycle " <> show cycle')
  where
    report label' = do
      performMajorGC
      s <- getRTSStats
      putStrLn (label' <> ": live " <> megabytes (gcdetails_live_bytes (gc s)) <> ", max live " <> megabytes (max_live_bytes s) <> ", max in use " <> megabytes (max_mem_in_use_bytes s))
    megabytes n = show (n `div` fromIntegral mib) <> " MiB"

readerFor :: String -> Int -> IO VersionedReader
readerFor provider port
  | provider == "gcs" =
      newGogolVersionedReaderWithToken mediaStallLimit (pure "fixture-token") (Env.override (S.storageService & G.serviceHost .~ "127.0.0.1" & G.servicePort .~ port & G.serviceSecure .~ False)) "nagare-backups" Nothing
  | otherwise = do
      let endpoint = "127.0.0.1:" <> T.pack (show port)
          reach = pure (Right ("http://" <> endpoint, endpoint))
          credentials = S3Credentials "fixture-access" "fixture-secret"
      s3VersionedReader <$> s3HttpTransport reach credentials <*> s3HttpDownload reach credentials <*> pure "nagare-backups"

-- * The bucket

-- | One run of a schedule: its archive, then its signed receipt.
upload :: Bucket -> BackupSchedule -> Text -> UTCTime -> Int -> IO ()
upload bucket schedule' run' at size = do
  let archiveKey' = schedule' ^. #keyPrefix <> run' <> ".sql.gz"
      content' = Pattern size
      receipt = receiptFor schedule' run' (sha256Of content')
  modifyIORef' (bucket ^. #added) (Map.insert archiveKey' (Added "1" at content') . Map.insert (archiveKey' <> ".receipt.json") (Added "2" (addUTCTime 1 at) (Bytes receipt)))

-- | Every live object under a prefix, in key order: per schedule, the
-- uploaded runs (whose run numbers sort first), then the generated baseline
-- runs. The list is produced as it is consumed, never held whole.
listing :: Bucket -> Text -> IO [(Text, Text, Integer, UTCTime)]
listing bucket prefix = do
  uploaded <- readIORef (bucket ^. #added)
  let perSchedule = bucket ^. #baseline `div` (2 * scheduleCount)
      under schedule' = [(key, a ^. #version, contentSize (a ^. #content), a ^. #modified) | (key, a) <- Map.toAscList uploaded, (schedule' ^. #keyPrefix) `T.isPrefixOf` key]
      generated schedule' =
        [ entry
        | n <- [1 .. perSchedule]
        , let key = schedule' ^. #keyPrefix <> runId (100000 + n) <> ".sql.gz"
              at = addUTCTime (negate (fromIntegral (3600 * (perSchedule - n + 1)))) (bucket ^. #epoch)
        , entry <- [(key, "1", 524288, at), (key <> ".receipt.json", "2", 1200, addUTCTime 1 at)]
        ]
  pure
    [ entry
    | schedule' <- sortOn (^. #keyPrefix) schedules
    , prefix `T.isPrefixOf` (schedule' ^. #keyPrefix)
    , entry <- under schedule' <> generated schedule'
    ]

contentSize :: Content -> Integer
contentSize = \case
  Bytes bytes -> toInteger (BS.length bytes)
  Pattern size -> toInteger size

-- | Both providers' listing and media reads, a thousand objects a page.
server :: Bucket -> Wai.Application
server bucket req respond = do
  let query name = join (lookup name (Wai.queryString req))
      textQuery = fmap TE.decodeUtf8 . query
      offset = maybe 0 (read . BC.unpack) (query "pageToken" <> query "key-marker")
      gcsList = "/storage/v1/b/nagare-backups/o"
  case (BS.stripPrefix (gcsList <> "/") (Wai.rawPathInfo req), BS.stripPrefix "/nagare-backups/" (Wai.rawPathInfo req)) of
    _ | Wai.rawPathInfo req == gcsList -> do
      entries <- listing bucket (fromMaybe "" (textQuery "prefix"))
      let rest = drop offset entries
          page = take 1000 rest
          more = not (null (drop 1000 rest))
          item (key, gen, size, at) = Aeson.object ["name" Aeson..= key, "bucket" Aeson..= ("nagare-backups" :: Text), "generation" Aeson..= gen, "size" Aeson..= show size, "updated" Aeson..= stamp at]
      respond (Wai.responseLBS status200 [("Content-Type", "application/json")] (Aeson.encode (Aeson.object (["items" Aeson..= map item page] <> ["nextPageToken" Aeson..= show (offset + 1000) | more]))))
    _ | Wai.rawPathInfo req == "/nagare-backups" -> do
      entries <- listing bucket (fromMaybe "" (textQuery "prefix"))
      let rest = drop offset entries
          page = take 1000 rest
          more = not (null (drop 1000 rest))
          version (key, v, size, at) = "<Version><Key>" <> key <> "</Key><VersionId>" <> v <> "</VersionId><IsLatest>true</IsLatest><LastModified>" <> stamp at <> "</LastModified><Size>" <> T.pack (show size) <> "</Size></Version>"
          markers = if more then "<NextKeyMarker>" <> T.pack (show (offset + 1000)) <> "</NextKeyMarker><NextVersionIdMarker>x</NextVersionIdMarker>" else ""
      respond (Wai.responseLBS status200 [] (LBS.fromStrict (TE.encodeUtf8 ("<ListVersionsResult><IsTruncated>" <> (if more then "true" else "false") <> "</IsTruncated>" <> markers <> T.concat (map version page) <> "</ListVersionsResult>"))))
    (Just encoded, _) -> media (TE.decodeUtf8 (urlDecodePath encoded))
    (_, Just key) -> media (TE.decodeUtf8 key)
    _ -> respond (Wai.responseLBS status404 [] "")
  where
    media key = do
      uploaded <- readIORef (bucket ^. #added)
      case Map.lookup key uploaded of
        Nothing -> respond (Wai.responseLBS status404 [] "")
        Just a -> respond . Wai.responseStream status200 [("x-amz-version-id", TE.encodeUtf8 (a ^. #version)), ("Content-Type", "application/octet-stream")] $ \write flush ->
          case a ^. #content of
            Bytes bytes -> write (byteString bytes) >> flush
            Pattern size -> forM_ (chunks size) (\chunk -> write (byteString chunk) >> flush)
    urlDecodePath = BC.pack . go . BC.unpack
      where
        go ('%' : a : b : rest) = toEnum (read ("0x" <> [a, b])) : go rest
        go (c : rest) = c : go rest
        go [] = []

-- | A large archive's bytes, a mebibyte at a time.
chunks :: Int -> [ByteString]
chunks size = [BS.replicate (min mib (size - offset)) (fromIntegral (offset `div` mib)) | offset <- [0, mib .. size - 1]]

sha256Of :: Content -> Text
sha256Of = \case
  Bytes bytes -> digest (hashUpdate hashInit bytes)
  Pattern size -> digest (foldl' hashUpdate hashInit (chunks size))
  where
    digest :: Hash.Context SHA256 -> Text
    digest = T.pack . show . (hashFinalize :: Hash.Context SHA256 -> Digest SHA256)

stamp :: UTCTime -> Text
stamp = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ"

-- * The schedules, as the intranet's accepted CronJobs sign them

ok :: (Show e) => Either e a -> a
ok = either (error . show) id

binding :: ContextBinding
binding = ContextBinding (ok (mkContextId "intranet")) (ok (mkName "project"))

backend :: StoreBackend
backend = MinioBackend (MinioRef "http://minio.nagare-system.svc.cluster.local:9000" "nagare-backups" "nagare-minio-credentials")

statefulIncarnation, claimIncarnation, secretIncarnation :: PhysicalIdentity
statefulIncarnation = ok (mkPhysicalIdentity "22222222-2222-2222-2222-222222222222")
claimIncarnation = ok (mkPhysicalIdentity "33333333-3333-3333-3333-333333333333")
secretIncarnation = ok (mkPhysicalIdentity "44444444-4444-4444-4444-444444444444")

signingKeyHex :: Text
signingKeyHex = T.replicate 64 "a"

runId :: Int -> Text
runId n = "11111111-1111-1111-1111-" <> T.justifyRight 12 '0' (T.pack (show n))

databaseName :: Int -> Text
databaseName i = "db" <> T.pack (show i)

cronNative :: Text -> ByteString
cronNative database = canonical (ok (Yaml.decodeEither' (renderInventoryDbBackupCronJob HourlyRecoveryPoint "personal" database Postgres "18" backend 7) :: Either Yaml.ParseException Aeson.Value))

schedules :: [BackupSchedule]
schedules = map scheduleFor [1 .. scheduleCount]

scheduleFor :: Int -> BackupSchedule
scheduleFor i =
  BackupSchedule
    { kind = DatabaseSchedule
    , label = "personal/" <> database
    , owner
    , schedule = ok (mkResourceId ("platform:database-" <> database <> "/" <> database <> "/cronjob"))
    , graded = True
    , unusable = []
    , keyPrefix = "databases/" <> database <> "/"
    , objectPrefix = "s3://nagare-backups/databases/" <> database <> "/"
    , expectations = [ok (scheduledReceiptExpectationFromCronJob backend "personal" database statefulIncarnation claimIncarnation (cronNative database))]
    , signing = SigningRef "personal" ("nagare-dbbackup-" <> database <> "-signing") (ok (mkResourceId ("platform:database-" <> database <> "/" <> database <> "/signing"))) secretIncarnation
    , source = ResourceRef owner Nothing (Just "personal") (Just statefulIncarnation)
    }
  where
    database = databaseName i
    owner = ok (mkScopeId Platform ("database-" <> database))

receiptFor :: BackupSchedule -> Text -> Text -> ByteString
receiptFor schedule' run' sha =
  LBS.toStrict (Aeson.encode (Aeson.object ["version" Aeson..= (5 :: Int), "payload" Aeson..= payload, "hmacSha256" Aeson..= signature]))
  where
    database = T.drop (T.length "personal/") (schedule' ^. #label)
    payload =
      Aeson.object
        [ "sha256" Aeson..= sha
        , "jobUid" Aeson..= run'
        , "object" Aeson..= (schedule' ^. #objectPrefix <> run' <> ".sql.gz")
        , "source" Aeson..= Aeson.object ["statefulSetUid" Aeson..= physicalIdentityText statefulIncarnation, "pvcUid" Aeson..= physicalIdentityText claimIncarnation]
        , "backup" Aeson..= Aeson.Object (metadataOf (cronNative database))
        , "recoveryPoint" Aeson..= ("2026-11-17T00:00:00Z" :: Text)
        ]
    key = BS.pack (hexBytes (T.unpack signingKeyHex))
    signature = T.pack (show (hmacGetDigest (hmac key (canonical payload) :: HMAC SHA256)))
    hexBytes (high : low : rest) = fromIntegral (hexDigit high * 16 + hexDigit low) : hexBytes rest
    hexBytes _ = []
    hexDigit c = if c >= 'a' then fromEnum c - fromEnum 'a' + 10 else fromEnum c - fromEnum '0'

canonical :: Aeson.Value -> ByteString
canonical = either (error . T.unpack) id . canonicalValue

-- | The receipt metadata an accepted CronJob signs into its runs.
metadataOf :: ByteString -> KeyMap.KeyMap Aeson.Value
metadataOf native = case Aeson.decodeStrict native of
  Just value
    | Just (Aeson.Array containers) <- path ["spec", "jobTemplate", "spec", "template", "spec", "containers"] value
    , [text] <-
        [ text
        | container <- V.toList containers
        , path ["name"] container == Just (Aeson.String "upload")
        , Just (Aeson.Array env) <- [path ["env"] container]
        , entry <- V.toList env
        , path ["name"] entry == Just (Aeson.String "BACKUP_RECEIPT_METADATA")
        , Just (Aeson.String text) <- [path ["value"] entry]
        ]
    , Just (Aeson.Object fields) <- Aeson.decodeStrict (TE.encodeUtf8 text) ->
        fields
  _ -> error "the rendered CronJob has no receipt metadata"
  where
    path [] current = Just current
    path (k : rest) (Aeson.Object o) = KeyMap.lookup (Key.fromText k) o >>= path rest
    path _ _ = Nothing
