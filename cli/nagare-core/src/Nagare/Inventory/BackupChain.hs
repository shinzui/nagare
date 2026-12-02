-- | Scheduled recovery points that depend on earlier ones (MasterPlan 40,
-- EP-288). A run is still one archive and one receipt; a version 6 receipt
-- adds a signed link to the run it was taken against. Every rule that walks a
-- chain (grading, retention, ingestion, restore planning) calls
-- 'resolveChain' or 'chainAncestors'; no caller walks links itself.
module Nagare.Inventory.BackupChain
  ( ChainLink (..)
  , ChainRun (..)
  , ChainBreak (..)
  , chainBreakRun
  , chainBreakText
  , resolveChain
  , resolveChainWith
  , chainAncestors
  , fullInterval
  )
where

import Data.Functor.Identity (runIdentity)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (NominalDiffTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.BackupFreshness (RecoveryPointObjective (..))
import Nagare.Resource.Types (ContentDigest)

-- | The @chain@ object of a version 6 receipt payload. A full names itself as
-- 'full' and has no 'base'; an increment names the chain's full, the run it
-- was taken against and the SHA-256 of that run's receipt bytes. 'state' is
-- the digest of what the producer saved for its next increment; only
-- producers read it.
data ChainLink = ChainLink
  { full :: !Text
  , base :: !(Maybe Text)
  , baseReceipt :: !(Maybe ContentDigest)
  , state :: !(Maybe ContentDigest)
  }
  deriving stock (Eq, Show, Generic)

-- | One run as a chain rule sees it: its id (the producer Job's UID), its
-- link ('Nothing' for a version 4 or 5 receipt, a chain of one) and the
-- SHA-256 of its receipt bytes.
data ChainRun = ChainRun
  { run :: !Text
  , link :: !(Maybe ChainLink)
  , receiptDigest :: !ContentDigest
  }
  deriving stock (Eq, Show, Generic)

-- | The first link of a chain that does not hold, naming the run at fault.
data ChainBreak
  = -- | A base that is not among the runs.
    MissingRun !Text
  | -- | A base whose receipt differs from the digest its dependant signed.
    ReceiptMismatch !Text
  | -- | A run that names another full than its dependant, or a full that
    -- does not name itself.
    FullMismatch !Text
  | -- | A run reached twice.
    ChainCycle !Text
  deriving stock (Eq, Show)

chainBreakRun :: ChainBreak -> Text
chainBreakRun = \case
  MissingRun run' -> run'
  ReceiptMismatch run' -> run'
  FullMismatch run' -> run'
  ChainCycle run' -> run'

-- | The status detail for a point whose chain is broken.
chainBreakText :: Text -> ChainBreak -> Text
chainBreakText point = \case
  MissingRun missing -> "point " <> point <> " depends on missing run " <> missing
  ReceiptMismatch altered -> "point " <> point <> " depends on run " <> altered <> ", whose receipt differs from the one its dependant signed"
  FullMismatch other -> "point " <> point <> " depends on run " <> other <> ", which belongs to another chain"
  ChainCycle looped -> "point " <> point <> " has a chain that reaches run " <> looped <> " twice"

-- | The runs from the full to the named run, oldest first, or the first link
-- that does not hold. A run without a link is a chain of one.
resolveChain :: Map Text ChainRun -> Text -> Either ChainBreak [ChainRun]
resolveChain runs target = case Map.lookup target runs of
  Nothing -> Left (MissingRun target)
  Just start -> runIdentity (resolveChainWith (pure . (`Map.lookup` runs)) start)

-- | 'resolveChain' from a known run, finding each base with @lookupRun@ only
-- when the walk reaches it, so a caller reads no more receipts than the chain
-- has. 'Nothing' from @lookupRun@ is a missing run.
resolveChainWith :: (Monad m) => (Text -> m (Maybe ChainRun)) -> ChainRun -> m (Either ChainBreak [ChainRun])
resolveChainWith lookupRun start = walk (Set.singleton (start ^. #run)) [start] start
  where
    walk seen acc current = case current ^. #link of
      Nothing -> pure (Right acc)
      Just chained -> case chained ^. #base of
        Nothing
          | chained ^. #full == current ^. #run -> pure (Right acc)
          | otherwise -> pure (Left (FullMismatch (current ^. #run)))
        Just baseRun
          | Set.member baseRun seen -> pure (Left (ChainCycle baseRun))
          | otherwise ->
              lookupRun baseRun >>= \case
                Nothing -> pure (Left (MissingRun baseRun))
                Just found
                  | Just (found ^. #receiptDigest) /= chained ^. #baseReceipt -> pure (Left (ReceiptMismatch baseRun))
                  | fmap (^. #full) (found ^. #link) /= Just (chained ^. #full) -> pure (Left (FullMismatch baseRun))
                  | otherwise -> walk (Set.insert baseRun seen) (found : acc) found

-- | Every run a selected run depends on, transitively, given each run's base.
-- The selected runs themselves are included.
chainAncestors :: (Ord key) => Map key key -> Set key -> Set key
chainAncestors bases = go Set.empty . Set.toList
  where
    go seen [] = seen
    go seen (next : rest)
      | Set.member next seen = go seen rest
      | otherwise = go (Set.insert next seen) (maybe rest (: rest) (Map.lookup next bases))

-- | How old a chain's full may be before the producer takes a new one: one
-- day under the hourly objective, seven under daily. The release fixes it, as
-- ADR 28's amendment fixed the retention policy.
fullInterval :: RecoveryPointObjective -> NominalDiffTime
fullInterval = \case
  HourlyRecoveryPoint -> day
  DailyRecoveryPoint -> 7 * day
  where
    day = 24 * 3600
