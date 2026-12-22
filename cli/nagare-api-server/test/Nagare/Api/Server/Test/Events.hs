-- | EP-231 M3: the lifecycle event routes over a seeded feed: paging in both
-- directions,
-- conditional reads, lookup by ID, cursor binding, tailing and the
-- not-enabled answer.
module Nagare.Api.Server.Test.Events
  ( eventsTests
  , seedFeed
  , seededKeys
  )
where

import Data.Aeson (FromJSON, ToJSON (toJSON), Value (String), eitherDecode)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.IORef
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..), fromGregorian)
import Nagare.Api.Response (Paged (..))
import Nagare.Api.Server.App (AppConfig (..), adminApplication)
import Nagare.Api.Server.Serve (Env (..), newEnv)
import Nagare.Api.Server.Test.Fixture (fixture, fixtureBinding, store)
import Nagare.Contract.Delivery (Delivery, DeliverySubscription)
import Nagare.Contract.Events (LifecycleEvent (..), LifecycleFeedEntry (..))
import Nagare.Contract.Prelude
import Nagare.Contract.Problem (ProblemDetails (..))
import Nagare.Events.Delivery.Store
import Nagare.Events.Envelope (eventIdFor, eventIdText)
import Nagare.Events.Materialize (defaultBudget, enableFeed, materializeOnce)
import Nagare.Events.Query (decodeCursor, encodeCursor)
import Nagare.Events.Source
import Nagare.Events.Store (FeedStore, memoryObjectOps, newFeedStore, readFeedHead)
import Nagare.Events.Subscription
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal hiding (Pending)
import Nagare.Inventory.Recorded (defaultRecordedReaderConfig, newRecordedReader)
import Nagare.Inventory.Store
import Nagare.Inventory.Store.ObjectOps (ObjectOps)
import Nagare.Resource.Types
import Network.HTTP.Client qualified as HTTP
import Network.HTTP.Types (HeaderName, statusCode)
import Network.Wai.Handler.Warp (testWithApplication)
import Relay.Pagination (Connection (..), Edge (..), PageInfo (..))
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

