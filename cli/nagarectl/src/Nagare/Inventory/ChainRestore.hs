-- | The accepted runs a restore from a PostgreSQL chain point needs (EP-289
-- M4). The selected run and every base it depends on must be accepted
-- scheduled runs of the same source and the same incarnation, stored as
-- @databases/NAME/RUN.pgchain.tar@ at exact versions, and form one chain
-- that 'resolveChain' walks from the full to the selected run.
module Nagare.Inventory.ChainRestore
  ( chainedRun
  , chainRestoreLinks
  )
where

import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.Cluster.GcsJob (StoreBackend, storeObjectUrl)
import Nagare.Database.Backup.PostgresChain (pgChainFormat)
import Nagare.Database.ChainRestore (ChainRestoreLink (..))
import Nagare.Dsl.Prelude
import Nagare.Inventory.BackupChain (chainBreakText, resolveChain)
import Nagare.Inventory.ScheduledReceipt (acceptedChainRun)
import Nagare.Resource.Inventory (ScopeDeclaration, scopeOverrides)
import Nagare.Resource.Types (digestText, mkContentDigest)

-- | Whether an accepted scheduled run was ingested from a chain receipt.
chainedRun :: ScopeDeclaration -> Bool
chainedRun = Map.member "scheduled.backup.chain.full" . scopeOverrides

-- | The links to restore, oldest first: the bases' accepted scopes as given
-- (the restore command has checked each one's stored receipt and ingestion
-- readback) and then the selected run. Refuses unless they are exactly the selected run's chain,
-- each of the database's source scope and incarnation, at the chain address
-- with exact versions. Each link pins its accepted object and receipt.
chainRestoreLinks :: StoreBackend -> Text -> Text -> [ScopeDeclaration] -> ScopeDeclaration -> Either Text [ChainRestoreLink]
chainRestoreLinks backend database sourceScope bases selected = do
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
        ( objectUrl' == storeObjectUrl backend ("databases/" <> database <> "/" <> run' <> "." <> pgChainFormat)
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
