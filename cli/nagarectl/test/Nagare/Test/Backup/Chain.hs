-- | EP-288 (MasterPlan 40): scheduled recovery points that depend on earlier
-- ones. A version 6 receipt's signed link, the one chain walk every rule
-- uses, grading a point through its whole chain (IR-56 AC-2) and keeping
-- every base of a kept point.
module Nagare.Test.Backup.Chain
  ( backupChainTests
  )
where

import Crypto.Hash (SHA256)
import Crypto.MAC.HMAC (HMAC, hmac, hmacGetDigest)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Either (isLeft)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, fromGregorian, secondsToDiffTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.BackupChain
import Nagare.Inventory.BackupFreshness
import Nagare.Inventory.BackupReceipt (ScheduledBackupReceipt (..), ScheduledReceiptExpectation (..), authenticatedReceiptChain, parseScheduledBackupReceipt)
import Nagare.Inventory.BackupRetention
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Types (ContentDigest, digestText, mkPhysicalIdentity)
import Nagare.Resource.Wire (canonicalValue)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit

backupChainTests :: [TestTree]
backupChainTests =
  [ testCase "a version 6 receipt carries a full's or an increment's signed chain link" receiptLinks
  , testCase "a version 6 chain link of any other shape refuses; versions 4 and 5 have none" receiptRefusals
  , testCase "a chain resolves from its full, oldest first, or names its first broken link" chainResolution
  , testCase "IR-56 AC-2: a deleted increment breaches the objective and names the missing run" deletedIncrement
  , testCase "retention keeps every run a kept run depends on, and only past-policy chains go" chainRetention
  , testCase "a producer takes a new full after a day under hourly and a week under daily" fullIntervals
  ]

-- Fixture runs: a full and three increments, 15 minutes apart.
fullRun, firstIncrement, secondIncrement, thirdIncrement :: Text
fullRun = "11111111-1111-1111-1111-111111111111"
firstIncrement = "22222222-2222-2222-2222-222222222222"
secondIncrement = "33333333-3333-3333-3333-333333333333"
thirdIncrement = "44444444-4444-4444-4444-444444444444"

sourceUid :: Text
sourceUid = "55555555-5555-5555-5555-555555555555"

prefix :: Text
prefix = "s3://nagare-backups/databases/mydb/"

metadata :: Aeson.Value
metadata =
  Aeson.object
    [ "database" Aeson..= ("mydb" :: Text)
    , "namespace" Aeson..= ("personal" :: Text)
    , "engine" Aeson..= ("postgres" :: Text)
    , "format" Aeson..= ("pgbase.tar" :: Text)
    , "schedule" Aeson..= ("nagare-dbbackup-mydb" :: Text)
    , "scheduleRevision" Aeson..= T.replicate 64 "a"
    , "keep" Aeson..= (7 :: Int)
    ]

canonical :: Aeson.Value -> ByteString
canonical = either (error . T.unpack) id . canonicalValue

expectation :: ScheduledReceiptExpectation
expectation =
  ScheduledReceiptExpectation
    prefix
    "pgbase.tar"
    7
    (contentDigest (canonical metadata))
    (contentDigest (canonical metadata))
    (Just uid)
    uid
    HourlyRecoveryPoint
  where
    uid = either (error . T.unpack) id (mkPhysicalIdentity sourceUid)

signingKey :: ByteString
signingKey = BS.replicate 32 0xaa

signingKeyHex :: Text
signingKeyHex = T.replicate 64 "a"

-- | A receipt of @version@ for @run@ whose payload adds @extra@ fields.
receiptFor :: Int -> Text -> [(Text, Aeson.Value)] -> ByteString
receiptFor version run extra =
  LBS.toStrict (Aeson.encode (Aeson.object ["version" Aeson..= version, "payload" Aeson..= payload, "hmacSha256" Aeson..= signature]))
  where
    payload =
      Aeson.object
        ( [ "sha256" Aeson..= T.replicate 64 "c"
          , "jobUid" Aeson..= run
          , "object" Aeson..= (prefix <> run <> ".pgbase.tar")
          , "source" Aeson..= Aeson.object ["statefulSetUid" Aeson..= sourceUid, "pvcUid" Aeson..= sourceUid]
          , "backup" Aeson..= metadata
          ]
            <> [(Key.fromText key, value) | (key, value) <- extra]
        )
    signature = T.pack (show (hmacGetDigest (hmac signingKey (canonical payload) :: HMAC SHA256)))

stamp :: (Text, Aeson.Value)
stamp = ("recoveryPoint", Aeson.String "2026-12-02T08:15:00Z")

chainValue :: Text -> Maybe Text -> Maybe Text -> Maybe Text -> Aeson.Value
chainValue full base baseReceipt state =
  Aeson.object ["full" Aeson..= full, "base" Aeson..= base, "baseReceipt" Aeson..= baseReceipt, "state" Aeson..= state]

parse :: Text -> ByteString -> Either Text ScheduledBackupReceipt
parse run = parseScheduledBackupReceipt expectation (prefix <> run <> ".pgbase.tar.receipt.json") signingKeyHex

