-- | The recovery-point objective includes dump and upload time.
-- Only authenticated, freshly verified receipt times may enter this check.
module Nagare.Inventory.BackupFreshness
  ( BackupFreshness (..)
  , RecoveryPointObjective (..)
  , RecoveryPointGrade (..)
  , backupFreshness
  , gradeRecoveryPoints
  , newestRecoveryPoint
  , renderBackupFreshness
  , recoveryPointDetail
  , parseRecoveryPointObjective
  , recoveryPointObjectiveText
  , recoveryPointSchedule
  , staggeredRecoveryPointSchedule
  , producerSchedule
  , hourlyScheduleOffset
  , recoveryPointThresholds
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Data.Char (digitToInt)
import Data.List (foldl', sortOn)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, diffUTCTime)
import Nagare.Dsl.Prelude

data BackupFreshness
  = Fresh !Integer
  | Deteriorating !Integer
  | Breached !Integer
  | NoRecoveryPoint
  | FutureRecoveryPoint
  deriving stock (Eq, Show)

-- | A context selects one of two proven presets. The selected preset is
-- written into the signed schedule metadata, so freshness is graded against
-- the accepted CronJob rather than an editable environment value.
data RecoveryPointObjective
  = HourlyRecoveryPoint
  | DailyRecoveryPoint
  deriving stock (Eq, Ord, Show, Bounded, Enum)

parseRecoveryPointObjective :: Text -> Either Text RecoveryPointObjective
parseRecoveryPointObjective = \case
  "hourly" -> Right HourlyRecoveryPoint
  "daily" -> Right DailyRecoveryPoint
  other -> Left ("unknown backup recovery-point objective " <> other <> "; expected hourly or daily")

recoveryPointObjectiveText :: RecoveryPointObjective -> Text
recoveryPointObjectiveText = \case
  HourlyRecoveryPoint -> "hourly"
  DailyRecoveryPoint -> "daily"

-- | Producer cadence for each preset. Hourly runs every 15 minutes to leave
-- retry margin; daily runs once, and its breach threshold leaves two hours for
-- dump, upload and verification.
recoveryPointSchedule :: RecoveryPointObjective -> Text
recoveryPointSchedule = \case
  HourlyRecoveryPoint -> "*/15 * * * *"
  DailyRecoveryPoint -> "17 3 * * *"

-- | The cadence a current producer named @name@ runs at (EP-238 M3). Hourly
-- schedules start at a per-name minute offset, so a context's schedules do not
-- all start in the same second every quarter hour; offset 0 keeps
-- @*/15 * * * *@. Daily is unchanged. Producers accepted before staggering
-- are recognized through 'recoveryPointSchedule'.
staggeredRecoveryPointSchedule :: RecoveryPointObjective -> Text -> Text
staggeredRecoveryPointSchedule objective name = case objective of
  HourlyRecoveryPoint
    | offset /= 0 -> T.pack (show offset) <> "-59/15 * * * *"
  _ -> recoveryPointSchedule objective
  where
    offset = hourlyScheduleOffset name

-- | A producer's cadence: staggered for a current producer, the unstaggered
-- preset for a renderer that recognizes bytes accepted before staggering.
producerSchedule :: Bool -> RecoveryPointObjective -> Text -> Text
producerSchedule staggered objective name
  | staggered = staggeredRecoveryPointSchedule objective name
  | otherwise = recoveryPointSchedule objective

-- | The first eight bytes of SHA-256 of the CronJob name, big-endian, modulo 15
-- (read from the digest's hexadecimal text, so no byte-array instance is needed).
hourlyScheduleOffset :: Text -> Int
hourlyScheduleOffset name =
  fromInteger (foldl' (\acc digit -> acc * 16 + toInteger (digitToInt digit)) 0 (take 16 (show digest)) `mod` 15)
  where
    digest = hash (TE.encodeUtf8 name) :: Digest SHA256

-- | Warning and breach ages in seconds.
recoveryPointThresholds :: RecoveryPointObjective -> (Integer, Integer)
recoveryPointThresholds = \case
  HourlyRecoveryPoint -> (1800, 3600)
  DailyRecoveryPoint -> (25 * 3600, 26 * 3600)

backupFreshness :: RecoveryPointObjective -> UTCTime -> [UTCTime] -> BackupFreshness
backupFreshness _ _ [] = NoRecoveryPoint
backupFreshness selected now (point : points)
  | any (> now) (point : points) = FutureRecoveryPoint
  | age >= breach = Breached age
  | age >= warning = Deteriorating age
  | otherwise = Fresh age
  where
    (warning, breach) = recoveryPointThresholds selected
    age = floor (diffUTCTime now (foldr max point points))

-- | One source's graded recovery point. 'latestPending' is set when the newest
-- point comes from a verified upload that still awaits reviewed ingestion; it
-- counts toward freshness but does not authorize restore.
data RecoveryPointGrade = RecoveryPointGrade
  { objective :: !RecoveryPointObjective
  , freshness :: !BackupFreshness
  , latestPending :: !Bool
  , chainBreak :: !(Maybe Text)
  -- ^ EP-288: set when a point newer than the graded one has a broken chain,
  -- naming the point and the run that breaks it. Such a grade is a breach.
  }
  deriving stock (Eq, Show, Generic)

-- | Grade one source from its verified points (time, awaiting ingestion) and
-- its points whose chain is broken (time, the break's detail). A broken point
-- at least as new as the newest intact one breaches the objective whatever
-- that intact point's age, and the grade names the break (EP-288, IR-56
-- AC-2): the newest recovery point is not restorable.
gradeRecoveryPoints :: RecoveryPointObjective -> UTCTime -> [(UTCTime, Bool)] -> [(UTCTime, Text)] -> RecoveryPointGrade
gradeRecoveryPoints selected now points breaks =
  RecoveryPointGrade
    { objective = selected
    , freshness = case (newestBreak, graded) of
        (Just _, Fresh age) -> Breached age
        (Just _, Deteriorating age) -> Breached age
        _ -> graded
    , latestPending = not (null points) && not (any (\(time, pending) -> time == newest && not pending) points)
    , chainBreak = newestBreak
    }
  where
    graded = backupFreshness selected now (map fst points)
    newest = maximum (map fst points)
    newestBreak = case sortOn (Down . fst) breaks of
      (time, detail) : _ | null points || time >= newest -> Just detail
      _ -> Nothing

renderBackupFreshness :: RecoveryPointGrade -> Text
renderBackupFreshness grade = "Recovery-point freshness: " <> recoveryPointDetail grade

recoveryPointDetail :: RecoveryPointGrade -> Text
recoveryPointDetail (RecoveryPointGrade selected value pending broken) =
  maybe id (\detail text -> text <> "; " <> detail) broken $ case value of
    Fresh age -> "healthy; age=" <> seconds age <> "; objective=" <> name <> pendingNote
    Deteriorating age -> "warning; age=" <> seconds age <> "; " <> name <> " objective at risk" <> pendingNote
    Breached age -> "unhealthy; age=" <> seconds age <> "; " <> name <> " objective breached" <> pendingNote
    NoRecoveryPoint -> "unhealthy; no verified timestamped recovery point; objective=" <> name
    FutureRecoveryPoint -> "unhealthy; recovery point is in the future; verify clock agreement"
  where
    name = recoveryPointObjectiveText selected
    pendingNote = if pending then "; newest point is verified and awaits reviewed ingestion" else ""
    seconds age = T.pack (show age) <> "s"

-- | F92: the newest verified recovery point. Freshness depends only on the
-- newest point, so verify candidates newest-first by their stored time and
-- stop at the first that verifies, instead of downloading every retained
-- backup. A candidate that does not verify is skipped for the next newest.
newestRecoveryPoint :: (Monad m) => [(key, UTCTime)] -> (key -> m (Maybe point)) -> m (Maybe point)
newestRecoveryPoint candidates verify = go (map fst (sortOn (Down . snd) candidates))
  where
    go [] = pure Nothing
    go (key : rest) = verify key >>= maybe (go rest) (pure . Just)
