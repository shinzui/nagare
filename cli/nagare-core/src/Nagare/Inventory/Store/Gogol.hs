{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedRecordDot #-}

-- | GCS transport using a command-local SDK environment. The caller supplies
-- credentials explicitly after checking context and bucket ownership; quota
-- attribution is not an ownership check. No ambient credential discovery occurs.
-- SDK source: mori://brendanhay/gogol/repos/gogol
module Nagare.Inventory.Store.Gogol
  ( StorageCredentials
  , StorageEnv
  , newGogolObjectOps
  , gogolObjectOpsWithEnv
  , newGogolObjectOpsWithToken
  , validateGogolLocation
  , gogolLocation
  , inventoryManagerSettings
  , GogolDiscoveryOps (..)
  , newGogolDiscoveryWithToken
  , quotaProjectFor
  , gogolVersionedReader
  , mediaStallLimit
  , newGogolVersionedReaderWithToken
  )
where

import Conduit (ConduitT, await, runConduit, (.|))
import Conduit qualified
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently, race)
import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Exception (Handler (..), IOException, catches)
import Control.Monad (foldM)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (encode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Char (isAsciiLower, isControl, isDigit)
import Data.Conduit (sealConduitT, ($$++))
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Gogol qualified as G
import Gogol.Auth qualified as Auth
import Gogol.Env qualified as Env
import Gogol.Storage qualified as S
import Gogol.Storage.Buckets.Get qualified as BucketGet
import Gogol.Storage.Objects.Get qualified as Get
import Gogol.Storage.Objects.Insert qualified as Insert
import Gogol.Storage.Objects.List qualified as List
import Nagare.Dsl.Prelude
import Nagare.Inventory.ScheduledStore (StoredObject (..), VersionedObject (..), VersionedReader (..), digestFold)
import Nagare.Inventory.Store.Counters (ObjectClass (..), WireRequest (..), objectClass, traceWire)
import Nagare.Inventory.Store.ObjectOps
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (statusCode, urlEncode)
import Streamly.Data.Stream (Stream)
import Streamly.Data.Stream qualified as Stream
import System.Directory (getFileSize)
import System.IO (hClose)
import System.IO.Temp (withSystemTempFile)
import System.Timeout (timeout)

type StorageEnv = G.Env '[S.Devstorage'ReadWrite]

type StorageCredentials = Auth.Credentials '[S.Devstorage'ReadWrite]

-- | Negative proofs use exact global bucket metadata and a one-member prefix
-- query. Neither operation creates objects or enumerates the history archive.
data GogolDiscoveryOps = GogolDiscoveryOps
  { discoveryBucket :: !(IO (Either Text (Maybe ByteString)))
  , discoveryPrefixEmpty :: !(IO (Either Text Bool))
  , discoveryObjects :: !ObjectOps
  }

data Failure = Failure !(Maybe Int)

-- SDK exceptions can carry bearer tokens in requests and private response bytes.
-- Keep only the HTTP status, and never catch cancellation as an ordinary failure.
attempt :: IO a -> IO (Either Failure a)
attempt = attemptWithin (timeout 20000000)

-- | 'attempt' under another bound, which answers 'Nothing' when it is passed.
attemptWithin :: (IO (Either Failure a) -> IO (Maybe (Either Failure a))) -> IO a -> IO (Either Failure a)
attemptWithin bound action = do
  bounded <-
    bound $
      (Right <$> action)
        `catches` [ Handler $ \(err :: G.Error) ->
                      pure
                        ( Left
                            ( Failure
                                ( case err of
                                    G.ServiceError value -> Just (statusCode (G._serviceStatus value))
                                    _ -> Nothing
                                )
                            )
                        )
                  , Handler $ \(_ :: HTTP.HttpException) -> pure (Left (Failure Nothing))
                  , Handler $ \(_ :: IOException) -> pure (Left (Failure Nothing))
                  , Handler $ \(_ :: Auth.AuthError) -> pure (Left (Failure Nothing))
                  ]
  pure (fromMaybe (Left (Failure Nothing)) bounded)