eventsTests :: TestTree
eventsTests =
  testGroup
    "events"
    [ testCase "the feed pages oldest first, with stable IDs and its own revision" $ withEvents (Just ["a", "b", "c"]) $ \server -> do
        response <- get server "/v1/events" []
        statusOf response @?= 200
        Paged (Connection edges info) <- decodeBody @(Paged LifecycleFeedEntry) response
        map (\(Edge entry _) -> (entry ^. #position, entry ^. #event . #eventId)) edges @?= zip [0 ..] (map idOf ["a", "b", "c"])
        map (\(Edge entry _) -> entry ^. #event . #eventType) edges @?= replicate 3 "app.deployed"
        hasNextPage info @?= False
        assertBool "no events revision" (isJust (header "Nagare-Events-Revision" response))
        header "Nagare-Head-Revision" response @?= Nothing
    , testCase "an unchanged feed answers 304 to its ETag" $ withEvents (Just ["a"]) $ \server -> do
        fresh <- get server "/v1/events" []
        let tag = fromMaybe "" (header "ETag" fresh)
        again <- get server "/v1/events" [("If-None-Match", tag)]
        statusOf again @?= 304
        header "Nagare-Events-Revision" again @?= header "Nagare-Events-Revision" fresh
    , testCase "first and after walk the feed; last and before walk it back; a cursor for other filters is a problem" $ withEvents (Just ["a", "b", "c"]) $ \server -> do
        first' <- get server "/v1/events?first=1" []
        Paged (Connection [Edge one _] info) <- decodeBody @(Paged LifecycleFeedEntry) first'
        one ^. #position @?= 0
        hasNextPage info @?= True
        let cursor = maybe "" (TE.encodeUtf8 . cursorText) (endCursor info)
        rest <- get server ("/v1/events?after=" <> cursor) []
        Paged (Connection edges _) <- decodeBody @(Paged LifecycleFeedEntry) rest
        map (\(Edge entry _) -> entry ^. #position) edges @?= [1, 2]
        filtered <- get server ("/v1/events?type=database.backup.completed&after=" <> cursor) []
        (statusOf filtered,) <$> problemCode filtered >>= (@?= (400, "invalid_cursor"))
        newest <- page server "last=1"
        positionsOf newest @?= [2]
        flagsOf newest @?= (True, False)
        older <- page server ("before=" <> startOf newest)
        positionsOf older @?= [0, 1]
        flagsOf older @?= (False, True)
        unknownType <- get server "/v1/events?type=app.exploded" []
        statusOf unknownType @?= 400
    , testCase "a backward walk covers its original bound exactly while events are published" $
        withGrowingEvents (map numbered [0 .. 129]) $ \server publish -> do
          baseline <- forwardFrom server Nothing
          baseline @?= [0 .. 129]
          newest <- page server "last=32"
          publish [numbered 130]
          let walk current
                | fst (flagsOf current) = (current :) <$> (page server ("last=32&before=" <> startOf current) >>= walk)
                | otherwise = pure [current]
          pages <- walk newest
          map positionsOf pages @?= [[98 .. 129], [66 .. 97], [34 .. 65], [2 .. 33], [0, 1]]
          concatMap positionsOf (reverse pages) @?= baseline
          map (snd . flagsOf) pages @?= [False, True, True, True, True]
          mapM_ (\token -> fmap (^. #upper) (decodeCursor token) @?= Right 130) (concatMap tokensOf pages)
          fresh <- page server "last=1"
          positionsOf fresh @?= [130]
    , testCase "a filtered page without a match still continues backward to the one it missed" $
        withGrowingEvents (stoppedCandidate "p0" : map numbered [1 .. 319]) $ \server _ -> do
          empty <- page server "last=10&type=app.stopped"
          positionsOf empty @?= []
          fst (flagsOf empty) @?= True
          fmap (^. #position) (decodeCursor (TE.decodeUtf8 (startOf empty))) @?= Right (Just 64)
          found <- page server ("last=10&type=app.stopped&before=" <> startOf empty)
          positionsOf found @?= [0]
          fst (flagsOf found) @?= False
    , testCase "backward pages match scope, member and types exactly, and bind them in the cursor" $
        withGrowingEvents mixedCandidates $ \server _ -> do
          let web = TE.encodeUtf8 webMember
              worker = TE.encodeUtf8 workerMember
              backward query =
                page server ("last=2&" <> query) >>= go
                where
                  go current
                    | fst (flagsOf current) = (<> positionsOf current) <$> (page server ("last=2&" <> query <> "&before=" <> startOf current) >>= go)
                    | otherwise = pure (positionsOf current)
          backward "scope=application:notes" >>= (@?= [0, 1, 2, 5, 6, 7])
          backward ("scope=application:notes&member=" <> web) >>= (@?= [1, 6])
          backward "scope=application:other" >>= (@?= [3, 4])
          backward "type=app.stopped" >>= (@?= [4, 7])
          backward "type=app.stopped&type=app.deployed" >>= (@?= [0 .. 7])
          bound <- page server ("last=1&scope=application:notes&member=" <> web <> "&type=app.deployed")
          refusedWith server "invalid_cursor" $
            map
              (<> "&last=1&before=" <> startOf bound)
              [ "scope=application:other&member=" <> web <> "&type=app.deployed"
              , "scope=application:notes&member=" <> worker <> "&type=app.deployed"
              , "scope=application:notes&type=app.deployed"
              , "scope=application:notes&member=" <> web <> "&type=app.stopped"
              , "scope=application:notes&member=" <> web
              ]
          refusedWith server "bad_request" ["last=1&member=" <> web]
    , testCase "a cursor v0.33.0 issued still continues; mixed, refreshed and foreign backward pages are problems" $ do
        withEvents (Just ["a", "b", "c"]) $ \server -> do
          resumed <- page server ("after=" <> releasedCursor)
          positionsOf resumed @?= [1, 2]
          atOne <- page server ("before=" <> releasedCursor)
          positionsOf atOne @?= []
          flagsOf atOne @?= (False, True)
          refusedWith
            server
            "invalid_page"
            [ "first=1&last=1"
            , "first=1&before=" <> releasedCursor
            , "last=1&after=" <> releasedCursor
            , "after=" <> releasedCursor <> "&before=" <> releasedCursor
            , "last=1&refresh=true"
            , "refresh=true&before=" <> releasedCursor
            , "last=0"
            , "last=101"
            , "last=-1"
            , "first=0"
            , "first=101"
            ]
          let altered change = TE.encodeUtf8 (encodeCursor (change (ok (decodeCursor (TE.decodeUtf8 releasedCursor)))))
          refusedWith server "invalid_cursor" $
            map
              ("before=" <>)
              [ "not-a-cursor"
              , altered (#context .~ "elsewhere")
              , altered (#epoch .~ "another-epoch")
              , altered (#upper .~ 4)
              , altered (#position .~ Just 3)
              ]
          -- One head, two representations, each with its own validator.
          oldest <- get server "/v1/events?first=1" []
          newest <- get server "/v1/events?last=1" []
          assertBool "first=1 and last=1 share a representation" (HTTP.responseBody oldest /= HTTP.responseBody newest)
          again <- get server "/v1/events?last=1" [("If-None-Match", fromMaybe "" (header "ETag" newest))]
          statusOf again @?= 304
        withGrowingEvents (map numbered [0 .. 129]) $ \server _ -> do
          newest <- page server "last=1"
          older <- page server ("before=" <> startOf newest)
          positionsOf older @?= [79 .. 128]
    , testCase "an event reads by ID; an unknown ID is unknown_event" $ withEvents (Just ["a", "b"]) $ \server -> do
        found <- get server ("/v1/events/" <> TE.encodeUtf8 (idOf "b")) []
        statusOf found @?= 200
        entry <- decodeBody @LifecycleFeedEntry found
        (entry ^. #position, entry ^. #event . #eventId) @?= (1, idOf "b")
        missing <- get server ("/v1/events/" <> TE.encodeUtf8 (idOf "zzz")) []
        (statusOf missing,) <$> problemCode missing >>= (@?= (404, "unknown_event"))
    , testCase "delivery routes: not enabled, then the sender's subscriptions, a delivery page and one delivery (EP-234)" $ do
        withEvents (Just ["a"]) $ \server -> do
          response <- get server "/v1/events/subscriptions" []
          (statusOf response,) <$> problemCode response >>= (@?= (404, "delivery_not_enabled"))
        withEventsSeeded (Just ["a"]) seedDelivery $ \server -> do
          listed <- get server "/v1/events/subscriptions" []
          statusOf listed @?= 200
          documents <- decodeBody @[DeliverySubscription] listed
          map (\d -> (d ^. #subscription, d ^. #transport, d ^. #deliveries)) documents @?= [("deploys", "recording", 1)]
          page <- get server "/v1/events/deliveries?subscription=deploys" []
          statusOf page @?= 200
          Paged (Connection edges _) <- decodeBody @(Paged Delivery) page
          map (\(Edge d _) -> (d ^. #eventId, d ^. #state)) edges @?= [(idOf "a", "pending")]
          one <- get server ("/v1/events/deliveries/" <> TE.encodeUtf8 (deliveryIdText seededDelivery)) []
          statusOf one @?= 200
          missing <- get server "/v1/events/deliveries/dl-00000000000000000000000000000000" []
          (statusOf missing,) <$> problemCode missing >>= (@?= (404, "unknown_delivery"))
          other <- get server "/v1/events/deliveries?subscription=nope" []
          (statusOf other,) <$> problemCode other >>= (@?= (404, "unknown_subscription"))
          event <- get server ("/v1/events/" <> TE.encodeUtf8 (idOf "a")) []
          statusOf event @?= 200
    , testCase "a context without a feed answers events_not_enabled, not an empty list" $ withEvents Nothing $ \server -> do
        response <- get server "/v1/events" []
        (statusOf response,) <$> problemCode response >>= (@?= (404, "events_not_enabled"))
    ]

-- * The server

data EventsServer = EventsServer
  { port :: !Int
  , manager :: !HTTP.Manager
  }

-- | An admin API whose feed holds one event per key, or no feed at all.
withEvents :: Maybe [Text] -> (EventsServer -> IO ()) -> IO ()
withEvents keys = withEventsSeeded keys (\_ -> pure ())

-- | As 'withEvents', with more lifecycle state seeded beside the feed.
withEventsSeeded :: Maybe [Text] -> (FeedStore -> IO ()) -> (EventsServer -> IO ()) -> IO ()
withEventsSeeded keys more action = do
  feed <- traverse seededFeed keys
  withFeed feed action
  where
    seededFeed names = do
      ops <- memoryObjectOps
      store' <- newFeedStore ops
      inventoryOps <- memoryObjectOps
      seedFeed inventoryOps store' names
      more store'
      pure store'

-- | An admin API over a feed of these candidates, and an action publishing
-- more into the same feed between requests.
withGrowingEvents :: [EventCandidate] -> (EventsServer -> ([EventCandidate] -> IO ()) -> IO ()) -> IO ()
withGrowingEvents candidates action = do
  store' <- memoryObjectOps >>= newFeedStore
  inventoryOps <- memoryObjectOps
  publish <- growingFeed inventoryOps store'
  publish candidates
  withFeed (Just store') (`action` publish)

withFeed :: Maybe FeedStore -> (EventsServer -> IO ()) -> IO ()
withFeed feed action = do
  recorded <- fixture 1
  reader <- newRecordedReader defaultRecordedReaderConfig (store recorded) fixtureBinding (readHead (store recorded))
  env <- newEnv reader "test-build" fixtureBinding (pure (Right Nothing))
  application <- adminApplication (AppConfig "fixture" Nothing 32 (const (pure ()))) env {feed}
  testWithApplication (pure application) $ \portNumber -> do
    httpManager <- HTTP.newManager HTTP.defaultManagerSettings
    action (EventsServer portNumber httpManager)

-- | Commit one converged transaction per key into a fresh inventory store
-- over @inventoryOps@, then enable and materialize @feed@ from it.
seedFeed :: ObjectOps -> FeedStore -> [Text] -> IO ()
seedFeed inventoryOps feed names = do
  publish <- growingFeed inventoryOps feed
  publish (map candidate names)

-- | Enable @feed@ over a fresh inventory store. The action returned commits
-- one converged transaction per candidate there and publishes them; each
-- candidate must have a new key.
growingFeed :: ObjectOps -> FeedStore -> IO ([EventCandidate] -> IO ())
growingFeed inventoryOps feed = do
  inventory <- newObjectStore inventoryOps fixtureBinding "client-fixture" Nothing >>= either (fail . show) pure
  initial <- initializeStore inventory fixtureBinding "client-fixture" >>= either (fail . show) pure
  previous <- newIORef (initial, Nothing :: Maybe ContentDigest)
  _ <- enableFeed feed fixtureBinding "fixture-epoch" initialCheckpoint >>= either (fail . show) pure
  pure $ \candidates -> do
    before <- published
    mapM_ (commit inventory previous) candidates
    void (materializeOnce inventory feed fixtureBinding defaultBudget (pure "2026-11-17T00:00:00Z") >>= either (fail . show) pure)
    after <- published
    unless (after == before + fromIntegral (length candidates)) (fail ("the fixture feed holds " <> show after <> " events after " <> show (length candidates) <> " more than " <> show before))
  where
    published = either (fail . show) (pure . (^. #count)) =<< readFeedHead feed fixtureBinding
    commit inventory previous event' = do
      (headValue, prior) <- readIORef previous
      let sequenceNumber = headSequence headValue
          transaction = ok (mkTransactionId ("tx-" <> Text.pack (show sequenceNumber)))
          review = contentDigest (TE.encodeUtf8 (sourceKeyText (event' ^. #key)))
          facts = SourceFacts factsSchemaVersion transaction review [event'] []
      _ <- publishIfAbsent inventory (factsKey (factsDigest facts)) (encodeSourceFacts facts) >>= either (fail . show) pure
      let event = JournalEvent convergenceSchemaVersion sequenceNumber prior transaction Nothing (Completed review) "2026-11-17T00:00:00Z" "fixture" Nothing (Just (Convergence review (Just (factsDigest facts))))
      _ <- appendAtSequence inventory sequenceNumber (encodeJournalEvent event) >>= either (fail . show) pure
      let next = headValue {headGeneration = headGeneration headValue + 1, headSequence = sequenceNumber + 1, headSchemaVersion = 2}
      _ <- replaceHeadIfGenerationMatches inventory (Just (headGeneration headValue)) next >>= either (fail . show) pure
      writeIORef previous (next, Just (journalEventDigest event))

-- | A sender that applies one recording subscription with one pending
-- delivery of event "a".
seedDelivery :: FeedStore -> IO ()
seedDelivery feed = do
  let sid = ok (mkSubscriptionId "deploys")
      record = Subscription 1 sid 1 Active (SubscriptionFilter (Set.fromList [AppDeployed]) Nothing Nothing) 0 (PolicyRef "recording" 1) (DestinationSpec "recording:deploys" "recording" 1 (toJSON ([] :: [Text])))
      at = UTCTime (fromGregorian 2026 11 17) 0
      eventId = eventIdFor (fixtureBinding ^. #identity) (ok (mkSourceKey "a"))
  pointer <- appendLog feed emptyLog [seededDelivery] >>= either (fail . show) pure
  _ <- createJson feed senderKey (SenderHead 1 fixtureBinding 0 initialCheckpoint [sid]) >>= either (fail . show) pure
  _ <- createJson feed (destinationKey sid) (DestinationHead 1 fixtureBinding sid 0 record 1 Nothing Nothing pointer Nothing Nothing) >>= either (fail . show) pure
  void (createJson feed (recordKey sid seededDelivery) (DeliveryRecord 1 seededDelivery sid "recording:deploys" "recording" 1 "recording/1" eventId 0 "initial" Pending [] at (Just at) Nothing) >>= either (fail . show) pure)

seededDelivery :: DeliveryId
seededDelivery = deliveryIdFor (ok (mkSubscriptionId "deploys")) "recording:deploys" (eventIdFor (fixtureBinding ^. #identity) (ok (mkSourceKey "a"))) "initial"

-- | The keys the black-box suite's feed holds.
seededKeys :: [Text]
seededKeys = ["fixture-a", "fixture-b", "fixture-c"]

candidate :: Text -> EventCandidate
candidate name =
  EventCandidate
    { key = ok (mkSourceKey name)
    , resource = ResourceRef (ok (mkScopeId Application "notes")) Nothing Nothing Nothing
    , occurredAt = Just "2026-11-17T00:00:00Z"
    , evidence = [Evidence "review" (contentDigest (TE.encodeUtf8 name))]
    , payload =
        AppDeployedPayload
          AppDeployment
            { subject = ApplicationSubject
            , action = DeployAction
            , release = name
            , previousRelease = Nothing
            , scopeRevision = ScopeRevision (ok (mkScopeGeneration 1)) (contentDigest (TE.encodeUtf8 name))
            , transaction = ok (mkTransactionId "tx-fixture")
            , review = contentDigest (TE.encodeUtf8 name)
            , readiness = contentDigest (TE.encodeUtf8 name)
            }
    }

numbered :: Int -> EventCandidate
numbered n = candidate ("p" <> Text.pack (show n))

-- | An @app.stopped@ event about the same application.
stoppedCandidate :: Text -> EventCandidate
stoppedCandidate name =
  candidate name & #payload .~ AppStoppedPayload (AppStop ApplicationSubject (ok (mkTransactionId "tx-fixture")) review (ScopeRevision (ok (mkScopeGeneration 1)) review))
  where
    review = contentDigest (TE.encodeUtf8 name)

webMember, workerMember :: Text
webMember = "application:notes/web/service"
workerMember = "application:notes/worker/service"

-- | Two scopes, two members and none, and two types.
mixedCandidates :: [EventCandidate]
mixedCandidates =
  [ about "notes" Nothing (candidate "m0")
  , about "notes" (Just webMember) (candidate "m1")
  , about "notes" (Just workerMember) (candidate "m2")
  , about "other" (Just webMember) (candidate "m3")
  , about "other" Nothing (stoppedCandidate "m4")
  , about "notes" Nothing (candidate "m5")
  , about "notes" (Just webMember) (candidate "m6")
  , about "notes" (Just workerMember) (stoppedCandidate "m7")
  ]
  where
    about scopeName memberName event =
      event & #resource .~ ResourceRef (ok (mkScopeId Application scopeName)) (ok . mkResourceId <$> memberName) Nothing Nothing

-- | The end cursor v0.33.0 issued for @first=1@ on this suite's three-event
-- feed, as a literal: today's encoder must not produce its own expectation.
releasedCursor :: ByteString
releasedCursor = "eyJjb250ZXh0IjoiZml4dHVyZSIsImVwb2NoIjoiZml4dHVyZS1lcG9jaCIsImZpbHRlcnMiOiJkMThmOTk1MWE2Yzg0Yjc1IiwicG9zaXRpb24iOjAsInVwcGVyIjozLCJ2IjoxfQ"

type EventsPage = Connection LifecycleFeedEntry

-- | One page of the feed for these query arguments.
page :: EventsServer -> ByteString -> IO EventsPage
page server arguments = do
  response <- get server ("/v1/events?" <> arguments) []
  statusOf response @?= 200
  Paged connection <- decodeBody @(Paged LifecycleFeedEntry) response
  pure connection

-- | Every position from a cursor forward, 50 at a time.
forwardFrom :: EventsServer -> Maybe ByteString -> IO [Integer]
forwardFrom server cursor = do
  current@(Connection _ info) <- page server ("first=50" <> maybe "" ("&after=" <>) cursor)
  if hasNextPage info
    then (positionsOf current <>) <$> forwardFrom server (TE.encodeUtf8 . cursorText <$> endCursor info)
    else pure (positionsOf current)

positionsOf :: EventsPage -> [Integer]
positionsOf (Connection edges _) = [entry ^. #position | Edge entry _ <- edges]

-- | @hasPreviousPage@ and @hasNextPage@.
flagsOf :: EventsPage -> (Bool, Bool)
flagsOf (Connection _ info) = (hasPreviousPage info, hasNextPage info)

startOf :: EventsPage -> ByteString
startOf (Connection _ info) = maybe "" (TE.encodeUtf8 . cursorText) (startCursor info)

-- | Every cursor a page carries.
tokensOf :: EventsPage -> [Text]
tokensOf (Connection edges info) = [cursorText cursor | Edge _ cursor <- edges] <> map cursorText (catMaybes [startCursor info, endCursor info])

-- | Each query is refused with status 400 and this problem code.
refusedWith :: EventsServer -> Text -> [ByteString] -> IO ()
refusedWith server expected = mapM_ $ \arguments -> do
  response <- get server ("/v1/events?" <> arguments) []
  code <- problemCode response
  (arguments, statusOf response, code) @?= (arguments, 400, expected)

idOf :: Text -> Text
idOf name = eventIdText (eventIdFor (fixtureBinding ^. #identity) (ok (mkSourceKey name)))

get :: EventsServer -> ByteString -> [(HeaderName, ByteString)] -> IO (HTTP.Response LBS.ByteString)
get server path headers = do
  initial <- HTTP.parseRequest ("http://127.0.0.1:" <> show (port server) <> BC.unpack path)
  HTTP.httpLbs initial {HTTP.requestHeaders = headers} (manager server)

statusOf :: HTTP.Response a -> Int
statusOf = statusCode . HTTP.responseStatus

header :: HeaderName -> HTTP.Response a -> Maybe ByteString
header name = lookup name . HTTP.responseHeaders

decodeBody :: forall a. (FromJSON a) => HTTP.Response LBS.ByteString -> IO a
decodeBody response = either (\failure -> assertFailure failure >> fail "decode") pure (eitherDecode (HTTP.responseBody response))

problemCode :: HTTP.Response LBS.ByteString -> IO Text
problemCode response = (^. #code) <$> decodeBody @ProblemDetails response

cursorText :: (ToJSON c) => c -> Text
cursorText cursor = case toJSON cursor of
  String text -> text
  _ -> ""

ok :: (Show e) => Either e a -> a
ok = either (error . show) id
