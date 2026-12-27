-- | EP-300 M3: the verifier's own reads of Google's disks and snapshots.
--
-- It has no key (ADR 42). Its projected Kubernetes token is exchanged for a federated one,
-- and that for a short access token of its own read-only account, as the
-- @external_account@ file Nagare writes for every federated workload says.
module Nagare.Forge.Google
  ( Compute (..)
  , openCompute
  , diskPage
  )
where

import Control.Concurrent.MVar (modifyMVar, newMVar)
import Control.Exception (SomeException, try)
import Data.Aeson hiding ((.=))
import Data.Aeson.Types (Parser, parseEither)
import Data.Aeson.Types qualified as A
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, addUTCTime, getCurrentTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.CsiEvidence (CsiTarget)
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Network.HTTP.Types (Header, renderSimpleQuery, statusCode)

data Compute = Compute
  { listDisks :: !(IO (Either Text [Value]))
  -- ^ Every disk in the zone, or a reason. Never a part of the list.
  , readSnapshot :: !(Text -> IO (Either Text (Maybe Value)))
  -- ^ By handle; 'Nothing' is Google's own answer that there is none.
  }
  deriving stock (Generic)

data Federation = Federation
  { audience :: !Text
  , tokenUrl :: !Text
  , impersonationUrl :: !Text
  , tokenFile :: !FilePath
  }
  deriving stock (Generic)

federation :: Value -> Either Text Federation
federation = first (("the credential configuration did not decode: " <>) . T.pack) . parseEither parser
  where
    parser = withObject "configuration" $ \root ->
      Federation <$> root .: "audience" <*> root .: "token_url" <*> root .: "service_account_impersonation_url" <*> (root .: "credential_source" >>= (.: "file"))

openCompute :: CsiTarget -> FilePath -> IO (Either Text Compute)
openCompute target file = do
  configuration <- eitherDecodeStrict <$> BS.readFile file
  case first T.pack configuration >>= federation of
    Left reason -> pure (Left reason)
    Right access -> do
      manager <- HTTP.newManager tlsManagerSettings {HTTP.managerResponseTimeout = HTTP.responseTimeoutMicro 20000000}
      cached <- newMVar Nothing
      let token = modifyMVar cached $ \held -> do
            now <- getCurrentTime
            case held of
              Just (value, end) | addUTCTime 300 now < end -> pure (held, Right value)
              _ ->
                exchange manager access >>= \case
                  Right found@(value, _) -> pure (Just found, Right value)
                  Left reason -> pure (Nothing, Left reason)
          fetch path query =
            token >>= \case
              Left reason -> pure (Left reason)
              Right bearer -> call manager "GET" ("https://compute.googleapis.com/compute/v1/" <> path <> TE.decodeUtf8 (renderSimpleQuery True query)) [("Authorization", "Bearer " <> TE.encodeUtf8 bearer)] Nothing
          zoneDisks = "projects/" <> target ^. #project <> "/zones/" <> target ^. #zone <> "/disks"
          pages found page = do
            answer <- fetch zoneDisks (("maxResults", "500") : [("pageToken", TE.encodeUtf8 next) | Just next <- [page]])
            case answer >>= succeeded >>= diskPage of
              Left reason -> pure (Left ("Google's disks could not be listed: " <> reason))
              Right (items, Nothing) -> pure (Right (concat (reverse (items : found))))
              Right (items, next) -> pages (items : found) next
      pure . Right $
        Compute
          { listDisks = pages [] Nothing
          , readSnapshot = \handle ->
              fetch handle [] <&> \case
                Right (404, _) -> Right Nothing
                answer -> first ("Google's snapshot could not be read: " <>) (Just <$> (answer >>= succeeded))
          }

-- | One page of disks and the next page's token. A page with a warning is not the whole truth.
diskPage :: Value -> Either Text ([Value], Maybe Text)
diskPage = (>>= id) . first T.pack . parseEither parser
  where
    parser :: Value -> Parser (Either Text ([Value], Maybe Text))
    parser = withObject "disk list" $ \root -> do
      kind :: Text <- root .: "kind"
      warning :: Maybe Value <- root .:? "warning"
      items <- root .:? "items" .!= []
      next <- root .:? "nextPageToken"
      pure $
        if kind /= "compute#diskList" || isJust warning
          then Left "the answer is not a complete disk list"
          else Right (items, next)

-- | The projected token for a federated one, and that for the account's own.
exchange :: HTTP.Manager -> Federation -> IO (Either Text (Text, UTCTime))
exchange manager access = do
  subject <- TE.decodeUtf8 . BS.takeWhile (/= 10) <$> BS.readFile (access ^. #tokenFile)
  federated <-
    post (access ^. #tokenUrl) [] $
      object
        [ "grantType" A..= ("urn:ietf:params:oauth:grant-type:token-exchange" :: Text)
        , "audience" A..= (access ^. #audience)
        , "scope" A..= scope
        , "requestedTokenType" A..= ("urn:ietf:params:oauth:token-type:access_token" :: Text)
        , "subjectTokenType" A..= ("urn:ietf:params:oauth:token-type:jwt" :: Text)
        , "subjectToken" A..= subject
        ]
  case federated >>= field (.: "access_token") of
    Left _ -> pure (Left "Google did not accept the verifier's Kubernetes token")
    Right found -> do
      own <- post (access ^. #impersonationUrl) [("Authorization", "Bearer " <> TE.encodeUtf8 found)] (object ["scope" A..= [scope]])
      pure (first (const "Google did not issue a token for the verifier's account") (own >>= field (\root -> (,) <$> root .: "accessToken" <*> root .: "expireTime")))
  where
    scope = "https://www.googleapis.com/auth/cloud-platform" :: Text
    post url headers body = (>>= succeeded) <$> call manager "POST" url (("Content-Type", "application/json") : headers) (Just (LBS.toStrict (encode body)))
    field :: (Object -> Parser a) -> Value -> Either Text a
    field parser = first T.pack . parseEither (withObject "answer" parser)

-- | The status and the JSON answer. No answer body or token ever reaches a message.
call :: HTTP.Manager -> ByteString -> Text -> [Header] -> Maybe ByteString -> IO (Either Text (Int, ByteString))
call manager method url headers body = do
  result <- try $ do
    initial <- HTTP.parseRequest (T.unpack url)
    HTTP.httpLbs initial {HTTP.method = method, HTTP.redirectCount = 0, HTTP.requestHeaders = headers, HTTP.requestBody = maybe (HTTP.requestBody initial) HTTP.RequestBodyBS body} manager
  pure $ case result of
    Left (_ :: SomeException) -> Left "Google could not be reached"
    Right response -> Right (statusCode (HTTP.responseStatus response), LBS.toStrict (HTTP.responseBody response))

succeeded :: (Int, ByteString) -> Either Text Value
succeeded (code, body)
  | code == 200 = first (const "the answer is not JSON") (eitherDecodeStrict body)
  | otherwise = Left ("the answer was " <> T.pack (show code))
