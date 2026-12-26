-- | EP-299 M4: what @storage snapshots --backend csi@ prints. Pure over accepted scopes
-- and their recorded evidence.
module Nagare.Storage.CsiList
  ( CsiSnapshotRow (..)
  , csiSnapshotRows
  , formatCsiSnapshots
  )
where

import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Time (UTCTime, diffUTCTime)
import Data.Time.Format (defaultTimeLocale, parseTimeM)
import Nagare.Dsl.Prelude
import Nagare.Inventory.CsiEvidence (SnapshotRecord, wholeGibibytes)
import Nagare.Inventory.CsiPin (pinHeld, pinsOf)
import Nagare.Inventory.CsiScopes (isCsiRestoreScope, isCsiSnapshotScope)
import Nagare.Inventory.CsiSnapshot (SnapshotExpiry (ExpiresAt), parseExpiry, scopePruned)
import Nagare.Resource.Inventory (ScopeDeclaration, scopeId, scopeOverrides)
import Nagare.Resource.Types (ScopeId, scopeIdText)

data CsiSnapshotRow = CsiSnapshotRow
  { snapshotId :: !Text
  , status :: !Text
  , age :: !Text
  , expiry :: !Text
  , size :: !Text
  , restores :: ![Text]
  }
  deriving stock (Eq, Show, Generic)

-- | One application volume's snapshots, by the fields each scope recorded.
csiSnapshotRows :: UTCTime -> (Text, Text, Text) -> Map ScopeId (ScopeDeclaration, Maybe SnapshotRecord) -> [CsiSnapshotRow]
csiSnapshotRows now (namespace, app, volume) scopes =
  [ CsiSnapshotRow
      { snapshotId = field scope "id"
      , status = state
      , age = maybe "-" elapsed created
      , expiry = field scope "expiry" <> (if expired then " (expired)" else "")
      , size = maybe "-" (wholeGibibytes . (^. #snapshot . #restoreBytes)) recorded
      , restores = [scopeIdText (scopeId other) | (other, _) <- Map.elems scopes, isCsiRestoreScope (scopeId other), Map.lookup "csi-restore.snapshot.scope" (scopeOverrides other) == Just (scopeIdText owner)]
      }
  | (owner, (scope, recorded)) <- Map.toAscList scopes
  , isCsiSnapshotScope owner
  , (field scope "namespace", field scope "app", field scope "volume") == (namespace, app, volume)
  , let state
          | scopePruned scope = "pruned"
          | any pinHeld (pinsOf owner (fst <$> Map.elems scopes)) = "pinned"
          | isJust recorded = "ready"
          | otherwise = "unfinished"
        created = ((^. #snapshot . #createdAt) <$> recorded) <|> Map.lookup "csi-snapshot.removed.created" (scopeOverrides scope)
        expired = case parseExpiry (field scope "expiry") of
          Right (ExpiresAt time) -> now >= time
          _ -> False
  ]
  where
    field scope name = Map.findWithDefault "-" ("csi-snapshot." <> name) (scopeOverrides scope)
    elapsed text = case parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%S%QZ" (T.unpack text) of
      Nothing -> "-"
      Just time ->
        let hours = max 0 (floor (diffUTCTime now time / 3600)) :: Int
         in if hours < 48 then T.pack (show hours) <> "h" else T.pack (show (hours `div` 24)) <> "d"

formatCsiSnapshots :: [CsiSnapshotRow] -> Text
formatCsiSnapshots = \case
  [] -> "No CSI snapshots of this volume.\n"
  rows -> T.unlines (map line (["ID", "STATUS", "AGE", "EXPIRES", "RESTORE-SIZE", "RESTORES"] : map cells rows))
  where
    cells row = [row ^. #snapshotId, row ^. #status, row ^. #age, row ^. #expiry, row ^. #size, if null (row ^. #restores) then "-" else T.intercalate "," (row ^. #restores)]
    line values = T.stripEnd (T.concat (zipWith pad [22, 12, 6, 32, 14, 0] values))
    pad width text = text <> T.replicate (max 1 (width - T.length text)) " "