-- | Apply to the manager used by the supplied environment as well as auth
-- refresh. Conditional uploads are never implicitly retried. Media stays raw;
-- the token response is decoded, since Google gzips it (F129).
inventoryManagerSettings :: HTTP.ManagerSettings
inventoryManagerSettings =
  tlsManagerSettings
    { HTTP.managerRetryableException = const False
    , HTTP.managerModifyRequest = \request ->
        pure
          request
            { HTTP.redirectCount = 0
            , HTTP.responseTimeout = HTTP.responseTimeoutMicro 20000000
            , HTTP.decompress = if HTTP.path request == "/oauth2/v4/token" then HTTP.decompress request else const False
            }
    }

-- | The project a request bills its quota to (@userProject@). A user's
-- credentials need the context's project; that costs
-- @serviceusage.services.use@ on it. A service account of the context's own
-- project (a delegated deployer, EP-248 D6) is billed there already and holds
-- no project-level role, so its requests name none.
quotaProjectFor :: Text -> Text -> Maybe Text
quotaProjectFor project account
  | ("@" <> project <> ".iam.gserviceaccount.com") `T.isSuffixOf` account = Nothing
  | otherwise = Just project

newGogolObjectOps :: StorageCredentials -> Text -> Text -> IO (Either Text ObjectOps)
newGogolObjectOps credentials project url = case location project url of
  Left reason -> pure (Left reason)
  Right _ -> do
    initialized <- attempt $ do
      manager <- HTTP.newManager inventoryManagerSettings
      G.newEnvWith credentials (\_ _ -> pure ()) manager
    pure $ case initialized of
      Left _ -> Left "inventory GCS credentials could not be initialized"
      Right env -> gogolObjectOpsWithEnv env project (Just project) url

-- | Injection boundary for explicit credential lifecycle and local HTTP tests.
-- The environment must use 'inventoryManagerSettings'; production construction
-- uses 'newGogolObjectOps'. Retain this environment for the whole command.
-- The third argument is the billing project ('quotaProjectFor').
gogolObjectOpsWithEnv :: StorageEnv -> Text -> Maybe Text -> Text -> Either Text ObjectOps
gogolObjectOpsWithEnv supplied = objectOpsWithEnvironment (pure supplied)

-- | The manager and token source live for the command. Gogol's opaque auth store
-- lacks a callback credential constructor. Load each bounded request's token via
-- a private, immediately removed temporary file, avoiding a persistent token file
-- or background refresh thread. Its SDK token lifetime (60s) exceeds the whole
-- request budget (20s); the external source owns real expiry and refresh.
newGogolObjectOpsWithToken :: IO Text -> (StorageEnv -> StorageEnv) -> Text -> Maybe Text -> Text -> IO (Either Text ObjectOps)
newGogolObjectOpsWithToken token configureEnv project quota url = case location project url of
  Left reason -> pure (Left reason)
  Right _ -> do
    environment <- tokenEnvironment token configureEnv
    pure (objectOpsWithEnvironment environment project quota url)

tokenEnvironment :: IO Text -> (StorageEnv -> StorageEnv) -> IO (IO StorageEnv)
tokenEnvironment token configureEnv = do
  manager <- HTTP.newManager inventoryManagerSettings
  pure $ do
    access <- token
    withSystemTempFile "nagare-gcs-token" $ \path handle -> do
      BS.hPut handle (TE.encodeUtf8 access)
      hClose handle
      configureEnv <$> (G.newEnvWith (Auth.FromTokenFile path) (\_ _ -> pure ()) manager :: IO StorageEnv)

