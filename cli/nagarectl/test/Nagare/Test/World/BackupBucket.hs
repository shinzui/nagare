{-# LANGUAGE OverloadedStrings #-}

-- | A backup bucket, its signing Secrets and the lifecycle store, in memory:
-- signed runs of each kind of schedule, uploaded, damaged and counted as the
-- collector reads them.
module Nagare.Test.World.BackupBucket
  ( Landing (..)
  , World (..)
  , RunSpec (..)
  , Variant (..)
  , newWorld
  , newWorldWith
  , newWorldFor
  , restart
  , armFault
  , ops
  , putObjectAt
  , deleteObject
  , advance
  , resetCounters
  , counters
  , activate
  , collect'
  , collect
  , collectWith
  , publishedEvents
  , completionArchive
  , failuresOf
  , freshnessOf
  , completionRun
  , validRun
  , chainOf
  , uploadRun
  , uploadArchiveOnly
  , uploadReceiptFor
  , uploadReceiptOnly
  , runBytes
  , receiptBytes
  , canonical
  , archiveKey
  , receiptKey
  , archiveAddress
  , receiptAddress
  , run1
  , run2
  , run3
  , run4
  , run5
  , run6
  , run7
  , run8
  , runNumbered
  , baseTime
  , minutes
  , ok
  , ownerScope
  , statefulIncarnation
  , claimIncarnation
  , otherUid
  , signingKeyHex
  , currentExpectation
  , olderExpectation
  , metadataOf
  , olderMetadata
  , variantArchiveKey
  , postgresVariant
  , redisVariant
  , clickhouseVariant
  , appDatabaseVariant
  , appDatabaseNative
  , engineVariant
  , scheduleFor
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.IORef
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), addUTCTime, fromGregorian)
import Data.Vector qualified as V
import Data.Yaml qualified as Yaml
import InventoryObjectOpsSpec (fakeObjectOps)
import InventoryTransactionSpec (fixtureBinding)
import Nagare.Database.AppDatabase.Backup (AppDatabaseBackup (..), appDatabaseBackupKeyPrefix, renderInventoryAppDatabaseBackupCronJob)
import Nagare.Database.Backup (renderInventoryDbBackupCronJob)
import Nagare.Dsl.Database (Engine (..))
import Nagare.Dsl.Prelude
import Nagare.Events.Backup
import Nagare.Events.BackupCollector
import Nagare.Events.Materialize
import Nagare.Events.Read
import Nagare.Events.Source
import Nagare.Events.Store
import Nagare.Inventory.Backup (ScheduledReceiptExpectation (..), scheduledReceiptExpectationFromCronJob)
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Inventory.BackupReceipt (scheduledAppDatabaseReceiptExpectationFromCronJob)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.ScheduledStore (ObjectDigest (..), StoredObject (..), VersionedObject (..), VersionedReader (..))
import Nagare.Inventory.Store (InventoryStore, initializeStore, newObjectStore)
import Nagare.Inventory.Store.ObjectOps
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)
import Nagare.Test.DataFixtures (localMinioBackend)
import Test.Tasty.HUnit

-- * The world

data Landing = NotLanded | LandedLost

data World = World
  { bucket :: !(IORef (Map Text [(Text, ByteString, UTCTime)]))
  , versions :: !(IORef Int)
  , lists :: !(IORef Int)
  , downloaded :: !(IORef Int)
  , listFault :: !(IORef Bool)
  , secretUid :: !(IORef PhysicalIdentity)
  , now :: !(IORef UTCTime)
  , feedOps :: !ObjectOps
  , fault :: !(IORef (Maybe (Text, Landing, Int)))
  , feed :: !FeedStore
  , inventory :: !InventoryStore
  , schedules :: ![BackupSchedule]
  , variant :: !Variant
  , sizes :: !(IORef (Map Text Integer))
  -- ^ Listed sizes that differ from the stored bytes, by key.
  , readsOf :: !(IORef (Map (Text, Text) Int))
  -- ^ Exact reads, by key and version.
  , unreadable :: !(IORef (Text -> Bool))
  -- ^ Keys whose reads fail.
  , hidden :: !(IORef Bool)
  -- ^ Whether the collector's pages, but not its state, are missing.
  , statePuts :: !(IORef Int)
  }
  deriving stock (Generic)

