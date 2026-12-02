-- | The accepted runs a restore from a PostgreSQL chain point needs (EP-289
-- M4). The selected run and every base it depends on must be accepted
-- scheduled runs of the same source and the same incarnation, stored as
-- @databases/NAME/RUN.pgchain.tar@ at exact versions, and form one chain
-- that 'resolveChain' walks from the full to the selected run.
module Nagare.Inventory.ChainRestore
  ( chainedRun
  , chainFormat
  , chainRestoreLinks
  , evidenceChainLinks
  )
where

import Control.Monad (forM)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.Cluster.GcsJob (StoreBackend, storeObjectUrl)
import Nagare.Database.Backup.ClickHouseChain (chChainFormat)
import Nagare.Database.Backup.PostgresChain (pgChainFormat)
import Nagare.Database.ChainRestore (ChainRestoreLink (..))
import Nagare.Dsl.Database (Engine (..))
import Nagare.Dsl.Prelude
import Nagare.Inventory.Backup (ScheduledBackupReceipt (..))
import Nagare.Inventory.BackupChain (chainBreakText, resolveChain)
import Nagare.Inventory.ScheduledReceipt (ScheduledReceiptEvidence (..), acceptedChainRun, receiptChainRun)
import Nagare.Resource.Inventory (ScopeDeclaration, scopeOverrides)
import Nagare.Resource.Types (digestText, mkContentDigest, physicalIdentityText)

-- | Whether an accepted scheduled run was ingested from a chain receipt.
chainedRun :: ScopeDeclaration -> Bool
chainedRun = Map.member "scheduled.backup.chain.full" . scopeOverrides

-- | The archive format of an engine's chain points: PostgreSQL's base
-- backups (EP-289) and ClickHouse's native backups (EP-291).
chainFormat :: Engine -> Either Text Text
chainFormat = \case
  Postgres -> Right pgChainFormat
  ClickHouse -> Right chChainFormat
  Redis -> Left "a Redis server has no chain points"

-- | The links to restore, oldest first: the bases' accepted scopes as given
-- (the restore command has checked each one's stored receipt and ingestion
-- readback) and then the selected run. Refuses unless they are exactly the selected run's chain,
-- each of the database's source scope and incarnation, at the chain address
-- with exact versions. Each link pins its accepted object and receipt.
chainRestoreLinks :: Text -> StoreBackend -> Text -> Text -> [ScopeDeclaration] -> ScopeDeclaration -> Either Text [ChainRestoreLink]
chainRestoreLinks format backend keyPrefix sourceScope bases selected = do
  let scopes = bases <> [selected]
  unless (all chainedRun scopes) (Left "a chain restore names a run that is not part of a chain")
  runs <- traverse (maybe (Left "an accepted chain run has malformed chain attributes") Right . acceptedChainRun) scopes
  let byRun = Map.fromList [(r ^. #run, r) | r <- runs]
  selectedRun <- maybe (Left "the selected run has no id") Right (lastMaybe runs)
  resolved <- first (chainBreakText (selectedRun ^. #run)) (resolveChain byRun (selectedRun ^. #run))
  unless
    (map (^. #run) resolved == map (^. #run) runs && Map.size byRun == length runs)
    (Left "the accepted bases are not exactly the selected run's chain")
  let incarnation s = (field s "scheduled.backup.source.statefulset.uid", field s "scheduled.backup.source.pvc.uid")
  unless
    (all ((== incarnation selected) . incarnation) scopes && isJust (fst (incarnation selected)) && isJust (snd (incarnation selected)))
    (Left "the chain's runs were taken from different incarnations of the database")
  traverse link scopes
  where
    field s key = Map.lookup key (scopeOverrides s)
    lastMaybe xs = if null xs then Nothing else Just (last xs)
    link s = do
      let required key = maybe (Left ("accepted chain run lacks " <> key)) Right (field s key)
      owner <- required "scheduled.backup.source.scope"
      unless (owner == sourceScope) (Left "a chain run belongs to another database scope")
      run' <- required "scheduled.backup.id"
      objectUrl' <- required "scheduled.backup.object"
      receiptUrl' <- required "scheduled.backup.receipt"
      objectVersion' <- required "scheduled.backup.object.version"
      receiptVersion' <- required "scheduled.backup.receipt.version"
      objectSha <- required "scheduled.backup.object.sha256"
      receiptDigest <- required "scheduled.backup.receipt.digest"
      unless
        ( objectUrl' == storeObjectUrl backend (keyPrefix <> run' <> "." <> format)
            && receiptUrl' == objectUrl' <> ".receipt.json"
            && all (not . T.null) [objectVersion', receiptVersion', objectSha]
        )
        (Left "a chain run has another address or lacks exact versions")
      receiptSha <- digestText <$> mkContentDigest receiptDigest
      pure
        ChainRestoreLink
          { run = run'
          , objectUrl = objectUrl'
          , objectVersion = objectVersion'
          , objectSha256 = objectSha
          , receiptUrl = receiptUrl'
          , receiptVersion = receiptVersion'
          , receiptSha256 = receiptSha
          }

-- | The links of a chain point verified with an escrowed key (a rebuild
-- restore, EP-289 M5), oldest first: the bases' evidence as given, then the
-- selected run's. Refuses unless they are exactly its chain, each stored at
-- the database's chain address.
evidenceChainLinks :: Text -> StoreBackend -> Text -> [ScheduledReceiptEvidence] -> ScheduledReceiptEvidence -> Either Text [ChainRestoreLink]
evidenceChainLinks format backend keyPrefix bases selected = do
  let evidence = bases <> [selected]
      runs = map receiptChainRun evidence
      byRun = Map.fromList [(r ^. #run, r) | r <- runs]
      selectedRun = receiptChainRun selected
  unless (isJust (scheduledChain (scheduledReceipt selected))) (Left "the recovery point is not part of a chain")
  resolved <- first (chainBreakText (selectedRun ^. #run)) (resolveChain byRun (selectedRun ^. #run))
  unless
    (map (^. #run) resolved == map (^. #run) runs && Map.size byRun == length runs)
    (Left "the verified bases are not exactly the recovery point's chain")
  forM evidence $ \one -> do
    let receipt = scheduledReceipt one
        run' = physicalIdentityText (scheduledJobUid receipt)
        objectUrl' = scheduledObjectAddress receipt
    unless
      (objectUrl' == storeObjectUrl backend (keyPrefix <> run' <> "." <> format))
      (Left "a chain run is not stored at this database's chain address")
    pure
      ChainRestoreLink
        { run = run'
        , objectUrl = objectUrl'
        , objectVersion = scheduledObjectVersion one
        , objectSha256 = scheduledSha256 receipt
        , receiptUrl = objectUrl' <> ".receipt.json"
        , receiptVersion = scheduledReceiptVersion one
        , receiptSha256 = digestText (scheduledReceiptDigest one)
        }