newGogolDiscoveryWithToken :: IO Text -> (StorageEnv -> StorageEnv) -> Text -> Maybe Text -> Text -> IO (Either Text GogolDiscoveryOps)
newGogolDiscoveryWithToken token configureEnv project quota url = case location project url of
  Left reason -> pure (Left reason)
  Right (bucket, root) -> do
    environment <- tokenEnvironment token configureEnv
    let sdk :: (StorageEnv -> IO a) -> IO (Either Failure a)
        sdk action = attempt (environment >>= action . Env.configure (G.serviceTimeout ?~ 20))
        probe = do
          result <- traced MetadataRequest BucketObjects (const Nothing) . sdk $ \env ->
            G.runResourceT $
              G.send
                env
                ((S.newStorageBucketsGet bucket) {BucketGet.userProject = quota})
          pure $ case result of
            Right value
              | value.name == Just bucket
              , Just number <- value.projectNumber
              , number > 0 ->
                  Right (Just (LBS.toStrict (encode value)))
            Right _ -> Left "bucket metadata has no valid name or owning project number"
            Left (Failure (Just 404)) -> Right Nothing
            Left _ -> Left "bucket metadata is unavailable; absence is not proved"
        empty = do
          result <- traced ListingRequest OtherObjects (const Nothing) . sdk $ \env ->
            G.runResourceT $
              G.send
                env
                ( (S.newStorageObjectsList bucket)
                    { List.prefix = Just (root <> "/")
                    , List.maxResults = 1
                    , List.userProject = quota
                    }
                )
          pure $ case result of
            Right response | not (null (fromMaybe [] response.items)) -> Right False
            Right response | isNothing response.nextPageToken -> Right True
            _ -> Left "inventory prefix emptiness could not be proved in one bounded page"
    pure (GogolDiscoveryOps probe empty <$> objectOpsWithEnvironmentPolicy True environment project quota url)

objectOpsWithEnvironment :: IO StorageEnv -> Text -> Maybe Text -> Text -> Either Text ObjectOps
objectOpsWithEnvironment = objectOpsWithEnvironmentPolicy False

