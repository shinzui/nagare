-- | Database responsibilities; internal implementation behind Nagare.Dsl.Load.
module Nagare.Dsl.Load.Database
  ( JsonDatabase (..)
  , decodeDatabase
  , toDatabase
  )
where

import Data.Aeson
  ( FromJSON (parseJSON)
  , eitherDecodeStrict
  , withObject
  , (.:)
  , (.:?)
  )
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Text qualified as Text
import Nagare.Dsl.Database
  ( ClickHouseLogs (..)
  , ClickHouseServer (..)
  , Database (..)
  , Engine (ClickHouse)
  , defaultClickHouseServer
  , engineToken
  , mkClickHouseMemoryMiB
  , mkDatabaseName
  , mkEngineVersion
  , parseClickHouseLogLevel
  , parseEngine
  )
import Nagare.Dsl.Load.Error (LoadError (..))
import Nagare.Dsl.Load.Fields (JsonKindEnvelope (..))
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types
  ( Resources (..)
  , RetentionPolicy (Delete, Retain)
  , mkNamespace
  , mkQuantity
  )
import Nagare.Resource.Types (mkLogicalKey)

-- ---------------------------------------------------------------------------
-- JSON intermediate for databases (mirrors Nagare.Dsl.Config's emitted shape)

data JsonDatabase = JsonDatabase
  { name :: !Text
  , logicalKey :: !(Maybe Text)
  , engine :: !Text
  , version :: !Text
  , namespace :: !Text
  , size :: !Text
  , cpuRequest :: !(Maybe Text)
  , memoryRequest :: !(Maybe Text)
  , cpuLimit :: !(Maybe Text)
  , memoryLimit :: !(Maybe Text)
  , retention :: !(Maybe Text)
  , clickhouse :: !(Maybe JsonClickHouse)
  }
  deriving stock (Generic, Eq, Show)

-- | The optional @clickhouse@ object, its nested @logs@ flattened.
data JsonClickHouse = JsonClickHouse
  { maxServerMemoryMiB :: !Int
  , metricLog :: !Bool
  , traceLog :: !Bool
  , level :: !Text
  }
  deriving stock (Generic, Eq, Show)

instance FromJSON JsonClickHouse where
  parseJSON = withObject "clickhouse" $ \o -> do
    logs' <- o .: "logs"
    JsonClickHouse
      <$> o .: "maxServerMemoryMiB"
      <*> logs' .: "metricLog"
      <*> logs' .: "traceLog"
      <*> logs' .: "level"

instance FromJSON JsonDatabase where
  parseJSON = withObject "Database" $ \o ->
    JsonDatabase
      <$> o .: "name"
      <*> o .:? "logicalKey"
      <*> o .: "engine"
      <*> o .: "version"
      <*> o .: "namespace"
      <*> o .: "size"
      <*> o .:? "cpuRequest"
      <*> o .:? "memoryRequest"
      <*> o .:? "cpuLimit"
      <*> o .:? "memoryLimit"
      <*> o .:? "retention"
      <*> o .:? "clickhouse"

toDatabase :: JsonDatabase -> Either LoadError Database
toDatabase j = do
  name' <- first (MarshalError "name") $ mkDatabaseName (j ^. #name)
  key' <- traverse (first (MarshalError "logicalKey") . mkLogicalKey) (j ^. #logicalKey)
  eng' <- case parseEngine (j ^. #engine) of
    Just e -> Right e
    Nothing -> Left (MarshalError "engine" ("unknown engine: " <> j ^. #engine))
  ver' <- first (MarshalError "version") $ mkEngineVersion eng' (j ^. #version)
  ns' <- first (MarshalError "namespace") $ mkNamespace (j ^. #namespace)
  size' <- first (MarshalError "size") $ mkQuantity (j ^. #size)
  res' <- toDbResources j
  ret' <- case fromMaybe "Retain" (j ^. #retention) of
    "Retain" -> Right Retain
    "Delete" -> Right Delete
    other -> Left (MarshalError "retention" ("unknown retention policy: " <> other))
  clickhouse' <- case j ^. #clickhouse of
    Nothing -> Right defaultClickHouseServer
    Just server
      | eng' == ClickHouse -> toClickHouseServer server
      | otherwise ->
          Left (MarshalError "clickhouse" ("only a clickhouse database takes this key; the engine is " <> engineToken eng'))
  Right
    Database
      { name = name'
      , logicalKey = key'
      , engine = eng'
      , version = ver'
      , namespace = ns'
      , size = size'
      , resources = res'
      , retention = ret'
      , clickhouse = clickhouse'
      }

toClickHouseServer :: JsonClickHouse -> Either LoadError ClickHouseServer
toClickHouseServer j = do
  memory' <- first (MarshalError "clickhouse") $ mkClickHouseMemoryMiB (j ^. #maxServerMemoryMiB)
  level' <- case parseClickHouseLogLevel (j ^. #level) of
    Just l -> Right l
    Nothing -> Left (MarshalError "clickhouse" ("unknown log level: " <> j ^. #level))
  Right
    ClickHouseServer
      { maxServerMemory = memory'
      , logs = ClickHouseLogs {metricLog = j ^. #metricLog, traceLog = j ^. #traceLog, level = level'}
      }

toDbResources :: JsonDatabase -> Either LoadError (Maybe Resources)
toDbResources j =
  case (j ^. #cpuRequest, j ^. #memoryRequest, j ^. #cpuLimit, j ^. #memoryLimit) of
    (Nothing, Nothing, Nothing, Nothing) -> Right Nothing
    (c, m, cl, ml) -> do
      c' <- traverse (first (MarshalError "cpuRequest") . mkQuantity) c
      m' <- traverse (first (MarshalError "memoryRequest") . mkQuantity) m
      cl' <- traverse (first (MarshalError "cpuLimit") . mkQuantity) cl
      ml' <- traverse (first (MarshalError "memoryLimit") . mkQuantity) ml
      Right (Just Resources {cpu = c', memory = m', cpuLimit = cl', memoryLimit = ml'})

-- | Decode the JSON a database config emits (via
-- 'Nagare.Dsl.Config.emitDatabase') into a validated 'Database'. The top-level
-- @kind@ is checked first: a missing or non-@Database@ kind is 'UnexpectedKind'.
decodeDatabase :: ByteString -> Either LoadError Database
decodeDatabase bs =
  case eitherDecodeStrict bs of
    Left perr ->
      Left (MarshalError "json" ("could not decode config output: " <> Text.pack perr))
    Right (JsonKindEnvelope envelopeKind) -> case envelopeKind of
      Just "Database" -> case eitherDecodeStrict bs of
        Left perr ->
          Left (MarshalError "json" ("could not decode database: " <> Text.pack perr))
        Right jdb -> toDatabase jdb
      Just other -> Left (UnexpectedKind "Database" other)
      Nothing -> Left (UnexpectedKind "Database" "<none>")
