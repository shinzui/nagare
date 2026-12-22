{-# LANGUAGE OverloadedStrings #-}

-- | What the backup collector remembers between cycles (EP-233, EP-297), in
-- one immutable object the collector head names. It is bounded: the most
-- recent observed backup and failure keys, which cover observations the feed
-- has not materialized yet, the oldest pending runs, and whose turn is next.
-- The receipts whose metadata was decided grow with what the bucket lists, so
-- past a few they live in immutable pages the state names by digest.
module Nagare.Events.BackupCollector.State
  ( CollectorState (..)
  , collectorStateVersion
  , initialState
  , Baseline (..)
  , PendingRun (..)
  , ScheduleFreshness (..)
  , Turns (..)
  , noTurns
  , Reservation (..)
  , ReceiptSet
  , emptyReceiptSet
  , WaitGroup (..)
  , receiptFingerprint
  , readReceiptSet
  , writeReceiptSet
  , encodeState
  , decodeState
  , metadataMismatchText
  )
where

import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.Foldable (traverse_)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Events.Receipts (stateKey)
import Nagare.Events.Source
import Nagare.Events.Store
import Nagare.Inventory.BackupReceipt (ReceiptMetadata (..), ReceiptRefusal (MetadataDiffers), receiptRefusalText)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data CollectorState = CollectorState
  { schemaVersion :: !Int
  , activatedAt :: !UTCTime
  , baseline :: !Baseline
  , recent :: ![Text]
  , announced :: ![Text]
  -- ^ The source keys of the failures observed most recently, as 'recent' is
  -- for completions.
  , pending :: ![PendingRun]
  , dropped :: !Int
  -- ^ Pending runs beyond the bound, still retried by later cycles.
  , freshness :: !(Map Text ScheduleFreshness)
  -- ^ EP-276: each schedule's newest verified recovery point and the grade
  -- last recorded for it, by schedule label. Version 1 had none.
  , turns :: !Turns
  , waiting :: !(Map Text WaitGroup)
  -- ^ By schedule label, the receipts whose metadata no accepted revision
  -- has. They are read again when the schedule's accepted evidence changes.
  , settled :: !(Map Text ReceiptSet)
  -- ^ By schedule label, the receipts whose metadata contradicts the accepted
  -- revision they name. They are never read again.
  }
  deriving stock (Eq, Show, Generic)

-- | Version 2 (EP-276) adds 'freshness'; version 3 (EP-297) adds
-- 'announced', 'turns', 'waiting' and 'settled'. An earlier state reads as
-- one where nothing of the kind happened yet.
collectorStateVersion :: Int
collectorStateVersion = 3

initialState :: UTCTime -> Baseline -> CollectorState
initialState now baseline' = CollectorState collectorStateVersion now baseline' [] [] [] 0 Map.empty noTurns Map.empty Map.empty

-- | A schedule's newest verified recovery point, and the grade recorded for
-- it, once it had one.
data ScheduleFreshness = ScheduleFreshness
  { newest :: !UTCTime
  , grade :: !(Maybe FreshnessGrade)
  }
  deriving stock (Eq, Show, Generic)

-- | The receipts present at activation: every receipt version the provider
-- dated at or before @through@, except those dated exactly then and not
-- named in @at@, is preexisting and never announced.
data Baseline = Baseline
  { through :: !(Maybe UTCTime)
  , at :: ![Text]
  }
  deriving stock (Eq, Show, Generic)

-- | A run that is not verified yet, and why.
data PendingRun = PendingRun
  { schedule :: !Text
  , run :: !Text
  , receipt :: !StoredVersion
  , reason :: !Text
  , firstSeen :: !UTCTime
  , attempts :: !Int
  , retryAfter :: !UTCTime
  }
  deriving stock (Eq, Show, Generic)

-- | Whose turn is next when a cycle cannot take every due run.
data Turns = Turns
  { served :: ![Text]
  -- ^ The schedules already served in the unfinished round, longest ago
  -- first; empty when every schedule had its turn.
  , reserved :: !(Maybe Reservation)
  -- ^ The run that has the next cycle's first archive slot.
  , lastReserved :: !(Maybe (Bool, Text))
  -- ^ Whether the last run given an archive slot of its own was a retry, and
  -- its schedule: the next one is the first after it in that order.
  , retriesFirst :: !Bool
  -- ^ Whether due retries go before older untried runs.
  }
  deriving stock (Eq, Show, Generic)

noTurns :: Turns
noTurns = Turns [] Nothing Nothing False

-- | A run at the exact versions it was listed at.
data Reservation = Reservation
  { schedule :: !Text
  , receipt :: !StoredVersion
  , archive :: !StoredVersion
  }
  deriving stock (Eq, Show, Generic)

-- | The receipts waiting under one state of a schedule's accepted evidence.
data WaitGroup = WaitGroup
  { evidence :: !ContentDigest
  , receipts :: !ReceiptSet
  }
  deriving stock (Eq, Show, Generic)

-- | A set of receipt fingerprints: held in the state while small, and past
-- that in immutable pages, each holding the fingerprints that start with its
-- key. A page's content depends only on those fingerprints, so adding one
-- rewrites one page. Equal sets have equal representations.
data ReceiptSet = ReceiptSet
  { inline :: ![Text]
  , pages :: !(Map Text ContentDigest)
  }
  deriving stock (Eq, Show, Generic)

emptyReceiptSet :: ReceiptSet
emptyReceiptSet = ReceiptSet [] Map.empty

inlineBound, pageBound, fingerprintLength :: Int
inlineBound = 64
pageBound = 256
fingerprintLength = 32

-- | A receipt version's compact identity: another version of the same object
-- is another receipt.
receiptFingerprint :: StoredVersion -> Text
receiptFingerprint stored = T.take fingerprintLength (digestText (contentDigest (encodeCanonical (toJSON stored))))

readReceiptSet :: FeedStore -> ReceiptSet -> IO (Either FeedError (Set Text))
readReceiptSet store stored = do
  loaded <- readFeedObjects store stateKey (Map.elems (stored ^. #pages))
  pure $ do
    bytes <- loaded
    found <- traverse (page bytes) (Map.toList (stored ^. #pages))
    pure (Set.unions (Set.fromList (stored ^. #inline) : found))
  where
    page bytes (prefix, digest) = do
      raw <- maybe (Left (invalid "a page is missing")) Right (Map.lookup digest bytes)
      value <- first (invalid . T.pack) (eitherDecodeStrict' raw)
      entries <-
        first (invalid . T.pack) (parseEither (withObject "receipt page" (\o -> (,) <$> o .: "version" <*> o .: "receipts")) value) >>= \case
          (1 :: Int, entries) -> Right entries
          _ -> Left (invalid "unsupported version")
      let held = Set.fromList entries
      unless (encodePage held == raw && Set.size held <= pageBound && all (prefix `T.isPrefixOf`) entries) (Left (invalid "not a canonical page of its prefix"))
      pure held
    invalid = FeedInvalid "collector receipt page"

-- | Publish the pages @previous@ does not already name, and return the set's
-- stored form. The caller publishes the state that names them afterwards.
writeReceiptSet :: FeedStore -> ReceiptSet -> Set Text -> IO (Either FeedError ReceiptSet)
writeReceiptSet store previous wanted
  | Set.size wanted <= inlineBound = pure (Right (ReceiptSet (Set.toAscList wanted) Map.empty))
  | otherwise = go Map.empty [(prefix, encodePage held) | (prefix, held) <- concatMap split (byDigit "" wanted)]
  where
    kept = Set.fromList (Map.elems (previous ^. #pages))
    go done [] = pure (Right (ReceiptSet [] done))
    go done ((prefix, bytes) : rest)
      | Set.member digest kept = go (Map.insert prefix digest done) rest
      | otherwise = publishFeedObject store stateKey bytes >>= either (pure . Left) (\stored -> go (Map.insert prefix stored done) rest)
      where
        digest = contentDigest bytes
    split (prefix, held)
      | Set.size held <= pageBound = [(prefix, held)]
      | otherwise = concatMap split (byDigit prefix held)
    byDigit prefix held = Map.toList (Map.fromListWith Set.union [(T.take (T.length prefix + 1) entry, Set.singleton entry) | entry <- Set.toList held])

encodePage :: Set Text -> ByteString
encodePage held = encodeCanonical (object ["version" .= (1 :: Int), "receipts" .= Set.toAscList held])

-- | The verifier's text for a receipt whose metadata matched no revision, as
-- versions 1 and 2 kept it in a pending run.
metadataMismatchText :: Text
metadataMismatchText = receiptRefusalText (MetadataDiffers (ReceiptMetadata Nothing (contentDigest "")))

encodeState :: CollectorState -> ByteString
encodeState = encodeCanonical . toJSON

encodeCanonical :: Value -> ByteString
encodeCanonical = either (error . T.unpack) id . canonicalValue

decodeState :: ByteString -> Either FeedError CollectorState
decodeState bytes' = do
  -- Canonical at the version it was written, which may be an earlier one.
  raw <- first (FeedInvalid "collector state" . T.pack) (eitherDecodeStrict' bytes')
  unless (canonicalValue (raw :: Value) == Right bytes') (Left (FeedInvalid "collector state" "not canonical"))
  first (FeedInvalid "collector state" . T.pack) (parseEither parseJSON raw)

strictFields :: Options
strictFields = defaultOptions {rejectUnknownFields = True}

instance ToJSON Baseline where toJSON = genericToJSON strictFields

instance FromJSON Baseline where parseJSON = genericParseJSON strictFields

instance ToJSON PendingRun where toJSON = genericToJSON strictFields

instance FromJSON PendingRun where parseJSON = genericParseJSON strictFields

instance ToJSON ScheduleFreshness where toJSON = genericToJSON strictFields

instance FromJSON ScheduleFreshness where parseJSON = genericParseJSON strictFields

instance ToJSON Turns where toJSON = genericToJSON strictFields

instance FromJSON Turns where parseJSON = genericParseJSON strictFields

instance ToJSON Reservation where toJSON = genericToJSON strictFields

instance FromJSON Reservation where parseJSON = genericParseJSON strictFields

instance ToJSON WaitGroup where toJSON = genericToJSON strictFields

instance FromJSON WaitGroup where parseJSON = genericParseJSON strictFields

instance ToJSON ReceiptSet where toJSON = genericToJSON strictFields

instance FromJSON ReceiptSet where parseJSON = genericParseJSON strictFields

-- | Always written at the current version.
instance ToJSON CollectorState where
  toJSON state' =
    object
      [ "version" .= collectorStateVersion
      , "activatedAt" .= (state' ^. #activatedAt)
      , "baseline" .= (state' ^. #baseline)
      , "recent" .= (state' ^. #recent)
      , "announced" .= (state' ^. #announced)
      , "pending" .= (state' ^. #pending)
      , "dropped" .= (state' ^. #dropped)
      , "freshness" .= (state' ^. #freshness)
      , "turns" .= (state' ^. #turns)
      , "waiting" .= (state' ^. #waiting)
      , "settled" .= (state' ^. #settled)
      ]

-- | Versions 1 to 3. An earlier state decodes to the current version, so the
-- next write moves it there. Its runs pending on a metadata mismatch are due
-- at once, whatever their timer: this version decides them for good or waits
-- for evidence instead.
instance FromJSON CollectorState where
  parseJSON = withObject "collector state" $ \o -> do
    version <- o .: "version"
    let known = case version :: Int of
          1 -> Just base
          2 -> Just ("freshness" : base)
          3 -> Just (["freshness", "announced", "turns", "waiting", "settled"] <> base)
          _ -> Nothing
        base = ["version", "activatedAt", "baseline", "recent", "pending", "dropped"]
        since :: (FromJSON a) => Int -> Key -> a -> Parser a
        since introduced key absent = if version < introduced then pure absent else o .: key
    fields <- maybe (fail "unsupported collector state version") pure known
    traverse_ (\key -> unless (key `elem` fields) (fail "the collector state has an unknown field")) (KM.keys o)
    pending' <- o .: "pending"
    CollectorState collectorStateVersion
      <$> o .: "activatedAt"
      <*> o .: "baseline"
      <*> o .: "recent"
      <*> since 3 "announced" []
      <*> pure (if version < 3 then map dueNow pending' else pending')
      <*> o .: "dropped"
      <*> since 2 "freshness" Map.empty
      <*> since 3 "turns" noTurns
      <*> since 3 "waiting" Map.empty
      <*> since 3 "settled" Map.empty
    where
      dueNow entry
        | entry ^. #reason == metadataMismatchText = entry & #retryAfter .~ entry ^. #firstSeen
        | otherwise = entry
