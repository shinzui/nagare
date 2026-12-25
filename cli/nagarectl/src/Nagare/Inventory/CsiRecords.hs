-- | EP-299 M4: where disk bindings are kept, and when they are believed.
--
-- A claim's first binding is one write-once record under the claim's UID: Kubernetes never
-- rebinds a claim, so a second, different binding is a substitution and conflicts.
--
-- What a snapshot or a restore proved is a document whose digest is the operation's
-- journalled completion. The bytes alone authorize nothing: a document is believed only
-- once the journal holds its digest as the completion of the operation it names. An attempt
-- that stopped before that leaves its document behind, so each object has numbered slots.
module Nagare.Inventory.CsiRecords
  ( CsiRecords (..)
  , storedCsiRecords
  , encodeCompletion
  )
where

import Data.Aeson
import Data.Aeson.Types (parseEither)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe)
import Data.Text qualified as T
import Data.Traversable (for)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.CsiEvidence (ClaimBinding, RestoreRecord, SnapshotRecord)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Journal (JournalEvent (..), OperationId, OperationState (Completed), decodeJournalEvent)
import Nagare.Inventory.Store
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

data CsiRecords = CsiRecords
  { incarnationOf :: !(ResourceId -> IO (Either Text (Maybe PhysicalIdentity)))
  -- ^ The accepted incarnation of a member.
  , claimBinding :: !(Text -> IO (Either Text (Maybe ClaimBinding)))
  , recordClaim :: !(ClaimBinding -> IO (Either Text ()))
  , snapshotRecord :: !(Text -> IO (Either Text (Maybe SnapshotRecord)))
  , restoreRecord :: !(Text -> IO (Either Text (Maybe RestoreRecord)))
  -- ^ By the restore Job's UID.
  , publishCompletion :: !(Text -> ByteString -> IO (Either Text ContentDigest))
  }
  deriving stock (Generic)

-- | An operation's own proof with what it proved of the cloud, for the object it wrote.
encodeCompletion :: (ToJSON a) => OperationId -> Text -> ContentDigest -> a -> Either Text ByteString
encodeCompletion operation uid proof found =
  canonicalValue (object ["version" .= (1 :: Int), "operation" .= operation, "uid" .= uid, "proof" .= proof, "record" .= found])

storedCsiRecords :: InventoryStore -> CsiRecords
storedCsiRecords store =
  CsiRecords
    { incarnationOf = \resource -> shown (readHead store) <&> fmap (>>= Map.lookup resource . headIncarnations)
    , claimBinding = \uid -> (>>= traverse decodeClaim) <$> shown (readObject store (claimKey uid))
    , recordClaim = \binding -> case canonicalValue (object ["version" .= (1 :: Int), "record" .= binding]) of
        Left reason -> pure (Left reason)
        Right bytes ->
          publishIfAbsent store (claimKey (binding ^. #claimUid)) bytes <&> \case
            Right _ -> Right ()
            Left reason -> Left ("the claim's first disk binding could not be recorded: " <> T.pack (show reason))
    , snapshotRecord = completed
    , restoreRecord = completed
    , publishCompletion = \uid bytes ->
        let publish slot = do
              held <- shown (readObject store (completionKey uid slot))
              case held of
                Left reason -> pure (Left reason)
                Right (Just found) | found /= bytes -> publish (slot + 1)
                Right _ -> shown (publishIfAbsent store (completionKey uid slot) bytes)
         in publish (1 :: Int)
    }
  where
    shown :: (Show e) => IO (Either e a) -> IO (Either Text a)
    shown = fmap (first (("the inventory store: " <>) . T.pack . show))
    claimKey uid = "csi/claims/" <> T.unpack uid <> ".json"
    completionKey uid slot = "csi/completions/" <> T.unpack uid <> "/" <> show slot <> ".json"
    decodeClaim bytes = decoding bytes $ \root -> do
      version <- root .: "version"
      unless (version == (1 :: Int)) (fail "unsupported version")
      root .: "record"
    decoding bytes parser = first (("a recorded disk binding did not decode: " <>) . T.pack) (eitherDecodeStrict bytes >>= parseEither (withObject "record" parser))
    slots uid slot =
      shown (readObject store (completionKey uid slot)) >>= \case
        Left reason -> pure (Left reason)
        Right Nothing -> pure (Right [])
        Right (Just bytes) -> fmap (bytes :) <$> slots uid (slot + 1 :: Int)
    -- The journal is read only once a document exists.
    completed :: (FromJSON a) => Text -> IO (Either Text (Maybe a))
    completed uid =
      slots uid 1 >>= \case
        Left reason -> pure (Left reason)
        Right [] -> pure (Right Nothing)
        Right documents -> do
          headValue <- shown (readHead store)
          events <- case headValue of
            Right (Just found) -> (>>= traverse decodeJournalEvent) <$> shown (readJournalPrefix store (headSequence found))
            Right Nothing -> pure (Right [])
            Left reason -> pure (Left reason)
          pure $ do
            finished <- events <&> \found -> [(digest, operation) | event <- found, Completed digest <- [eventState event], Just operation <- [eventOperation event]]
            let believed = [bytes | (digest, _) <- reverse finished, bytes <- documents, contentDigest bytes == digest]
            for (listToMaybe believed) $ \bytes ->
              decoding bytes $ \root -> do
                version <- root .: "version"
                named <- root .: "uid"
                operation <- root .: "operation"
                unless (version == (1 :: Int)) (fail "unsupported version")
                unless (named == uid && (contentDigest bytes, operation) `elem` finished) (fail "it names another object or operation")
                root .: "record"