receiptLinks :: Assertion
receiptLinks = do
  let fullBytes = receiptFor 6 fullRun [stamp, ("chain", chainValue fullRun Nothing Nothing (Just (T.replicate 64 "d")))]
      fullDigest = digestText (contentDigest fullBytes)
      incrementBytes = receiptFor 6 firstIncrement [stamp, ("chain", chainValue fullRun (Just fullRun) (Just fullDigest) Nothing)]
  full <- expectRight (parse fullRun fullBytes)
  fmap (^. #full) (scheduledChain full) @?= Just fullRun
  (scheduledChain full >>= (^. #base)) @?= Nothing
  fmap (fmap digestText . (^. #state)) (scheduledChain full) @?= Just (Just (T.replicate 64 "d"))
  increment <- expectRight (parse firstIncrement incrementBytes)
  (scheduledChain increment >>= (^. #base)) @?= Just fullRun
  (scheduledChain increment >>= fmap digestText . (^. #baseReceipt)) @?= Just fullDigest
  -- A chain walk authenticates a base without a schedule revision.
  authenticatedReceiptChain signingKeyHex incrementBytes @?= Right (firstIncrement, scheduledChain increment)
  assertBool "another key authenticated a base" (isLeft (authenticatedReceiptChain (T.replicate 64 "b") incrementBytes))

receiptRefusals :: Assertion
receiptRefusals = do
  let refused label bytes = assertBool label (isLeft (parse firstIncrement bytes))
      digest = Just (T.replicate 64 "e")
  refused "a base without its receipt digest" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue fullRun (Just fullRun) Nothing Nothing)])
  refused "a receipt digest without a base" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue firstIncrement Nothing digest Nothing)])
  refused "a full naming another run" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue fullRun Nothing Nothing Nothing)])
  refused "an increment that is its own full" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue firstIncrement (Just fullRun) digest Nothing)])
  refused "an increment that is its own base" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue fullRun (Just firstIncrement) digest Nothing)])
  refused "a chain with an extra key" (receiptFor 6 firstIncrement [stamp, ("chain", Aeson.object ["full" Aeson..= firstIncrement, "base" Aeson..= Aeson.Null, "baseReceipt" Aeson..= Aeson.Null, "state" Aeson..= Aeson.Null, "extra" Aeson..= True])])
  refused "a version 6 receipt without its chain" (receiptFor 6 firstIncrement [stamp])
  refused "a version 5 receipt with a chain" (receiptFor 5 firstIncrement [stamp, ("chain", chainValue firstIncrement Nothing Nothing Nothing)])
  refused "an invalid state digest" (receiptFor 6 firstIncrement [stamp, ("chain", chainValue firstIncrement Nothing Nothing (Just "short"))])
  version5 <- expectRight (parse firstIncrement (receiptFor 5 firstIncrement [stamp]))
  scheduledChain version5 @?= Nothing
  scheduledRecoveryPoint version5 @?= Just (UTCTime (fromGregorian 2026 12 2) (secondsToDiffTime (8 * 3600 + 15 * 60)))
  version4 <- expectRight (parse firstIncrement (receiptFor 4 firstIncrement []))
  scheduledChain version4 @?= Nothing

-- | The fixture chain as a walk sees it: each run's receipt digest is
-- derived from its name.
digestOf :: Text -> ContentDigest
digestOf run = contentDigest (canonical (Aeson.String run))

chainRun :: Text -> Maybe Text -> ChainRun
chainRun run base =
  ChainRun
    { run = run
    , link = Just ChainLink {full = fullRun, base = base, baseReceipt = digestOf <$> base, state = Nothing}
    , receiptDigest = digestOf run
    }

fixtureChain :: Map.Map Text ChainRun
fixtureChain =
  Map.fromList
    [ (run, chainRun run base)
    | (run, base) <-
        [ (fullRun, Nothing)
        , (firstIncrement, Just fullRun)
        , (secondIncrement, Just firstIncrement)
        , (thirdIncrement, Just secondIncrement)
        ]
    ]

