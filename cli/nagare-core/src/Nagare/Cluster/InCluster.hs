-- | The Kubernetes API from inside the cluster, with the ServiceAccount's mounted token and
-- CA, never a subprocess.
module Nagare.Cluster.InCluster
  ( ApiCall
  , inClusterApi
  )
where

import Control.Exception (SomeException, try)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Default (def)
import Data.Text qualified as T
import Data.X509.CertificateStore (readCertificateStore)
import Nagare.Dsl.Prelude
import Network.Connection qualified as NC
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Client.TLS (mkManagerSettings)
import Network.HTTP.Types (statusCode)
import Network.TLS qualified as TLS
import Network.TLS.Extra.Cipher qualified as TLS
import System.Environment (lookupEnv)

-- | Method, path with its query, and a body with its content type. It gives the status and
-- the answer whatever the status is; 'Left' is an API that could not be reached.
type ApiCall = ByteString -> Text -> Maybe (ByteString, ByteString) -> IO (Either Text (Int, ByteString))

inClusterApi :: IO (Either Text ApiCall)
inClusterApi = do
  hostVar <- lookupEnv "KUBERNETES_SERVICE_HOST"
  portVar <- lookupEnv "KUBERNETES_SERVICE_PORT"
  let directory = "/var/run/secrets/kubernetes.io/serviceaccount"
  store <- readCertificateStore (directory <> "/ca.crt")
  case (hostVar, portVar, store) of
    (Just host, Just port, Just ca) -> do
      let client =
            (TLS.defaultParamsClient host "")
              { TLS.clientShared = def {TLS.sharedCAStore = ca}
              , TLS.clientSupported = def {TLS.supportedCiphers = TLS.ciphersuite_default}
              }
      manager <- HTTP.newManager (mkManagerSettings (NC.TLSSettings client) Nothing)
      pure . Right $ \method path body -> do
        token <- BS.readFile (directory <> "/token")
        result <- try $ do
          initial <- HTTP.parseRequest ("https://" <> host <> ":" <> port <> T.unpack path)
          HTTP.httpLbs
            initial
              { HTTP.method = method
              , HTTP.redirectCount = 0
              , HTTP.requestHeaders = [("Authorization", "Bearer " <> BS.takeWhile (/= 10) token), ("Accept", "application/json")] <> [("Content-Type", kind) | Just (kind, _) <- [body]]
              , HTTP.requestBody = maybe (HTTP.requestBody initial) (HTTP.RequestBodyBS . snd) body
              }
            manager
        pure $ case result of
          Left (_ :: SomeException) -> Left "the Kubernetes API could not be reached"
          Right response -> Right (statusCode (HTTP.responseStatus response), LBS.toStrict (HTTP.responseBody response))
    _ -> pure (Left "not inside a cluster: no Kubernetes service address, token or CA")