objectOpsWithEnvironmentPolicy :: Bool -> IO StorageEnv -> Text -> Maybe Text -> Text -> Either Text ObjectOps
objectOpsWithEnvironmentPolicy boundedAbsence environment project quota url = do
  (bucket, root) <- location project url
  let sdk :: (StorageEnv -> IO a) -> IO (Either Failure a)
      sdk action = attempt (environment >>= action . Env.configure (G.serviceTimeout ?~ 20))
      full (ObjectName key) = root <> "/" <> key
      -- EP-221: every request is one wire attempt, attributed by object class.
      wire :: WireRequest -> ObjectName -> (a -> Maybe Int) -> (StorageEnv -> IO a) -> IO (Either Failure a)
      wire kind (ObjectName key) size = traced kind (objectClass key) size . sdk
      request name =
        (S.newStorageObjectsGet bucket (encodePart (full name)))
          { Get.userProject = quota
          }
      metadata name object = do
        unless
          (object.name == Just (full name) && object.bucket == Just bucket)
          (Left "inventory object metadata has a foreign identity")
        gen <- maybe (Left "inventory object generation is missing") Right object.generation
        unless (gen > 0) (Left "inventory object generation is invalid")
        size <- maybe (Left "inventory object size is missing") Right object.size
        pure (gen, size)
      download name object = case metadata name object of
        Left reason -> pure (Left reason)
        Right (gen, size) -> do
          result <- wire MediaRequest name bodySize $ \env -> G.runResourceT $ G.download env ((request name) {Get.generation = Just gen}) >>= G.sinkLBS
          pure $ case result of
            Right bytes | toInteger (LBS.length bytes) == toInteger size -> Right (Generation (toInteger gen), LBS.toStrict bytes)
            _ -> Left "inventory object generation could not be downloaded completely"
      -- Consume every continuation page before proving absence or returning a
      -- journal batch. Reject repeated tokens, duplicate keys and foreign data.
      listing requested = pages Set.empty Map.empty Nothing
        where
          prefix = full requested
          pages tokens found token = do
            result <-
              wire ListingRequest requested (const Nothing) $ \env ->
                G.runResourceT $
                  G.send
                    env
                    ((S.newStorageObjectsList bucket) {List.prefix = Just prefix, List.pageToken = token, List.userProject = quota})
            case result of
              Left _ -> pure (Left "inventory object listing failed")
              Right response -> case foldM (add prefix) found (fromMaybe [] response.items) of
                Left reason -> pure (Left reason)
                Right accumulated -> case response.nextPageToken of
                  Nothing -> pure (Right accumulated)
                  Just next
                    | T.null next || Set.member next tokens || Set.size tokens >= 10000 ->
                        pure (Left "inventory object listing has an invalid continuation")
                  Just next -> pages (Set.insert next tokens) accumulated (Just next)
          add prefix found object = do
            name <- maybe (Left "inventory object listing omitted a name") Right object.name
            unless (prefix `T.isPrefixOf` name) (Left "inventory object listing escaped its requested prefix")
            relative <- maybe (Left "inventory object listing escaped its private prefix") Right (T.stripPrefix (root <> "/") name)
            let key = ObjectName relative
            validateKey False key
            _ <- metadata key object
            when (Map.member key found) (Left "inventory object listing repeated a name")
            pure (Map.insert key object found)
      get name = case validateKey False name of
        Left reason -> pure (GetUnknown reason)
        Right () -> do
          result <- wire MetadataRequest name (const Nothing) $ \env -> G.runResourceT $ G.send env (request name)
          case result of
            Right object -> either GetUnknown (uncurry ObjectFound) <$> download name object
            Left (Failure (Just 404)) -> do
              if boundedAbsence
                then do
                  listed <- wire ListingRequest name (const Nothing) $ \env ->
                    G.runResourceT $
                      G.send
                        env
                        ( (S.newStorageObjectsList bucket)
                            { List.prefix = Just (full name)
                            , List.maxResults = 1
                            , List.userProject = quota
                            }
                        )
                  pure $ case listed of
                    Right page | null (fromMaybe [] page.items), isNothing page.nextPageToken -> ObjectAbsent
                    _ -> GetUnknown "inventory object absence could not be confirmed in one bounded page"
                else do
                  listed <- listing name
                  pure $ case listed of
                    Right objects | Map.notMember name objects -> ObjectAbsent
                    _ -> GetUnknown "inventory object absence could not be confirmed"
            Left _ -> pure (GetUnknown "inventory object metadata could not be read")
      -- A content-addressed member needs no generation pin: the store checks its
      -- bytes against the digest in its name. One media request, and the
      -- provider's 404 answers absence without a listing (EP-213).
      immutable name = case validateKey False name of
        Left reason -> pure (ImmutableUnknown reason)
        Right () -> do
          result <- wire MediaRequest name bodySize $ \env -> G.runResourceT $ G.download env (request name) >>= G.sinkLBS
          pure $ case result of
            Right bytes -> ImmutableFound (LBS.toStrict bytes)
            Left (Failure (Just 404)) -> ImmutableMissing
            Left _ -> ImmutableUnknown "inventory immutable object could not be downloaded"
      put condition name bytes = case (validateKey False name, conditionNumber condition) of
        (Left reason, _) -> pure (PutNoEffect reason)
        (_, Left reason) -> pure (PutNoEffect reason)
        (Right (), Right expected) -> do
          result <-
            wire UploadRequest name (const Nothing) $ \env ->
              G.runResourceT $
                G.upload
                  env
                  ( (S.newStorageObjectsInsert bucket S.newObject)
                      { Insert.name = Just (full name)
                      , Insert.ifGenerationMatch = Just expected
                      , Insert.userProject = quota
                      }
                  )
                  (G.GBody "application/octet-stream" (HTTP.RequestBodyBS bytes))
          case result of
            -- A definite CAS refusal must not be reclassified as success merely
            -- because a different writer put identical bytes at a new generation.
            Left (Failure (Just 412)) | IfGenerationMatches _ <- condition -> pure PutPreconditionFailed
            Right object
              | Right (gen, size) <- metadata name object
              , toInteger size == toInteger (BS.length bytes) ->
                  pure (PutWritten (Generation (toInteger gen)))
            _ -> classifyPutReadback condition bytes <$> get name
      batch name@(ObjectName prefix) = case validateKey False name of
        Left reason -> pure (Left reason)
        Right () -> do
          listed <- listing (ObjectName (prefix <> "/"))
          case listed of
            Left reason -> pure (Left reason)
            Right objects -> workers (Map.toAscList objects)
          where
            -- Eight persistent workers keep the network bound without a batch
            -- barrier: one slow response must not idle the other seven workers.
            -- Listing metadata already supplies the generation: no per-entry
            -- describe, subprocess, or mutable-head rediscovery is needed.
            workers entries = do
              pending <- newMVar entries
              let next = modifyMVar pending $ \case
                    [] -> pure ([], Nothing)
                    entry : rest -> pure (rest, Just entry)
                  worker values =
                    next >>= \case
                      Nothing -> pure (Right values)
                      Just (key, object) ->
                        download key object >>= \case
                          Right (_, bytes) -> worker ((key, bytes) : values)
                          Left reason -> do
                            -- Stop scheduling on failure; never return a partial
                            -- prefix as a successful journal download.
                            modifyMVar pending (const (pure ([], ())))
                            pure (Left reason)
              fetched <- mapConcurrently (const (worker [])) (replicate (min 8 (length entries)) ())
              pure (Map.fromList . concat <$> sequence fetched)
  pure
    ObjectOps
      { getObject = get
      , getImmutableObject = immutable
      , putObject = put
      , getObjects = batch
      , listObjects = \key -> case validateKey True key of
          Left reason -> pure (Left reason)
          Right () -> fmap Map.keys <$> listing key
      , pauseBeforeRetry = threadDelay
      }

