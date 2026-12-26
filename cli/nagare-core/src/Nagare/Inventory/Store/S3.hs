-- | An S3-compatible 'ObjectOps' for a local context's in-cluster object
-- store (EP-251). Conditional create is @If-None-Match: *@ and conditional
-- replace is @If-Match: ETAG@ (proved on the pinned server by
-- @docs/audits/ep251-s3-conditional-writes.md@). Like the GCS transport, a
-- failed read or list is never absence, and an ambiguous write is classified
-- by reading the object back.
module Nagare.Inventory.Store.S3
  ( S3Endpoint (..)
  , S3Credentials (..)
  , parseS3Endpoint
  , S3Response (..)
  , S3Transport
  , s3HttpTransport
  , S3Download (..)
  , s3HttpDownload
  , s3ObjectOps
  , s3ObjectOpsWith
  , ensureBucket
  , signedHeaders
  , listedKeys
  , s3VersionedReader
  , parseVersionListing
  , readCredentialFile
  )
where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, SomeException, try)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson (FromJSON (..), eitherDecodeStrict, withObject, (.:))
import Data.Aeson.KeyMap qualified as KM
import Data.Bits ((.&.))
import Data.ByteArray.Encoding (Base (Base16), convertFromBase, convertToBase)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as LBS
import Data.CaseInsensitive qualified as CI
import Data.Char (isAsciiLower, isAsciiUpper, isDigit, ord)
import Data.Generics.Labels ()
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, formatTime, getCurrentTime)
import Data.Time.Format (parseTimeM)
import Nagare.Dsl.Prelude
import Nagare.Inventory.ScheduledStore (StoredObject (..), VersionedObject (..), VersionedReader (..), digestFold)
import Nagare.Inventory.Store.ObjectOps
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (Method, methodGet, methodPut, statusCode)
import Streamly.Data.Fold qualified as Fold
import Streamly.Data.Stream (Stream)
import Streamly.Data.Stream qualified as Stream
import System.IO (IOMode (WriteMode), withBinaryFile)
import System.Posix.Files (fileMode, getFileStatus)
import Text.Printf (printf)

-- | @http://HOST:PORT/BUCKET/PREFIX@: a loopback or in-cluster endpoint, one
-- bucket and the context's private prefix inside it.
data S3Endpoint = S3Endpoint
  { base :: !Text
  , host :: !Text
  , bucket :: !Text
  , prefix :: !Text
  }
  deriving stock (Eq, Show, Generic)

data S3Credentials = S3Credentials
  { accessKeyId :: !Text
  , secretAccessKey :: !Text
  }
  deriving stock (Eq, Generic)

