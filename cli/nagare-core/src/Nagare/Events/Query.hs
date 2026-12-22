{-# LANGUAGE OverloadedStrings #-}

-- | One page of the lifecycle feed as the CLI and the admin API serve it
-- (EP-231 M3). A cursor is opaque: it binds the context, the feed epoch, the
-- filter set and the publication bound the traversal pinned. So a traversal
-- finishes while new events arrive. Refreshing a cursor keeps its position and
-- checks and takes the feed's current bound, which is how a tailing client
-- polls. A cursor's position is an exclusive boundary in either direction, so
-- the same cursor continues forward as @after@ and backward as @before@.
module Nagare.Events.Query
  ( EventQuery (..)
  , eventQuery
  , QueryRefusal (..)
  , Direction (..)
  , EventPage (..)
  , queryEvents
  , queryEventsAt
  , lookupEvent
  , lookupEventAt
  , feedRevision
  , lifecycleEvent
  , feedEntry
  , eventList
  , EventCursor (..)
  , encodeCursor
  , decodeCursor
  )
where

import Data.Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.ByteArray.Encoding (Base (Base64URLUnpadded), convertFromBase, convertToBase)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Maybe (listToMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Contract.Events
import Nagare.Contract.Schema (ContractVersion (ContractVersion1), DocumentName (DocumentName), Nullable (Nullable))
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Events.Envelope
import Nagare.Events.Read
import Nagare.Events.Source (EventKind, eventKindText)
import Nagare.Events.Store
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data EventQuery = EventQuery
  { size :: !(Maybe Int)
  -- ^ The forward page size, @first@.
  , after :: !(Maybe Text)
  , lastSize :: !(Maybe Int)
  -- ^ The backward page size, @last@.
  , before :: !(Maybe Text)
  , refresh :: !Bool
  , kinds :: !(Set EventKind)
  , resource :: !(Maybe ResourceFilter)
  }
  deriving stock (Eq, Show, Generic)

-- | The first page of every event.
eventQuery :: EventQuery
eventQuery = EventQuery Nothing Nothing Nothing Nothing False Set.empty Nothing

data QueryRefusal
  = InvalidPage !Text
  | InvalidCursor !Text
  | QueryFeed !FeedError
  deriving stock (Eq, Show)

data Direction = Forward | Backward
  deriving stock (Eq, Show, Generic)

data EventPage = EventPage
  { direction :: !Direction
  , entries :: ![FeedEntry]
  -- ^ In ascending publication order, whichever the direction.
  , cursors :: ![Text]
  -- ^ Each entry's own cursor, to resume right after or before it.
  , hasPrevious :: !Bool
  -- ^ A backward read has older positions left to examine; always 'False' on
  -- a forward page.
  , startCursor :: !(Maybe Text)
  -- ^ Where a backward read continues: the lowest position examined, even
  -- when nothing matched. On a forward page, the first entry's cursor.
  , hasNext :: !Bool
  , endCursor :: !Text
  , feed :: !FeedHead
  }
  deriving stock (Eq, Show, Generic)

-- | Where a traversal stands.
data EventCursor = EventCursor
  { context :: !Text
  , epoch :: !Text
  , filters :: !Text
  , upper :: !Integer
  , position :: !(Maybe Integer)
  }
  deriving stock (Eq, Show, Generic)

queryEvents :: FeedStore -> ContextBinding -> EventQuery -> IO (Either QueryRefusal EventPage)
queryEvents store binding query =
  readFeedHead store binding >>= either (pure . Left . QueryFeed) (\headValue -> queryEventsAt store binding headValue query)

-- | The page as @headValue@ names the feed.
queryEventsAt :: FeedStore -> ContextBinding -> FeedHead -> EventQuery -> IO (Either QueryRefusal EventPage)
queryEventsAt store binding headValue query = case pageArguments query >>= \page -> (page,) <$> resume page of
  Left refusal -> pure (Left refusal)
  Right (page, (from, bound)) -> do
    let request = readRequest {limit = page ^. #size, upper = Just bound, kinds = query ^. #kinds, resource = query ^. #resource}
    first QueryFeed <$> case page ^. #direction of
      Forward -> fmap (forwardPage bound from) <$> readPageAt store headValue (request & #after .~ from)
      Backward -> fmap (backwardPage bound (fromMaybe bound from)) <$> readPageBefore store headValue from request
  where
    fingerprint = filterFingerprint (query ^. #kinds) (query ^. #resource)
    cursorAt bound = encodeCursor . EventCursor (contextIdText (binding ^. #identity)) (headValue ^. #epoch) fingerprint bound
    entryCursors bound found = [cursorAt bound (Just (entry ^. #position)) | entry <- found ^. #entries]
    forwardPage bound from found =
      let cursors = entryCursors bound found
       in EventPage
            { direction = Forward
            , entries = found ^. #entries
            , cursors
            , hasPrevious = False
            , startCursor = listToMaybe cursors
            , hasNext = found ^. #more
            , endCursor = cursorAt bound ((found ^. #scannedTo) <|> from)
            , feed = found ^. #feed
            }
    -- @end@ is the exclusive boundary the read started below, so @end - 1@ is
    -- the highest position it examined, if it examined any.
    backwardPage bound end found =
      let cursors = entryCursors bound found
       in EventPage
            { direction = Backward
            , entries = found ^. #entries
            , cursors
            , hasPrevious = found ^. #more
            , startCursor = cursorAt bound . Just <$> found ^. #scannedTo
            , hasNext = end < bound
            , endCursor = fromMaybe (cursorAt bound (end - 1 <$ found ^. #scannedTo)) (listToMaybe (reverse cursors))
            , feed = found ^. #feed
            }
    -- The exclusive boundary to read from and the bound the traversal pins.
    resume page = case page ^. #cursor of
      Nothing -> Right (Nothing, headValue ^. #count)
      Just text -> do
        cursor <- first InvalidCursor (decodeCursor text)
        unless (cursor ^. #context == contextIdText (binding ^. #identity)) (Left (InvalidCursor "the cursor belongs to another context"))
        unless (cursor ^. #epoch == headValue ^. #epoch) (Left (InvalidCursor "the cursor belongs to another feed epoch"))
        unless (cursor ^. #filters == fingerprint) (Left (InvalidCursor "the cursor was issued for other filters"))
        unless (cursor ^. #upper <= headValue ^. #count) (Left (InvalidCursor "the cursor is ahead of the feed"))
        case page ^. #direction of
          Forward -> pure (cursor ^. #position, if query ^. #refresh then headValue ^. #count else cursor ^. #upper)
          Backward -> do
            unless (maybe True (< cursor ^. #upper) (cursor ^. #position)) (Left (InvalidCursor "the cursor's position is outside its traversal"))
            -- A forward read of an empty range has no position; nothing is older.
            pure (Just (fromMaybe 0 (cursor ^. #position)), cursor ^. #upper)

-- | The page arguments as one direction, size and cursor.
data PageArguments = PageArguments
  { direction :: !Direction
  , size :: !Int
  , cursor :: !(Maybe Text)
  }
  deriving stock (Generic)

pageArguments :: EventQuery -> Either QueryRefusal PageArguments
pageArguments query
  | backward && (isJust (query ^. #size) || isJust (query ^. #after)) = Left (InvalidPage "first and after page forward, last and before backward; use one pair")
  | backward && query ^. #refresh = Left (InvalidPage "refresh continues a forward read; use it with after")
  | backward = (\size -> PageArguments Backward size (query ^. #before)) <$> pageSize "last" (query ^. #lastSize)
  | otherwise = (\size -> PageArguments Forward size (query ^. #after)) <$> pageSize "first" (query ^. #size)
  where
    backward = isJust (query ^. #lastSize) || isJust (query ^. #before)
    pageSize name = \case
      Nothing -> Right 50
      Just size
        | size >= 1 && size <= 100 -> Right size
        | otherwise -> Left (InvalidPage (name <> " must be between 1 and 100, not " <> T.pack (show size)))

-- | One event by its ID text. Text that is no event ID names no event.
lookupEvent :: FeedStore -> ContextBinding -> Text -> IO (Either QueryRefusal (Maybe FeedEntry, FeedHead))
lookupEvent store binding text =
  readFeedHead store binding >>= either (pure . Left . QueryFeed) (\headValue -> lookupEventAt store headValue text)

lookupEventAt :: FeedStore -> FeedHead -> Text -> IO (Either QueryRefusal (Maybe FeedEntry, FeedHead))
lookupEventAt store headValue text = case mkEventId text of
  Left _ -> pure (Right (Nothing, headValue))
  Right eventId -> first QueryFeed <$> readEventAt store headValue eventId

-- | The feed head's revision: the digest of its canonical bytes.
feedRevision :: FeedHead -> Text
feedRevision = digestText . contentDigest . either (error . T.unpack) id . canonicalValue . toJSON

filterFingerprint :: Set EventKind -> Maybe ResourceFilter -> Text
filterFingerprint kinds resource =
  T.take 16 . digestText . contentDigest . either (error . T.unpack) id . canonicalValue $
    object
      [ "types" .= map eventKindText (Set.toAscList kinds)
      , "scope" .= fmap (^. #scope) resource
      , "member" .= (resource >>= (^. #member))
      ]

encodeCursor :: EventCursor -> Text
encodeCursor cursor =
  TE.decodeUtf8
    ( convertToBase
        Base64URLUnpadded
        ( either (error . T.unpack) id . canonicalValue $
            object
              [ "v" .= (1 :: Int)
              , "context" .= (cursor ^. #context)
              , "epoch" .= (cursor ^. #epoch)
              , "filters" .= (cursor ^. #filters)
              , "upper" .= (cursor ^. #upper)
              , "position" .= (cursor ^. #position)
              ]
        ) ::
        ByteString
    )

decodeCursor :: Text -> Either Text EventCursor
decodeCursor text = do
  bytes <- first (const "the cursor is not one this server issued") (convertFromBase Base64URLUnpadded (TE.encodeUtf8 text) :: Either String ByteString)
  value <- first (const "the cursor is not one this server issued") (eitherDecodeStrict' bytes)
  case value of
    Object o
      | all (`elem` ["v", "context", "epoch", "filters", "upper", "position"]) (KM.keys o) ->
          maybe (Left "the cursor is not one this server issued") Right $ do
            Number 1 <- KM.lookup "v" o
            String context' <- KM.lookup "context" o
            String epoch' <- KM.lookup "epoch" o
            String filters' <- KM.lookup "filters" o
            Number upper' <- KM.lookup "upper" o
            position' <- KM.lookup "position" o
            positionValue <- case position' of
              Null -> Just Nothing
              Number n | n >= 0 -> Just (Just (truncate n))
              _ -> Nothing
            guard (upper' >= 0)
            pure (EventCursor context' epoch' filters' (truncate upper') positionValue)
    _ -> Left "the cursor is not one this server issued"

-- | The contract form of an envelope: the same members, decoded from its
-- canonical JSON, so the two cannot drift apart.
lifecycleEvent :: Envelope -> LifecycleEvent
lifecycleEvent envelope = case fromJSON (toJSON envelope) of
  Success event -> event
  Error reason -> error ("an envelope does not decode as its contract document: " <> reason)

feedEntry :: FeedEntry -> LifecycleFeedEntry
feedEntry entry = LifecycleFeedEntry (entry ^. #position) (lifecycleEvent (entry ^. #envelope))

eventList :: ContextBinding -> EventPage -> EventList
eventList binding page =
  EventList
    ContractVersion1
    DocumentName
    (contextIdText (binding ^. #identity))
    (feedRevision (page ^. #feed))
    (map feedEntry (page ^. #entries))
    (EventPageInfo (page ^. #hasNext) (Nullable (Just (page ^. #endCursor))) (page ^. #hasPrevious <$ backward) (backward *> page ^. #startCursor))
  where
    backward = guard (page ^. #direction == Backward) :: Maybe ()