conditionNumber :: PutCondition -> Either Text Int64
conditionNumber IfAbsent = Right 0
conditionNumber (IfGenerationMatches (Generation value))
  | value > 0 && value <= toInteger (maxBound :: Int64) = Right (fromInteger value)
  | otherwise = Left "inventory conditional generation is out of range"
conditionNumber (IfGenerationMatches (ObjectEtag _)) = Left "a GCS object has no ETag generation"

encodePart :: Text -> Text
encodePart = TE.decodeUtf8 . urlEncode False . TE.encodeUtf8

validateKey :: Bool -> ObjectName -> Either Text ()
validateKey allowEmpty (ObjectName key)
  | allowEmpty && T.null key = Right ()
  | T.any isControl key || not (all validPart (T.splitOn "/" (if allowEmpty then T.dropWhileEnd (== '/') key else key))) =
      Left "inventory object key is not a confined relative path"
  | otherwise = Right ()
  where
    validPart part = not (T.null part) && part /= "." && part /= ".."

location :: Text -> Text -> Either Text (Text, Text)
location project url = do
  when (T.null (T.strip project) || T.any isControl project) (Left "inventory GCS project is missing or invalid")
  suffix <- maybe (Left "inventory object store URL must start with gs://") Right (T.stripPrefix "gs://" url)
  let (bucket, raw) = T.breakOn "/" suffix
      root = T.dropWhileEnd (== '/') (T.drop 1 raw)
  unless
    (not (T.null bucket) && T.all (\c -> isAsciiLower c || (isDigit c && c <= '9') || c `elem` (".-_" :: String)) bucket)
    (Left "inventory GCS bucket is invalid")
  validateKey False (ObjectName root)
  pure (bucket, root)

-- | Record one wire attempt and the body it downloaded, if any (EP-221).
traced :: WireRequest -> ObjectClass -> (a -> Maybe Int) -> IO (Either Failure a) -> IO (Either Failure a)
traced kind objects size action = do
  result <- action
  traceWire kind objects (either (const Nothing) size result)
  pure result

bodySize :: LBS.ByteString -> Maybe Int
bodySize = Just . fromIntegral . LBS.length

validateGogolLocation :: Text -> Text -> Either Text ()
validateGogolLocation project url = () <$ location project url

-- | The bucket and object prefix of a validated @gs://@ store URL.
gogolLocation :: Text -> Text -> Either Text (Text, Text)
gogolLocation = location