-- | The secret never reaches a log or an error.
instance Show S3Credentials where
  show credentials = "S3Credentials " <> show (credentials ^. #accessKeyId) <> " <secret>"

parseS3Endpoint :: Text -> Either Text S3Endpoint
parseS3Endpoint url = do
  (scheme, rest) <- case T.breakOn "://" url of
    (scheme, rest) | scheme `elem` ["http", "https"], not (T.null rest) -> Right (scheme, T.drop 3 rest)
    _ -> Left "an object inventory store URL must be http://HOST:PORT/BUCKET/PREFIX"
  let (authority, path) = T.breakOn "/" rest
  case filter (not . T.null) (T.splitOn "/" path) of
    bucket : parts@(_ : _)
      | not (T.null authority)
      , all validPart (bucket : parts) ->
          Right S3Endpoint {base = scheme <> "://" <> authority, host = authority, bucket = bucket, prefix = T.intercalate "/" parts}
    _ -> Left "an object inventory store URL must name a bucket and a private prefix"
  where
    validPart part = part /= "." && part /= ".." && T.all (\c -> isAsciiLower c || isDigit c || c `elem` ("-._" :: String)) part

-- | AWS Signature Version 4 for one path-style S3 request: the headers to
-- send, including @Authorization@. Extra headers are signed too.
signedHeaders :: S3Credentials -> Text -> UTCTime -> Method -> Text -> Text -> [(Text, Text)] -> [(ByteString, ByteString)] -> ByteString -> [(ByteString, ByteString)]
signedHeaders credentials region now method host path query extra payload =
  ("Authorization", authorization) : headers
  where
    amzDate = BC.pack (formatTime defaultTimeLocale "%Y%m%dT%H%M%SZ" now)
    day = BC.pack (formatTime defaultTimeLocale "%Y%m%d" now)
    payloadHash = hexSha256 payload
    headers =
      sortOn fst ([("host", TE.encodeUtf8 host), ("x-amz-content-sha256", payloadHash), ("x-amz-date", amzDate)] <> [(BC.map lower name, value) | (name, value) <- extra])
    lower c = if isAsciiUpper c then toEnum (ord c + 32) else c
    signedNames = BS.intercalate ";" (map fst headers)
    canonicalQuery = BS.intercalate "&" [encode True k <> "=" <> encode True v | (k, v) <- sortOn fst query]
    canonicalRequest =
      BS.intercalate
        "\n"
        [ method
        , encode False path
        , canonicalQuery
        , BS.concat [name <> ":" <> BC.strip value <> "\n" | (name, value) <- headers]
        , signedNames
        , payloadHash
        ]
    scope = BS.intercalate "/" [day, TE.encodeUtf8 region, "s3", "aws4_request"]
    stringToSign = BS.intercalate "\n" ["AWS4-HMAC-SHA256", amzDate, scope, hexSha256 canonicalRequest]
    signingKey = foldl hmacSha256 ("AWS4" <> TE.encodeUtf8 (credentials ^. #secretAccessKey)) [day, TE.encodeUtf8 region, "s3", "aws4_request"]
    signature = convertToBase Base16 (hmacSha256 signingKey stringToSign)
    authorization =
      "AWS4-HMAC-SHA256 Credential="
        <> TE.encodeUtf8 (credentials ^. #accessKeyId)
        <> "/"
        <> scope
        <> ", SignedHeaders="
        <> signedNames
        <> ", Signature="
        <> signature

-- | A crypton digest's byte-array class comes from @ram@ in crypton 1.1 and
-- from @memory@ before it, so its bytes are taken from its lowercase hex
-- rendering, which both versions print alike.
hexSha256 :: ByteString -> ByteString
hexSha256 bytes = BC.pack (show (hash bytes :: Digest SHA256))

hmacSha256 :: ByteString -> ByteString -> ByteString
hmacSha256 key message =
  either (error . ("crypton digest is not hex: " <>)) id (convertFromBase Base16 (BC.pack (show (hmacGetDigest (hmac key message :: HMAC SHA256)))))

-- | RFC 3986 unreserved characters pass; @/@ passes in a path.
encode :: Bool -> Text -> ByteString
encode slashEncoded = BS.concatMap one . TE.encodeUtf8
  where
    one byte
      | unreserved byte || (not slashEncoded && byte == 47) = BS.singleton byte
      | otherwise = BC.pack (printf "%%%02X" byte)
    unreserved byte =
      (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte `elem` [45, 46, 95, 126]

-- | One answer: the status, the lower-cased response headers and the body.
data S3Response = S3Response !Int ![(ByteString, ByteString)] !ByteString
  deriving stock (Eq, Show)

-- | One request: method, raw path, query, extra headers and payload. A
-- 'Left' is a request whose outcome is unknown.
type S3Transport = Method -> Text -> [(Text, Text)] -> [(ByteString, ByteString)] -> ByteString -> IO (Either Text S3Response)

s3ObjectOps :: S3Endpoint -> S3Credentials -> IO ObjectOps
s3ObjectOps endpoint credentials = (`s3ObjectOpsWith` endpoint) <$> s3HttpTransport (pure (Right (endpoint ^. #base, endpoint ^. #host))) credentials

-- | Signed path-style requests over HTTP. The base URL and host are asked for
-- at every request, so a workstation forward that exited is reopened.
s3HttpTransport :: IO (Either Text (Text, Text)) -> S3Credentials -> IO S3Transport
s3HttpTransport reach credentials = do
  manager <- s3Manager
  pure $ \method path query extra payload ->
    signedRequest reach credentials method path query extra payload >>= \case
      Left reason -> pure (Left reason)
      Right prepared -> do
        result <- try $ do
          response <- HTTP.httpLbs prepared manager
          pure
            ( S3Response
                (statusCode (HTTP.responseStatus response))
                (foldedHeaders response)
                (LBS.toStrict (HTTP.responseBody response))
            )
        pure (first requestFailure result)

-- | One signed GET whose body, once its status and lower-cased headers are
-- accepted, goes to a consumer as it arrives: what that made of the whole
-- body, or why it was not read. A refused answer's body is not read.
newtype S3Download = S3Download
  { download :: forall a. Text -> [(Text, Text)] -> (Int -> [(ByteString, ByteString)] -> Either Text (Stream IO ByteString -> IO (Either Text a))) -> IO (Either Text a)
  }

-- | 'S3Download' over HTTP. A backup archive can be larger than the
-- lifecycle worker's memory limit, so its body is never held whole (EP-281).
s3HttpDownload :: IO (Either Text (Text, Text)) -> S3Credentials -> IO S3Download
s3HttpDownload reach credentials = do
  manager <- s3Manager
  pure $ S3Download $ \path query accept ->
    signedRequest reach credentials methodGet path query [] "" >>= \case
      Left reason -> pure (Left reason)
      Right prepared -> do
        result <- try $ HTTP.withResponse prepared manager $ \response ->
          case accept (statusCode (HTTP.responseStatus response)) (foldedHeaders response) of
            Left reason -> pure (Left reason)
            Right consume -> consume (Stream.takeWhile (not . BS.null) (Stream.repeatM (HTTP.brRead (HTTP.responseBody response))))
        pure (either (Left . requestFailure) id result)

s3Manager :: IO HTTP.Manager
s3Manager = HTTP.newManager HTTP.defaultManagerSettings {HTTP.managerResponseTimeout = HTTP.responseTimeoutMicro 30000000}

signedRequest :: IO (Either Text (Text, Text)) -> S3Credentials -> Method -> Text -> [(Text, Text)] -> [(ByteString, ByteString)] -> ByteString -> IO (Either Text HTTP.Request)
signedRequest reach credentials method path query extra payload =
  reach >>= \case
    Left reason -> pure (Left reason)
    Right (baseUrl, hostName) -> do
      now <- getCurrentTime
      let headers = signedHeaders credentials "us-east-1" now method hostName path query extra payload
      parsed <- try (HTTP.parseRequest (T.unpack (baseUrl <> TE.decodeUtf8 (encode False path))))
      pure $ case parsed of
        Left err -> Left (requestFailure err)
        Right initial ->
          Right
            initial
              { HTTP.method = method
              , HTTP.requestHeaders = [(CI.mk name, value) | (name, value) <- headers, name /= "host"]
              , HTTP.requestBody = HTTP.RequestBodyBS payload
              , HTTP.queryString = if null query then "" else "?" <> BS.intercalate "&" [encode True k <> "=" <> encode True v | (k, v) <- sortOn fst query]
              }

foldedHeaders :: HTTP.Response body -> [(ByteString, ByteString)]
foldedHeaders response = [(CI.foldedCase name, value) | (name, value) <- HTTP.responseHeaders response]

requestFailure :: SomeException -> Text
requestFailure err = "object store request failed: " <> T.pack (takeWhile (/= '\n') (show err))

s3ObjectOpsWith :: S3Transport -> S3Endpoint -> ObjectOps
s3ObjectOpsWith request endpoint =
  ObjectOps
    { getObject = get
    , getImmutableObject = fmap immutableGet . get
    , getObjects = getPrefix
    , putObject = put
    , listObjects = list
    , pauseBeforeRetry = threadDelay
    }
  where
    objectPath (ObjectName name) = "/" <> endpoint ^. #bucket <> "/" <> endpoint ^. #prefix <> "/" <> name
    etagOf headers = ObjectEtag . TE.decodeUtf8 <$> lookup "etag" headers
    -- The store's answer that nothing is there: the key, or the whole bucket,
    -- does not exist. Any other 404 is not an answer about the object.
    absentAnswer body = any (`BS.isInfixOf` body) ["<Code>NoSuchKey</Code>", "<Code>NoSuchBucket</Code>"]
    get name = do
      response <- request methodGet (objectPath name) [] [] ""
      pure $ case response of
        Left reason -> GetUnknown reason
        Right (S3Response 200 headers body) -> maybe (GetUnknown "object store answered without an ETag") (`ObjectFound` body) (etagOf headers)
        Right (S3Response 404 _ body) | absentAnswer body -> ObjectAbsent
        Right (S3Response status _ _) -> GetUnknown ("object store read answered " <> T.pack (show status))
    put condition name bytes = case condition of
      IfGenerationMatches (Generation _) -> pure (PutNoEffect "an S3 object has no integer generation")
      _ -> do
        let header = case condition of
              IfGenerationMatches (ObjectEtag etag) -> [("If-Match", TE.encodeUtf8 etag)]
              _ -> [("If-None-Match", "*")]
        response <- request methodPut (objectPath name) [] header bytes
        case response of
          Right (S3Response 200 headers _) | Just generation <- etagOf headers -> pure (PutWritten generation)
          Right (S3Response 412 _ _) -> pure PutPreconditionFailed
          -- A conditional replace of a missing key is answered 404 NoSuchKey.
          Right (S3Response 404 _ body)
            | IfGenerationMatches _ <- condition
            , "<Code>NoSuchKey</Code>" `BS.isInfixOf` body ->
                pure PutPreconditionFailed
          _ -> classifyPutReadback condition bytes <$> get name
    list (ObjectName requested) = go Nothing []
      where
        go token acc = do
          response <-
            request
              methodGet
              ("/" <> endpoint ^. #bucket)
              ([("list-type", "2"), ("prefix", endpoint ^. #prefix <> "/" <> requested)] <> [("continuation-token", t) | Just t <- [token]])
              []
              ""
          case response of
            Left reason -> pure (Left reason)
            Right (S3Response 200 _ body) -> case listedKeys body of
              Left reason -> pure (Left reason)
              Right (keys, next) -> do
                let names = [ObjectName relative | key <- keys, Just relative <- [T.stripPrefix (endpoint ^. #prefix <> "/") key]]
                maybe (pure (Right (acc <> names))) (\t -> go (Just t) (acc <> names)) next
            -- A bucket that does not exist yet holds nothing (a migration's dry run).
            Right (S3Response 404 _ body) | "<Code>NoSuchBucket</Code>" `BS.isInfixOf` body -> pure (Right acc)
            Right (S3Response status _ _) -> pure (Left ("object store listing answered " <> T.pack (show status)))
    getPrefix requested@(ObjectName directory) = do
      listed <- list requested
      case listed of
        Left reason -> pure (Left reason)
        Right names -> do
          let batch = [name | name@(ObjectName full) <- names, Just leaf <- [T.stripPrefix (directory <> "/") full], not ("/" `T.isInfixOf` leaf)]
          loaded <- forM' batch $ \name -> do
            outcome <- get name
            pure $ case outcome of
              ObjectFound _ bytes -> Right (name, bytes)
              ObjectAbsent -> Left "a listed object vanished during a prefix read"
              GetUnknown reason -> Left reason
          pure (Map.fromList <$> sequence loaded)
    forM' xs f = traverse f xs

-- | Create the endpoint's bucket when it is absent; one the caller already
-- owns is kept.
ensureBucket :: S3Transport -> S3Endpoint -> IO (Either Text ())
ensureBucket request endpoint = do
  response <- request methodPut ("/" <> endpoint ^. #bucket) [] [] ""
  pure $ case response of
    Left reason -> Left reason
    Right (S3Response 200 _ _) -> Right ()
    Right (S3Response 409 _ body) | "<Code>BucketAlreadyOwnedByYou</Code>" `BS.isInfixOf` body -> Right ()
    Right (S3Response status _ _) -> Left ("object store bucket creation answered " <> T.pack (show status))

-- | The keys of one ListObjectsV2 page and its continuation token. Keys are
-- the store's own fixed names, so a minimal reader of the closed response
-- shape suffices; anything unexpected is an error, never an empty page.
listedKeys :: ByteString -> Either Text ([Text], Maybe Text)
listedKeys body
  | not ("<ListBucketResult" `BS.isInfixOf` body) = Left "object store listing is not a ListBucketResult"
  | otherwise = do
      keys <- traverse decodeXml (elements "Key")
      let truncated = elements "IsTruncated" == ["true"]
      next <- case (truncated, elements "NextContinuationToken") of
        (False, _) -> Right Nothing
        (True, [token]) -> Just <$> decodeXml token
        (True, _) -> Left "a truncated object store listing has no continuation token"
      pure (keys, next)
  where
    elements tag =
      [ value
      | chunk <- drop 1 (splitOn ("<" <> tag <> ">") body)
      , let value = fst (BS.breakSubstring ("</" <> tag <> ">") chunk)
      ]
    splitOn needle haystack = case BS.breakSubstring needle haystack of
      (before, rest)
        | BS.null rest -> [before]
        | otherwise -> before : splitOn needle (BS.drop (BS.length needle) rest)
    decodeXml raw = do
      text <- first (const "object store listing is not UTF-8") (TE.decodeUtf8' raw)
      pure (T.replace "&amp;" "&" (T.replace "&lt;" "<" (T.replace "&gt;" ">" (T.replace "&quot;" "\"" (T.replace "&apos;" "'" text)))))

-- | In-process reads of a versioned backup bucket (EP-233): the live
-- versions under a prefix through paginated ListObjectVersions, and an
-- exact-version GET whose @x-amz-version-id@ must name the version asked
-- for. A failed or partial answer is an error, never an empty listing.
s3VersionedReader :: S3Transport -> S3Download -> Text -> VersionedReader
s3VersionedReader request (S3Download get) bucket = VersionedReader list readAt digestAt
  where
    list prefix = go (0 :: Int) Nothing []
      where
        go pages marker acc
          | pages >= 10000 = pure (Left "object store version listing has too many pages")
          | otherwise = do
              response <-
                request
                  methodGet
                  ("/" <> bucket)
                  ([("versions", ""), ("prefix", prefix)] <> concat [[("key-marker", k), ("version-id-marker", v)] | Just (k, v) <- [marker]])
                  []
                  ""
              case response of
                Left reason -> pure (Left reason)
                Right (S3Response 200 _ body) -> case parseVersionListing prefix body of
                  Left reason -> pure (Left reason)
                  Right (entries, next) -> maybe (pure (Right (acc <> entries))) (\m -> go (pages + 1) (Just m) (acc <> entries)) next
                Right (S3Response status _ _) -> pure (Left ("object store version listing answered " <> T.pack (show status)))
    readAt key version path = fmap (StoredObject version) <$> exactly key version (writeScratch path)
    digestAt key version = exactly key version (fmap Right . Stream.fold (digestFold version))
    exactly :: Text -> Text -> (Stream IO ByteString -> IO (Either Text a)) -> IO (Either Text a)
    exactly key version consume = get ("/" <> bucket <> "/" <> key) [("versionId", version)] accept
      where
        accept status headers
          | status /= 200 = Left ("object store version read answered " <> T.pack (show status))
          | lookup "x-amz-version-id" headers /= Just (TE.encodeUtf8 version) = Left "object store answered another object version"
          | otherwise = Right consume
    -- A connection lost mid-body is an HTTP exception, which the download
    -- answers; only the scratch file's own failure is caught here.
    writeScratch path body = do
      written <- try $ withBinaryFile path WriteMode $ \handle ->
        Stream.fold (Fold.foldlM' (\total chunk -> BS.hPut handle chunk >> pure (total + toInteger (BS.length chunk))) (pure 0)) body
      pure (first (\(_ :: IOException) -> "an object version could not be written to scratch") written)

-- | The live versions of one ListObjectVersions page under @prefix@, and the
-- markers of the next page. A key whose latest entry is a delete marker is
-- not live.
parseVersionListing :: Text -> ByteString -> Either Text ([VersionedObject], Maybe (Text, Text))
parseVersionListing prefix body
  | not ("<ListVersionsResult" `BS.isInfixOf` body) = Left "object store version listing is not a ListVersionsResult"
  | otherwise = do
      versions <- traverse version (chunks "Version")
      let live = [entry | (True, entry) <- versions]
      next <- case (field "IsTruncated" body, field "NextKeyMarker" body, field "NextVersionIdMarker" body) of
        (Just "false", _, _) -> Right Nothing
        (Just "true", Just k, Just v) -> Just <$> ((,) <$> decodeXml k <*> decodeXml v)
        _ -> Left "a truncated object store version listing has no markers"
      pure (live, next)
  where
    version chunk = do
      key <- required "Key" chunk >>= decodeXml
      versionId <- required "VersionId" chunk >>= decodeXml
      latest <- required "IsLatest" chunk
      sizeText <- required "Size" chunk
      modifiedText <- required "LastModified" chunk >>= decodeXml
      size <- case reads (BC.unpack sizeText) of
        [(n, "")] | n >= (0 :: Integer) -> Right n
        _ -> Left "object store version listing has an invalid size"
      modified <- maybe (Left "object store version listing has an invalid modification time") Right (parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" (T.unpack modifiedText))
      unless (prefix `T.isPrefixOf` key && not (T.null versionId) && versionId /= "null") (Left "object store version listing escaped its prefix or has no version")
      pure (latest == "true", VersionedObject key versionId size modified)
    required tag chunk = maybe (Left ("object store version listing lacks " <> tag)) Right (field tag chunk)
    field tag chunk = case BS.breakSubstring ("<" <> TE.encodeUtf8 tag <> ">") chunk of
      (_, rest)
        | BS.null rest -> Nothing
        | otherwise -> Just (fst (BS.breakSubstring ("</" <> TE.encodeUtf8 tag <> ">") (BS.drop (T.length tag + 2) rest)))
    chunks tag =
      [ fst (BS.breakSubstring ("</" <> tag <> ">") chunk)
      | chunk <- drop 1 (splitOn ("<" <> tag <> ">") body)
      ]
    splitOn needle haystack = case BS.breakSubstring needle haystack of
      (before, rest)
        | BS.null rest -> [before]
        | otherwise -> before : splitOn needle (BS.drop (BS.length needle) rest)
    decodeXml raw = do
      text <- first (const "object store version listing is not UTF-8") (TE.decodeUtf8' raw)
      pure (T.replace "&amp;" "&" (T.replace "&lt;" "<" (T.replace "&gt;" ">" (T.replace "&quot;" "\"" (T.replace "&apos;" "'" text)))))

newtype CredentialFile = CredentialFile S3Credentials

instance FromJSON CredentialFile where
  parseJSON = withObject "object store credentials" $ \o -> do
    unless (all (`elem` ["accessKeyId", "secretAccessKey"]) (KM.keys o)) (fail "the credential file has an unknown field")
    fmap CredentialFile (S3Credentials <$> o .: "accessKeyId" <*> o .: "secretAccessKey")

-- | A JSON file readable by its owner only. Its bytes never reach an error.
readCredentialFile :: FilePath -> IO (Either Text S3Credentials)
readCredentialFile path = do
  loaded <- try $ do
    status <- getFileStatus path
    bytes <- BS.readFile path
    pure (fileMode status .&. 0o077, bytes)
  pure $ case loaded of
    Left (_ :: IOException) -> Left "the object store credential file cannot be read"
    Right (open, _) | open /= 0 -> Left "the object store credential file must be private (mode 0600 or 0400)"
    Right (_, bytes) -> case eitherDecodeStrict bytes of
      Right (CredentialFile credentials) -> Right credentials
      Left _ -> Left "the object store credential file is not {\"accessKeyId\", \"secretAccessKey\"}"