chainResolution :: Assertion
chainResolution = do
  fmap (map (^. #run)) (resolveChain fixtureChain thirdIncrement) @?= Right [fullRun, firstIncrement, secondIncrement, thirdIncrement]
  fmap (map (^. #run)) (resolveChain fixtureChain fullRun) @?= Right [fullRun]
  resolveChain (Map.delete secondIncrement fixtureChain) thirdIncrement @?= Left (MissingRun secondIncrement)
  resolveChain fixtureChain "absent" @?= Left (MissingRun "absent")
  let altered = Map.adjust (#receiptDigest .~ digestOf "altered") firstIncrement fixtureChain
  resolveChain altered thirdIncrement @?= Left (ReceiptMismatch firstIncrement)
  let otherChain = Map.adjust (#link . _Just . #full .~ secondIncrement) firstIncrement fixtureChain
  resolveChain otherChain thirdIncrement @?= Left (FullMismatch firstIncrement)
  let standalone = Map.insert fullRun (ChainRun fullRun Nothing (digestOf fullRun)) fixtureChain
  resolveChain standalone thirdIncrement @?= Left (FullMismatch fullRun)
  let looped = Map.adjust (#link . _Just . #base ?~ thirdIncrement) firstIncrement (Map.adjust (#link . _Just . #baseReceipt ?~ digestOf thirdIncrement) firstIncrement fixtureChain)
  resolveChain looped thirdIncrement @?= Left (ChainCycle thirdIncrement)
  -- A version 4 or 5 run is a chain of one.
  resolveChain (Map.singleton "plain" (ChainRun "plain" Nothing (digestOf "plain"))) "plain" @?= Right [ChainRun "plain" Nothing (digestOf "plain")]

now :: UTCTime
now = UTCTime (fromGregorian 2026 12 2) (secondsToDiffTime (9 * 3600))

minutesAgo :: Integer -> UTCTime
minutesAgo minutes = addUTCTime (fromInteger (negate (minutes * 60))) now

deletedIncrement :: Assertion
deletedIncrement = do
  -- The newest point is ten minutes old; its chain lost the second increment.
  let remaining = Map.delete secondIncrement fixtureChain
      times = Map.fromList [(fullRun, 55), (firstIncrement, 40), (secondIncrement, 25), (thirdIncrement, 10)]
      graded = [(run, resolveChain remaining run) | run <- Map.keys remaining]
      intact = [(minutesAgo (times Map.! run), False) | (run, Right _) <- graded]
      broken = [(minutesAgo (times Map.! run), chainBreakText run reason) | (run, Left reason) <- graded]
      grade = gradeRecoveryPoints HourlyRecoveryPoint now intact broken
      detail = recoveryPointDetail grade
  freshness grade @?= Breached (40 * 60)
  assertBool ("the detail does not name the missing run: " <> T.unpack detail) (secondIncrement `T.isInfixOf` detail)
  assertBool ("the detail does not name the broken point: " <> T.unpack detail) (thirdIncrement `T.isInfixOf` detail)
  assertBool ("a broken newest point graded healthy: " <> T.unpack detail) ("unhealthy" `T.isPrefixOf` detail)
  -- With the chain whole, the same points grade fresh.
  let whole = gradeRecoveryPoints HourlyRecoveryPoint now [(minutesAgo (times Map.! run), False) | run <- Map.keys fixtureChain] []
  freshness whole @?= Fresh (10 * 60)
  chainBreak whole @?= Nothing
  -- A break older than the newest intact point is history, not a breach.
  freshness (gradeRecoveryPoints HourlyRecoveryPoint now [(minutesAgo 5, False)] [(minutesAgo 20, "old")]) @?= Fresh (5 * 60)
  -- With nothing intact, the break is still named.
  let unintact = gradeRecoveryPoints HourlyRecoveryPoint now [] [(minutesAgo 10, chainBreakText thirdIncrement (MissingRun secondIncrement))]
  freshness unintact @?= NoRecoveryPoint
  assertBool "a lone broken point was not named" (secondIncrement `T.isInfixOf` recoveryPointDetail unintact)

-- | IR-56 AC-4 at the level of the split: chain A's newest-of-day point ten
-- days ago keeps its whole chain; chain B, forty days old, goes whole.
chainRetention :: Assertion
chainRetention = do
  let day hour = UTCTime (fromGregorian 2026 11 22) (secondsToDiffTime (hour * 3600))
      old hour = UTCTime (fromGregorian 2026 10 23) (secondsToDiffTime (hour * 3600))
      points =
        [ ("a-full", day 8)
        , ("a-1", day 9)
        , ("a-2", day 20)
        , ("b-full", old 8)
        , ("b-1", old 9)
        , ("newest", minutesAgo 10)
        ]
      bases = Map.fromList [("a-1", "a-full"), ("a-2", "a-1"), ("b-1", "b-full")]
  plain <- expectRight (splitByRetention standardRetention HourlyRecoveryPoint now points)
  pastPolicy plain @?= ["b-full", "b-1", "a-full", "a-1"]
  chained <- expectRight (splitChainsByRetention standardRetention HourlyRecoveryPoint now (bases :: Map.Map Text Text) points)
  pastPolicy chained @?= ["b-full", "b-1"]
  Set.fromList (kept chained) @?= Set.fromList ["newest", "a-2", "a-1", "a-full"]
  chainAncestors bases (Set.singleton "a-2") @?= Set.fromList ["a-2", "a-1", "a-full"]
  chainAncestors bases Set.empty @?= (Set.empty :: Set.Set Text)

fullIntervals :: Assertion
fullIntervals = do
  fullInterval HourlyRecoveryPoint @?= 24 * 3600
  fullInterval DailyRecoveryPoint @?= 7 * 24 * 3600

expectRight :: (Show e) => Either e a -> IO a
expectRight = either (\err -> assertFailure (show err) >> pure (error "unreachable")) pure
