{-# LANGUAGE OverloadedStrings #-}

-- | Which due runs a collection cycle takes (EP-297), decided from the
-- listing and the turns the state remembers; nothing here reads a store.
--
-- Each schedule's newest untried run is its current one. A cycle takes the
-- current runs of the schedules not yet served in the round, then those of
-- the others, then older untried runs and due retries by turns, those larger
-- than the whole byte budget last: they cannot share a cycle, so ahead of the
-- others they would only take up its places. A run that
-- cannot fit beside the others is given the next cycle's first archive slot,
-- but only once every schedule's current run had its turn, and never two
-- cycles in a row. So a backlog or a failing archive delays a small current
-- run by one cycle, and a large archive still gets through.
module Nagare.Events.BackupCollector.Selection
  ( DueRun (..)
  , runKey
  , CyclePlan (..)
  , planCycle
  , Admission (..)
  , admit
  , nextTurns
  )
where

import Data.Generics.Labels ()
import Data.List (find, partition, sortOn)
import Data.Map.Strict qualified as Map
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude
import Nagare.Events.BackupCollector.State (Reservation (..), Turns (..))
import Nagare.Events.Source (StoredVersion)

-- | A complete run whose turn may come this cycle.
data DueRun = DueRun
  { schedule :: !Text
  , receipt :: !StoredVersion
  , archive :: !StoredVersion
  , modified :: !UTCTime
  -- ^ The provider's time for the receipt version.
  , size :: !Integer
  -- ^ The archive's listed size.
  , retryAt :: !(Maybe UTCTime)
  -- ^ When a run that failed before became due; 'Nothing' for an untried one.
  }
  deriving stock (Eq, Show, Generic)

-- | The runs a cycle looks at.
data CyclePlan = CyclePlan
  { first' :: !(Maybe DueRun)
  -- ^ The run the last cycle reserved the first archive slot for.
  , order :: ![DueRun]
  -- ^ The others whose receipts to check, in order of precedence.
  , currents :: ![DueRun]
  -- ^ Every schedule's current run, whether it is in 'order' or not.
  }
  deriving stock (Eq, Show, Generic)

-- | At most @limit@ runs, the reserved one included. @budget@ is the bytes of
-- archives a cycle reads.
planCycle :: Int -> Integer -> Turns -> [DueRun] -> CyclePlan
planCycle limit budget turns due =
  CyclePlan
    { first' = reservedRun
    , order = take (max 1 limit - length reservedRun) (unserved <> again <> rest)
    , currents = currents'
    }
  where
    reservedRun = turns ^. #reserved >>= \wanted -> find (\run -> run ^. #schedule == wanted ^. #schedule && run ^. #receipt == wanted ^. #receipt && run ^. #archive == wanted ^. #archive) due
    others = filter ((/= reservedRun) . Just) due
    (untried, retries) = partition (isNothing . (^. #retryAt)) others
    currents' = Map.elems (Map.fromListWith newer [(run ^. #schedule, run) | run <- untried])
    newer left right = if age left >= age right then left else right
    (served', unserved) = partition ((`elem` turns ^. #served) . (^. #schedule)) currents'
    again = sortOn (\run -> lookup (run ^. #schedule) (zip (turns ^. #served) [0 :: Int ..])) served'
    currentKeys = Set.fromList (map runKey currents')
    older = sortOn age [run | run <- untried, Set.notMember (runKey run) currentKeys]
    waiting = sortOn (\run -> (run ^. #retryAt, age run)) retries
    rest = shareable <> tooLarge
    (shareable, tooLarge) = partition ((<= budget) . (^. #size)) (if turns ^. #retriesFirst then interleave waiting older else interleave older waiting)
    age run = (run ^. #modified, run ^. #receipt)

-- | A run's identity: its schedule and its receipt's exact version.
runKey :: DueRun -> (Text, StoredVersion)
runKey run = (run ^. #schedule, run ^. #receipt)

interleave :: [a] -> [a] -> [a]
interleave (left : lefts) rights = left : interleave rights lefts
interleave [] rights = rights

-- | The archives a cycle reads, in the order their receipts were checked.
data Admission = Admission
  { admitted :: ![DueRun]
  , alone :: !(Maybe DueRun)
  -- ^ The run admitted past the byte budget, as the cycle's only archive.
  }
  deriving stock (Eq, Show, Generic)

-- | Every checked run that fits what is left of @budget@, passing over those
-- that do not. A run larger than the whole budget is admitted only when
-- nothing else is.
admit :: Integer -> Turns -> [DueRun] -> Admission
admit budget turns checked = case fitting budget checked of
  [] | Just run <- nextAlone turns checked -> Admission [run] (Just run)
  kept -> Admission kept Nothing
  where
    fitting _ [] = []
    fitting left (run : later)
      | run ^. #size <= left = run : fitting (left - run ^. #size) later
      | otherwise = fitting left later

-- | The next run to be given an archive slot of its own: schedules take
-- turns, first with their newest untried run and then with the retry due
-- longest.
nextAlone :: Turns -> [DueRun] -> Maybe DueRun
nextAlone turns runs = snd <$> (find ((> turns ^. #lastReserved) . Just . fst) turnOrder <|> find (const True) turnOrder)
  where
    turnOrder = Map.toAscList (Map.fromListWith preferred [(slotOf run, run) | run <- runs])
    preferred left right = if rank left <= rank right then left else right
    rank run = (run ^. #retryAt, Down (run ^. #modified, run ^. #receipt))

slotOf :: DueRun -> (Bool, Text)
slotOf run = (isJust (run ^. #retryAt), run ^. #schedule)

-- | The turns after a cycle. @handled@ are the runs it finished with: refused
-- from their receipt, or their archive admitted. @examined@ are those whose
-- receipt it looked at, the reserved one aside.
nextTurns :: Integer -> Turns -> CyclePlan -> [DueRun] -> Set (Text, StoredVersion) -> Maybe DueRun -> [DueRun] -> Turns
nextTurns _ turns _ _ _ _ [] = turns
nextTurns budget turns plan examined handled alone' due =
  Turns
    { served = served'
    , reserved = (\run -> Reservation (run ^. #schedule) (run ^. #receipt) (run ^. #archive)) <$> reservation
    , lastReserved = (slotOf <$> (reservation <|> alone')) <|> turns ^. #lastReserved
    , retriesFirst = if bothWaited then not (turns ^. #retriesFirst) else turns ^. #retriesFirst
    }
  where
    examinedKeys = Set.fromList (map runKey examined)
    currentKeys = Set.fromList (map runKey (plan ^. #currents))
    done run = Set.member (runKey run) handled
    reservedLabel = maybe [] (\run -> [run ^. #schedule]) (plan ^. #first')
    before = filter (`notElem` reservedLabel) (turns ^. #served) <> reservedLabel
    -- A current run past the whole budget has had its turn once looked at:
    -- it waits for an archive slot of its own.
    hadTurn run = done run || (run ^. #size > budget && Set.member (runKey run) examinedKeys)
    (again, unserved) = partition ((`elem` before) . (^. #schedule)) (plan ^. #currents)
    turnsTaken = [run ^. #schedule | run <- examined, Set.member (runKey run) currentKeys, hadTurn run]
    roundOver = all hadTurn unserved
    served'
      | not roundOver = before <> filter (`notElem` before) turnsTaken
      | null newRound && not (null again) = before
      | all hadTurn again && null reservedLabel = []
      | otherwise = filter (`notElem` reservedLabel) newRound <> reservedLabel
    -- Schedules served a second time belong to the next round.
    newRound = [run ^. #schedule | run <- again, hadTurn run]
    restExamined = [run | run <- examined, Set.notMember (runKey run) currentKeys]
    reservation
      | isJust (plan ^. #first') || not roundOver = Nothing
      | otherwise = nextAlone (turns & #lastReserved %~ ((slotOf <$> alone') <|>)) (filter mayReserve due)
    mayReserve run =
      not (done run)
        && (run ^. #size > budget || Set.member (runKey run) examinedKeys || null restExamined)
    bothWaited = not (null restExamined) && any untriedRest due && any (isJust . (^. #retryAt)) due
    untriedRest run = isNothing (run ^. #retryAt) && Set.notMember (runKey run) currentKeys