newWorld :: IO World
newWorld = newWorldFor postgresVariant

newWorldWith :: [ScheduledReceiptExpectation] -> IO World
newWorldWith expectations = newWorldFor (postgresVariant & #expectations .~ expectations)

newWorldFor :: Variant -> IO World
newWorldFor variant' = do
  bucket' <- newIORef Map.empty
  versions' <- newIORef 0
  lists' <- newIORef 0
  downloaded' <- newIORef 0
  listFault' <- newIORef False
  secret' <- newIORef secretIncarnation
  now' <- newIORef (minutes 10)
  fault' <- newIORef Nothing
  base <- fakeObjectOps
  hidden' <- newIORef False
  puts' <- newIORef 0
  let ops = countingState puts' (hidingPages hidden' (faulted fault' base))
  feed' <- newFeedStore ops
  inventoryOps <- fakeObjectOps
  inventory' <- newObjectStore inventoryOps fixtureBinding "client-a" Nothing >>= either (assertFailure . show) pure
  _ <- initializeStore inventory' fixtureBinding "client-a" >>= either (assertFailure . show) pure
  _ <- enableFeed feed' fixtureBinding "epoch-1" initialCheckpoint >>= either (assertFailure . show) pure
  sizes' <- newIORef Map.empty
  reads' <- newIORef Map.empty
  unreadable' <- newIORef (const False)
  pure (World bucket' versions' lists' downloaded' listFault' secret' now' ops fault' feed' inventory' [scheduleFor variant'] variant' sizes' reads' unreadable' hidden' puts')

-- | The same stores, read by a new process: no in-memory state survives.
restart :: World -> IO World
restart world = do
  feed' <- newFeedStore (world ^. #feedOps)
  pure (world & #feed .~ feed')

-- | The next @count@ puts of one name fail.
faulted :: IORef (Maybe (Text, Landing, Int)) -> ObjectOps -> ObjectOps
faulted armed base =
  base
    { putObject = \condition name@(ObjectName key) bytes -> do
        fire <- readIORef armed
        case fire of
          Just (target, landing, count) | target == key -> do
            writeIORef armed (if count > 1 then Just (target, landing, count - 1) else Nothing)
            case landing of
              NotLanded -> pure (PutUnknown "injected failure")
              LandedLost -> putObject base condition name bytes >> pure (PutUnknown "injected lost acknowledgement")
          _ -> putObject base condition name bytes
    }

isStateObject :: ObjectName -> Bool
isStateObject (ObjectName key) = "receipts/state/" `T.isPrefixOf` key

hidingPages :: IORef Bool -> ObjectOps -> ObjectOps
hidingPages hidden' base =
  base
    { getImmutableObject = \name -> do
        found <- getImmutableObject base name
        hide <- readIORef hidden'
        pure $ case found of
          ImmutableFound bytes | hide && isStateObject name && not ("activatedAt" `BS.isInfixOf` bytes) -> ImmutableMissing
          _ -> found
    }

countingState :: IORef Int -> ObjectOps -> ObjectOps
countingState puts' base =
  base
    { putObject = \condition name bytes -> do
        when (isStateObject name) (modifyIORef' puts' (+ 1))
        putObject base condition name bytes
    }

armFault :: World -> Text -> Landing -> Int -> IO ()
armFault world key landing count = writeIORef (world ^. #fault) (Just (key, landing, count))

ops :: World -> CollectorOps
ops world =
  CollectorOps
    { objects = VersionedReader (listLive world) (readAt world) (digestAt world)
    , bucketAddress = "s3://nagare-backups/"
    , signingKey = \_ -> Right . (,) signingKeyHex <$> readIORef (world ^. #secretUid)
    , clock = readIORef (world ^. #now)
    }

listLive :: World -> Text -> IO (Either Text [VersionedObject])
listLive world prefix = do
  fire <- readIORef (world ^. #listFault)
  if fire
    then pure (Left "injected listing failure")
    else do
      objects' <- readIORef (world ^. #bucket)
      sizes' <- readIORef (world ^. #sizes)
      let live = [VersionedObject key version (Map.findWithDefault (toInteger (BS.length bytes)) key sizes') modified | (key, entries) <- Map.toAscList objects', prefix `T.isPrefixOf` key, (version, bytes, modified) : _ <- [reverse entries]]
      -- One request per page of 1000, as the providers page.
      modifyIORef' (world ^. #lists) (+ max 1 ((length live + 999) `div` 1000))
      pure (Right live)

-- | Only receipts fit on this worker's scratch volume.
readAt :: World -> Text -> Text -> FilePath -> IO (Either Text StoredObject)
readAt world key version path
  | ".receipt.json" `T.isSuffixOf` key = exactBytes world key version >>= traverse (\bytes -> StoredObject version (toInteger (BS.length bytes)) <$ BS.writeFile path bytes)
  | otherwise = pure (Left "an archive does not fit the scratch volume")

digestAt :: World -> Text -> Text -> IO (Either Text ObjectDigest)
digestAt world key version = fmap digested <$> exactBytes world key version
  where
    digested bytes = ObjectDigest (StoredObject version (toInteger (BS.length bytes))) (T.pack (show (hash bytes :: Digest SHA256)))

exactBytes :: World -> Text -> Text -> IO (Either Text ByteString)
exactBytes world key version = do
  objects' <- readIORef (world ^. #bucket)
  atomicModifyIORef' (world ^. #readsOf) (\seen -> (Map.insertWith (+) (key, version) 1 seen, ()))
  refused <- ($ key) <$> readIORef (world ^. #unreadable)
  case [bytes | (v, bytes, _) <- Map.findWithDefault [] key objects', v == version] of
    _ | refused -> pure (Left "injected read failure")
    [bytes] -> Right bytes <$ atomicModifyIORef' (world ^. #downloaded) (\n -> (n + BS.length bytes, ()))
    _ -> pure (Left "no such object version")

putObjectAt :: World -> Text -> ByteString -> UTCTime -> IO ()
putObjectAt world key bytes modified = do
  n <- atomicModifyIORef' (world ^. #versions) (\v -> (v + 1, v + 1))
  modifyIORef' (world ^. #bucket) (Map.insertWith (flip (<>)) key [("v" <> T.pack (show n), bytes, modified)])

deleteObject :: World -> Text -> IO ()
deleteObject world key = modifyIORef' (world ^. #bucket) (Map.delete key)

advance :: World -> Integer -> IO ()
advance world seconds = modifyIORef' (world ^. #now) (addUTCTime (fromIntegral seconds))

resetCounters :: World -> IO ()
resetCounters world = writeIORef (world ^. #lists) 0 >> writeIORef (world ^. #downloaded) 0

counters :: World -> IO (Int, Int)
counters world = (,) <$> readIORef (world ^. #lists) <*> readIORef (world ^. #downloaded)

activate :: World -> IO ()
activate world = void (activateCollection (world ^. #feed) fixtureBinding (ops world) (world ^. #schedules) >>= either (assertFailure . show) pure)

collect' :: World -> IO (Either CollectError CollectOutcome)
collect' world = collectOnce (world ^. #feed) fixtureBinding (ops world) defaultCollectBudget (world ^. #schedules)

collect :: World -> IO CollectOutcome
collect world = collectWith world defaultCollectBudget

collectWith :: World -> CollectBudget -> IO CollectOutcome
collectWith world budget = collectOnce (world ^. #feed) fixtureBinding (ops world) budget (world ^. #schedules) >>= either (assertFailure . show) pure

-- | Materialize, then every event in the feed.
publishedEvents :: World -> IO [EventPayload]
publishedEvents world = do
  _ <- materializeOnce (world ^. #inventory) (world ^. #feed) fixtureBinding defaultBudget (pure "2026-11-17T01:00:00Z") >>= either (assertFailure . show) pure
  page <- readPage (world ^. #feed) fixtureBinding readRequest >>= either (assertFailure . show) pure
  pure [entry ^. #envelope . #payload | entry <- page ^. #entries]

completionArchive :: EventPayload -> Maybe StoredVersion
completionArchive = \case
  BackupCompletedPayload completion -> Just (completion ^. #archive)
  _ -> Nothing

failuresOf :: [EventPayload] -> [(Text, BackupFailureReason)]
failuresOf payloads = [(failure ^. #run, failure ^. #reason) | BackupFailedPayload failure <- payloads]

freshnessOf :: [EventPayload] -> [FreshnessChange]
freshnessOf payloads = [change | FreshnessChangedPayload change <- payloads]

completionRun :: EventPayload -> Maybe Text
completionRun payload' = case payload' of
  BackupCompletedPayload completion -> Just (completion ^. #run)
  _ -> Nothing

-- * Runs

data RunSpec = RunSpec
  { signingHex :: !Text
  , stateful :: !PhysicalIdentity
  , pvc :: !PhysicalIdentity
  , archiveBytes :: !ByteString
  , signedArchive :: !ByteString
  , metadataEdit :: !(KeyMap.KeyMap Aeson.Value -> KeyMap.KeyMap Aeson.Value)
  , pointAt :: !Text
  -- ^ The signed recovery point.
  , chainAt :: !(Maybe Aeson.Value)
  -- ^ A version 6 receipt's chain link (EP-288); 'Nothing' signs version 5.
  }
  deriving stock (Generic)

validRun :: RunSpec
validRun = RunSpec signingKeyHex statefulIncarnation claimIncarnation "archive bytes" "archive bytes" id "2026-11-17T00:00:00Z" Nothing

-- | A chain link: the chain's full, the base and its receipt digest.
chainOf :: Text -> Maybe Text -> Maybe Text -> Aeson.Value
chainOf full base baseReceipt = Aeson.object ["full" Aeson..= full, "base" Aeson..= base, "baseReceipt" Aeson..= baseReceipt, "state" Aeson..= Aeson.Null]

uploadRun :: World -> Text -> UTCTime -> RunSpec -> IO ()
uploadRun world run' at spec = do
  let v = world ^. #variant
  putObjectAt world (variantArchiveKey v run') (spec ^. #archiveBytes) at
  putObjectAt world (variantArchiveKey v run' <> ".receipt.json") (receiptBytesFor v run' spec) (addUTCTime 1 at)

uploadArchiveOnly :: World -> Text -> UTCTime -> IO ()
uploadArchiveOnly world run' = putObjectAt world (variantArchiveKey (world ^. #variant) run') (validRun ^. #archiveBytes)

uploadReceiptFor :: World -> Text -> UTCTime -> IO ()
uploadReceiptFor world run' = putObjectAt world (variantArchiveKey (world ^. #variant) run' <> ".receipt.json") (receiptBytesFor (world ^. #variant) run' validRun)

uploadReceiptOnly :: World -> Text -> UTCTime -> IO ()
uploadReceiptOnly = uploadReceiptFor

runBytes :: Text -> Int
runBytes run' = BS.length (receiptBytes run' validRun) + BS.length (validRun ^. #archiveBytes)

receiptBytes :: Text -> RunSpec -> ByteString
receiptBytes = receiptBytesFor postgresVariant

receiptBytesFor :: Variant -> Text -> RunSpec -> ByteString
receiptBytesFor v run' spec =
  LBS.toStrict (Aeson.encode (Aeson.object ["version" Aeson..= (maybe 5 (const 6) (spec ^. #chainAt) :: Int), "payload" Aeson..= payload, "hmacSha256" Aeson..= signature]))
  where
    payload =
      Aeson.object $
        [ "sha256" Aeson..= digestText (contentDigest (spec ^. #signedArchive))
        , "jobUid" Aeson..= run'
        , "object" Aeson..= ("s3://nagare-backups/" <> variantArchiveKey v run')
        , "source" Aeson..= Aeson.object ["statefulSetUid" Aeson..= physicalIdentityText (spec ^. #stateful), "pvcUid" Aeson..= physicalIdentityText (spec ^. #pvc)]
        , "backup" Aeson..= Aeson.Object ((spec ^. #metadataEdit) (v ^. #metadata))
        , "recoveryPoint" Aeson..= (spec ^. #pointAt)
        ]
          <> ["chain" Aeson..= link | Just link <- [spec ^. #chainAt]]
    key = BS.pack (hexBytes (T.unpack (spec ^. #signingHex)))
    signature = T.pack (show (hmacGetDigest (hmac key (canonical payload) :: HMAC SHA256)))
    hexBytes (high : low : rest) = fromIntegral (hexDigit high * 16 + hexDigit low) : hexBytes rest
    hexBytes _ = []
    hexDigit c = if c >= 'a' then fromEnum c - fromEnum 'a' + 10 else fromEnum c - fromEnum '0'

canonical :: Aeson.Value -> ByteString
canonical = either (error . T.unpack) id . canonicalValue

archiveKey, receiptKey, archiveAddress, receiptAddress :: Text -> Text
archiveKey = variantArchiveKey postgresVariant
receiptKey run' = archiveKey run' <> ".receipt.json"
archiveAddress run' = "s3://nagare-backups/" <> archiveKey run'
receiptAddress run' = "s3://nagare-backups/" <> receiptKey run'

run1, run2, run3, run4, run5, run6, run7, run8 :: Text
run1 = runNumbered 10001
run2 = runNumbered 10002
run3 = runNumbered 10003
run4 = runNumbered 10004
run5 = runNumbered 10005
run6 = runNumbered 10006
run7 = runNumbered 10007
run8 = runNumbered 10008

-- | A Kubernetes UID shape, distinct per number.
runNumbered :: Int -> Text
runNumbered n = "11111111-1111-1111-1111-" <> T.justifyRight 12 '0' (T.pack (show n))

baseTime :: UTCTime
baseTime = UTCTime (fromGregorian 2026 11 17) 0

minutes :: Integer -> UTCTime
minutes n = addUTCTime (fromIntegral (n * 60)) baseTime

-- * The accepted schedule

ok :: Either Text a -> a
ok = either (error . T.unpack) id

ownerScope :: ScopeId
ownerScope = ok (mkScopeId Platform "database-mydb")

statefulIncarnation, claimIncarnation, secretIncarnation, otherUid :: PhysicalIdentity
statefulIncarnation = ok (mkPhysicalIdentity "22222222-2222-2222-2222-222222222222")
claimIncarnation = ok (mkPhysicalIdentity "33333333-3333-3333-3333-333333333333")
secretIncarnation = ok (mkPhysicalIdentity "44444444-4444-4444-4444-444444444444")
otherUid = ok (mkPhysicalIdentity "55555555-5555-5555-5555-555555555555")

signingKeyHex :: Text
signingKeyHex = T.replicate 64 "a"

cronNative :: Int -> ByteString
cronNative keep = canonical (either (error . show) id (Yaml.decodeEither' (renderInventoryDbBackupCronJob HourlyRecoveryPoint "personal" "mydb" Postgres "18" localMinioBackend keep) :: Either Yaml.ParseException Aeson.Value))

expectationFor :: Int -> ScheduledReceiptExpectation
expectationFor keep = ok (scheduledReceiptExpectationFromCronJob localMinioBackend "personal" "mydb" statefulIncarnation claimIncarnation (cronNative keep))

currentExpectation, olderExpectation :: ScheduledReceiptExpectation
currentExpectation = expectationFor 7
olderExpectation = expectationFor 5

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

cronMetadata, olderMetadata :: KeyMap.KeyMap Aeson.Value
cronMetadata = metadataOf (cronNative 7)
olderMetadata = metadataOf (cronNative 5)

-- | One accepted schedule's shape: its key space, archive format, the
-- metadata its accepted CronJob signs into runs, and its expectations.
data Variant = Variant
  { kind :: !ScheduleKind
  , label :: !Text
  , keyPrefix :: !Text
  , format :: !Text
  , metadata :: !(KeyMap.KeyMap Aeson.Value)
  , expectations :: ![ScheduledReceiptExpectation]
  }
  deriving stock (Generic)

variantArchiveKey :: Variant -> Text -> Text
variantArchiveKey v run' = v ^. #keyPrefix <> run' <> "." <> v ^. #format

postgresVariant, redisVariant, clickhouseVariant, appDatabaseVariant :: Variant
postgresVariant = Variant DatabaseSchedule "personal/mydb" "databases/mydb/" "sql.gz" cronMetadata [currentExpectation]
redisVariant = engineVariant "cache" Redis "8" "rdb.gz"
clickhouseVariant = engineVariant "events" ClickHouse "25" "zip.gz"
appDatabaseVariant =
  Variant AppDatabaseSchedule "personal/notes" (appDatabaseBackupKeyPrefix "personal" "notes") "dump.gz" (metadataOf native) [ok (scheduledAppDatabaseReceiptExpectationFromCronJob localMinioBackend "personal" "notes" statefulIncarnation claimIncarnation native)]
  where
    native = appDatabaseNative HourlyRecoveryPoint backup 7
    backup = AppDatabaseBackup "personal" "notes" "pg" Postgres "postgres:18" ["notes"] (T.replicate 64 "e") Nothing

appDatabaseNative :: RecoveryPointObjective -> AppDatabaseBackup -> Int -> ByteString
appDatabaseNative objective backup keep = canonical (either (error . show) id (Yaml.decodeEither' (renderInventoryAppDatabaseBackupCronJob objective backup localMinioBackend keep) :: Either Yaml.ParseException Aeson.Value))

engineVariant :: Text -> Engine -> Text -> Text -> Variant
engineVariant database engine version format' =
  Variant DatabaseSchedule ("personal/" <> database) ("databases/" <> database <> "/") format' (metadataOf native) [ok (scheduledReceiptExpectationFromCronJob localMinioBackend "personal" database statefulIncarnation claimIncarnation native)]
  where
    native = canonical (either (error . show) id (Yaml.decodeEither' (renderInventoryDbBackupCronJob HourlyRecoveryPoint "personal" database engine version localMinioBackend 7) :: Either Yaml.ParseException Aeson.Value))

scheduleFor :: Variant -> BackupSchedule
scheduleFor v =
  BackupSchedule
    { kind = v ^. #kind
    , label = v ^. #label
    , owner = ownerScope
    , schedule = ok (mkResourceId "platform:database-mydb/mydb/cronjob")
    , keyPrefix = v ^. #keyPrefix
    , objectPrefix = "s3://nagare-backups/" <> v ^. #keyPrefix
    , expectations = v ^. #expectations
    , signing = SigningRef "personal" "nagare-dbbackup-mydb-signing" (ok (mkResourceId "platform:database-mydb/mydb/signing")) secretIncarnation
    , source = ResourceRef ownerScope Nothing (Just "personal") (Just statefulIncarnation)
    , graded = True
    , unusable = []
    }
