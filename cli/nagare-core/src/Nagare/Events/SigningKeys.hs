{-# LANGUAGE OverloadedStrings #-}

-- | Signing keys read from inside the cluster (EP-235): the lifecycle
-- worker's ServiceAccount reads named Secret fields through the Kubernetes
-- API, with the projected token and the cluster CA, never a subprocess. It
-- returns the field's value with the Secret's UID, so a caller binds the key
-- to the recorded incarnation. Values never reach a log or an error.
module Nagare.Events.SigningKeys
  ( SecretRead
  , inClusterSecrets
  , secretFieldFrom
  )
where

import Data.Aeson (Value (..), eitherDecodeStrict)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteArray.Encoding (Base (Base64), convertFromBase)
import Data.ByteString (ByteString)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Cluster.InCluster (inClusterApi)
import Nagare.Dsl.Prelude

-- | Read one field of a named Secret: its decoded value and the Secret's UID.
type SecretRead = Text -> Text -> Text -> IO (Either Text (ByteString, Text))

-- | The in-cluster reader, as the pod's own ServiceAccount.
inClusterSecrets :: IO (Either Text SecretRead)
inClusterSecrets = do
  opened <- inClusterApi
  pure $
    opened <&> \call namespace name field ->
      call "GET" ("/api/v1/namespaces/" <> namespace <> "/secrets/" <> name) Nothing <&> \answer -> do
        (code, body) <- answer
        case code of
          200 -> secretFieldFrom field body
          404 -> Left ("Secret " <> namespace <> "/" <> name <> " does not exist")
          403 -> Left ("the worker may not read Secret " <> namespace <> "/" <> name)
          _ -> Left ("the Kubernetes API answered " <> T.pack (show code))

-- | One field of a Secret document, decoded, and the Secret's UID.
secretFieldFrom :: Text -> ByteString -> Either Text (ByteString, Text)
secretFieldFrom field bytes = do
  value <- first (const "the Secret is not JSON") (eitherDecodeStrict bytes)
  case value of
    Object root
      | Just (Object metadata) <- KM.lookup "metadata" root
      , Just (String uid) <- KM.lookup "uid" metadata
      , Just (Object fields) <- KM.lookup "data" root ->
          case KM.lookup (Key.fromText field) fields of
            Just (String encoded) -> (\decoded -> (decoded, uid)) <$> first (const "the Secret field is not base64") (convertFromBase Base64 (TE.encodeUtf8 encoded))
            _ -> Left ("the Secret has no field " <> field)
    _ -> Left "the Secret has no UID or data"