-- | In-process reads of one backup bucket (EP-233): every live generation
-- under a bucket-relative prefix, through a complete paginated listing, and
-- a media download of one exact generation. Listing requests are traced as
-- the bucket's; no subprocess runs. A download may take as long as it keeps
-- receiving: it fails after @stallLimit@ microseconds without a byte. Under a
-- total deadline an archive of a few GB could never be read (IR-68).
gogolVersionedReader :: Int -> IO StorageEnv -> Text -> Maybe Text -> VersionedReader
gogolVersionedReader stallLimit environment bucket quota = VersionedReader list readAt digestAt
  where
    advancing :: IORef Integer -> IO a -> IO (Maybe a)
    advancing received action = either (const Nothing) Just <$> race watch action
      where
        watch = do
          before <- readIORef received
          threadDelay stallLimit
          after <- readIORef received
          when (after /= before) watch
    sdk :: (StorageEnv -> IO a) -> IO (Either Failure a)
    sdk action = attempt (environment >>= action . Env.configure (G.serviceTimeout ?~ 20))
    list prefix = pages Set.empty [] Nothing
      where
        pages tokens acc token = do
          result <-
            traced ListingRequest BucketObjects (const Nothing) . sdk $ \env ->
              G.runResourceT $
                G.send env ((S.newStorageObjectsList bucket) {List.prefix = Just prefix, List.pageToken = token, List.userProject = quota})
          case result of
            Left _ -> pure (Left "backup object listing failed")
            Right response -> case traverse entry (fromMaybe [] response.items) of
              Left reason -> pure (Left reason)
              Right entries -> case response.nextPageToken of
                Nothing -> pure (Right (acc <> entries))
                Just next
                  | T.null next || Set.member next tokens || Set.size tokens >= 10000 -> pure (Left "backup object listing has an invalid continuation")
                  | otherwise -> pages (Set.insert next tokens) (acc <> entries) (Just next)
        entry object = do
          name <- maybe (Left "backup object listing omitted a name") Right object.name
          unless (prefix `T.isPrefixOf` name && object.bucket == Just bucket) (Left "backup object listing escaped its prefix")
          gen <- maybe (Left "backup object generation is missing") Right object.generation
          size <- maybe (Left "backup object size is missing") Right object.size
          updated <- maybe (Left "backup object update time is missing") Right object.updated
          unless (gen > 0) (Left "backup object generation is invalid")
          pure (VersionedObject name (T.pack (show gen)) (toInteger size) (G.unDateTime updated))
    readAt key version path = media key version $ \body -> do
      runConduit (body .| Conduit.sinkFile path)
      StoredObject version <$> liftIO (getFileSize path)
    digestAt key version = media key version (Stream.fold (digestFold version) . fromConduit)
    -- The body goes to its consumer as it arrives: a backup archive can be
    -- larger than the lifecycle worker's memory limit (a 999 MiB one
    -- OOM-killed it at 2Gi).
    media :: Text -> Text -> (ConduitT () ByteString (Conduit.ResourceT IO) () -> Conduit.ResourceT IO a) -> IO (Either Text a)
    media key version consume = case reads (T.unpack version) of
      [(gen, "")] | gen > (0 :: Int64) -> do
        received <- newIORef (0 :: Integer)
        result <-
          traced MediaRequest BucketObjects (Just . fromIntegral . fst) . attemptWithin (advancing received) $ do
            env <- Env.configure (G.serviceTimeout ?~ 20) <$> environment
            G.runResourceT $ do
              body <- G.download env ((S.newStorageObjectsGet bucket (encodePart key)) {Get.generation = Just gen, Get.userProject = quota})
              consumed <- consume (body .| Conduit.iterMC (\chunk -> liftIO (modifyIORef' received (+ toInteger (BS.length chunk)))))
              (,consumed) <$> liftIO (readIORef received)
        pure (either (const (Left "backup object generation could not be downloaded")) (Right . snd) result)
      _ -> pure (Left "backup object generation is invalid")

-- | gogol answers a download as a conduit; everything after it is streamly.
fromConduit :: (Monad m) => ConduitT () a m () -> Stream m a
fromConduit = Stream.unfoldrM step . sealConduitT
  where
    step source = do
      (rest, chunk) <- source $$++ await
      pure ((,rest) <$> chunk)

-- | How long a backup download may receive nothing: the deadline of any other
-- storage call.
mediaStallLimit :: Int
mediaStallLimit = 20000000

-- | 'gogolVersionedReader' over a command-local token source, as
-- 'newGogolObjectOpsWithToken' builds its environment.
newGogolVersionedReaderWithToken :: Int -> IO Text -> (StorageEnv -> StorageEnv) -> Text -> Maybe Text -> IO VersionedReader
newGogolVersionedReaderWithToken stallLimit token configureEnv bucket quota = do
  environment <- tokenEnvironment token configureEnv
  pure (gogolVersionedReader stallLimit environment bucket quota)
