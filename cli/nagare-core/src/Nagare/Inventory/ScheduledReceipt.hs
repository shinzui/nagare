-- | Read and verify both exact provider versions of one scheduled receipt.
-- The result is candidate evidence for a later reviewed ingestion operation;
-- it does not write accepted history or authorize restore by itself.
module Nagare.Inventory.ScheduledReceipt
  ( ScheduledReceiptEvidence (..)
  , inspectScheduledReceipt
  , ListedRun (..)
  , CheckedReceipt
  , ReceiptProblem (..)
  , checkScheduledReceiptAt
  , ArchiveProblem (..)
  , verifyCheckedArchiveAt
  , verifyAcceptedScheduledReceipt
  , verifyAcceptedScheduledReceiptPoint
  , classifyScheduledListingKeys
  , acceptedChainRun
  , receiptChainRun
  , listedChainRun
  )
where

import Crypto.Hash (Digest, SHA256, hashlazy)
import Data.Aeson (Value (..), eitherDecodeStrict)
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.Generics.Labels ()
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Time.Format (defaultTimeLocale, parseTimeM)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Backup
  ( ScheduledBackupReceipt (..)
  , ScheduledReceiptExpectation (..)
  , parseScheduledBackupReceipt
  )
import Nagare.Inventory.BackupChain (ChainLink (..), ChainRun (..))
import Nagare.Inventory.BackupReceipt (ReceiptRefusal (..), authenticatedReceiptChain, authenticatedReceiptMetadata, checkScheduledBackupReceipt, receiptRefusalText)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.ScheduledStore (ObjectDigest (..), ObjectReader (..), StoredObject (..))
import Nagare.Resource.Inventory (ScopeDeclaration, scopeOverrides)
import Nagare.Resource.Types (ContentDigest, mkContentDigest, physicalIdentityText)
import System.Directory (getFileSize)
import System.IO.Temp (withSystemTempDirectory)

-- | Accepted runs use their immutable object addresses; a later schedule may
-- change the format suffix. New runs must still match the current schedule.
-- A second key for an accepted run is left unresolved rather than silently
-- borrowing the accepted pair's status.
classifyScheduledListingKeys ::
  Text ->
  Text ->
  Text ->
  Map.Map Text ScopeDeclaration ->
  [Text] ->
  ([(Text, Bool)], [Text])
classifyScheduledListingKeys bucketPrefix keyPrefix currentFormat accepted keys =
  ( [ (selected, isObject)
    | key <- keys
    , Just (selected, isObject) <- [classify key]
    ]
  , [key | key <- keys, classify key == Nothing]
  )
  where
    pinned =
      [ (key, (selected, isObject))
      | (selected, scope) <- Map.toList accepted
      , (field, isObject) <-
          [ ("scheduled.backup.object", True)
          , ("scheduled.backup.receipt", False)
          ]
      , Just address <- [Map.lookup field (scopeOverrides scope)]
      , Just key <- [T.stripPrefix bucketPrefix address]
      , keyPrefix `T.isPrefixOf` key
      ]
    classify key = case [part | (address, part) <- pinned, address == key] of
      [part] -> Just part
      [] -> do
        suffix <- T.stripPrefix keyPrefix key
        let objectSuffix = "." <> currentFormat
            receiptSuffix = objectSuffix <> ".receipt.json"
            parsed = case T.stripSuffix receiptSuffix suffix of
              Just selected -> Just (selected, False)
              Nothing ->
                fmap
                  (\selected -> (selected, True))
                  (T.stripSuffix objectSuffix suffix)
        part@(selected, _) <- parsed
        if Map.member selected accepted then Nothing else Just part
      _ -> Nothing

data ScheduledReceiptEvidence = ScheduledReceiptEvidence
  { scheduledReceipt :: !ScheduledBackupReceipt
  , scheduledObjectVersion :: !Text
  , scheduledReceiptVersion :: !Text
  , scheduledObjectLength :: !Integer
  , scheduledReceiptLength :: !Integer
  , scheduledReceiptDigest :: !ContentDigest
  }
  deriving stock (Eq, Show)

inspectScheduledReceipt ::
  ObjectReader ->
  ScheduledReceiptExpectation ->
  Text ->
  Text ->
  IO (Either Text ScheduledReceiptEvidence)
inspectScheduledReceipt reader expectation backupId signingKey =
  withSystemTempDirectory "nagare-scheduled-receipt" $ \scratch -> do
    let objectAddress =
          scheduledObjectPrefix expectation
            <> backupId
            <> "."
            <> scheduledFormat expectation
        receiptAddress = objectAddress <> ".receipt.json"
        receiptFile = scratch <> "/receipt"
        exactReceiptFile = scratch <> "/receipt-exact"
        objectFile = scratch <> "/object"
        exactObjectFile = scratch <> "/object-exact"
        readOne address version path = readObjectToFile reader address version path
    currentReceipt <- readOne receiptAddress Nothing receiptFile
    case currentReceipt of
      Left reason -> pure (Left reason)
      Right receiptInfo -> do
        exactReceipt <-
          readOne
            receiptAddress
            (Just (storedVersion receiptInfo))
            exactReceiptFile
        case exactReceipt of
          Left reason -> pure (Left reason)
          Right exactReceiptInfo -> do
            receiptBytes <- BS.readFile receiptFile
            exactBytes <- BS.readFile exactReceiptFile
            receiptLength <- getFileSize receiptFile
            if receiptInfo /= exactReceiptInfo
              || receiptBytes /= exactBytes
              || receiptLength /= storedLength receiptInfo
              then pure (Left "scheduled receipt version or bytes changed during inspection")
              else case parseScheduledBackupReceipt
                expectation
                receiptAddress
                signingKey
                receiptBytes of
                Left reason -> pure (Left reason)
                Right checked
                  | scheduledObjectAddress checked /= objectAddress ->
                      pure (Left "scheduled receipt addresses another backup object")
                Right checked -> do
                  currentObject <- readOne objectAddress Nothing objectFile
                  case currentObject of
                    Left reason -> pure (Left reason)
                    Right objectInfo -> do
                      exactObject <-
                        readOne
                          objectAddress
                          (Just (storedVersion objectInfo))
                          exactObjectFile
                      case exactObject of
                        Left reason -> pure (Left reason)
                        Right exactObjectInfo -> do
                          objectLength <- getFileSize objectFile
                          exactLength <- getFileSize exactObjectFile
                          objectHash <- sha256File objectFile
                          exactHash <- sha256File exactObjectFile
                          pure $
                            if objectInfo /= exactObjectInfo
                              || objectLength /= storedLength objectInfo
                              || exactLength /= objectLength
                              || objectHash /= exactHash
                              || objectHash /= scheduledSha256 checked
                              then Left "scheduled backup version, length, or checksum changed"
                              else
                                Right
                                  ScheduledReceiptEvidence
                                    { scheduledReceipt = checked
                                    , scheduledObjectVersion = storedVersion objectInfo
                                    , scheduledReceiptVersion = storedVersion receiptInfo
                                    , scheduledObjectLength = objectLength
                                    , scheduledReceiptLength = receiptLength
                                    , scheduledReceiptDigest = contentDigest receiptBytes
                                    }

-- | One run as a listing names it: its archive's address and the exact
-- versions of the archive and of the receipt beside it.
data ListedRun = ListedRun
  { run :: !Text
  , objectAddress :: !Text
  , objectVersion :: !Text
  , receiptVersion :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | A receipt authenticated and matched to an accepted schedule revision,
-- whose archive has not been read. The constructor stays private: only
-- 'checkScheduledReceiptAt' makes one.
data CheckedReceipt = CheckedReceipt
  { receipt :: !ScheduledBackupReceipt
  , listed :: !ListedRun
  , receiptLength :: !Integer
  , receiptDigest :: !ContentDigest
  }
  deriving stock (Eq, Show, Generic)

-- | Why a listed receipt vouches for no archive.
data ReceiptProblem
  = -- | The receipt could not be read; the store's reason.
    ReceiptUnreadable !Text
  | -- | It was read and is not a valid receipt of this run and source.
    ReceiptRefused !Text
  | -- | It is authentic, but names an accepted schedule revision whose
    -- metadata is not its own. No later evidence can change that.
    MetadataContradicted !Text
  | -- | It is authentic, but no accepted revision has its metadata. A
    -- revision accepted later may.
    MetadataUnresolved !Text
  deriving stock (Eq, Show)

-- | Read a listed run's receipt once, at its exact version, and match its
-- bytes against every accepted revision that writes the listed address. No
-- archive byte is read.
checkScheduledReceiptAt ::
  (Text -> Text -> FilePath -> IO (Either Text StoredObject)) ->
  [ScheduledReceiptExpectation] ->
  Text ->
  ListedRun ->
  IO (Either ReceiptProblem CheckedReceipt)
checkScheduledReceiptAt readAt expectations signingKey listed' =
  withSystemTempDirectory "nagare-scheduled-receipt" $ \scratch -> do
    let path = scratch <> "/receipt"
    receiptRead <- readAt receiptAddress (listed' ^. #receiptVersion) path
    case receiptRead of
      Left reason -> pure (Left (ReceiptUnreadable reason))
      Right info -> do
        bytes <- BS.readFile path
        let size = toInteger (BS.length bytes)
        pure $
          if storedVersion info /= listed' ^. #receiptVersion || storedLength info /= size
            then Left (ReceiptRefused "scheduled receipt version or length differs from the listing")
            else (\found -> CheckedReceipt found listed' size (contentDigest bytes)) <$> match bytes
  where
    receiptAddress = listed' ^. #objectAddress <> ".receipt.json"
    writesHere expectation = scheduledObjectPrefix expectation <> listed' ^. #run <> "." <> scheduledFormat expectation == listed' ^. #objectAddress
    match bytes = case filter writesHere expectations of
      [] -> first ReceiptRefused (authenticatedReceiptMetadata signingKey bytes) >>= Left . mismatch
      candidates -> firstMatch [checkScheduledBackupReceipt expectation receiptAddress signingKey bytes | expectation <- candidates]
    -- Every check but the metadata's gives the same answer for each revision.
    firstMatch checks = case ([found | Right found <- checks], [refusal | Left refusal <- checks]) of
      (found : _, _) -> Right found
      (_, refusals) -> case ([reason | ReceiptRefusal reason <- refusals], [metadata | MetadataDiffers metadata <- refusals]) of
        (reason : _, _) -> Left (ReceiptRefused reason)
        (_, metadata : _) -> Left (mismatch metadata)
        _ -> Left (MetadataUnresolved "the schedule has no accepted revision")
    mismatch metadata
      | [accepted] <- nub [scheduledMetadataDigest expectation | expectation <- expectations, Just (scheduledPolicyRevision expectation) == metadata ^. #asserted]
      , accepted /= metadata ^. #metadataDigest =
          MetadataContradicted (receiptRefusalText (MetadataDiffers metadata))
      | otherwise = MetadataUnresolved (receiptRefusalText (MetadataDiffers metadata))

-- | Why a checked receipt's archive does not verify.
data ArchiveProblem
  = -- | The archive could not be read; the store's reason.
    ArchiveUnreadable !Text
  | -- | It was read and is not what the receipt signed.
    ArchiveRefused !Text
  deriving stock (Eq, Show)

-- | Digest a checked receipt's archive at its exact listed version, as its
-- bytes arrive, and compare its version and checksum. None of it is stored,
-- so an archive of any size is verified. Only this yields evidence of a run.
verifyCheckedArchiveAt ::
  (Text -> Text -> IO (Either Text ObjectDigest)) ->
  CheckedReceipt ->
  IO (Either ArchiveProblem ScheduledReceiptEvidence)
verifyCheckedArchiveAt digestAt checked = do
  archiveRead <- digestAt (checked ^. #listed . #objectAddress) version
  pure $ case archiveRead of
    Left reason -> Left (ArchiveUnreadable reason)
    Right digest
      | storedVersion (digest ^. #stored) /= version || digest ^. #sha256 /= scheduledSha256 (checked ^. #receipt) ->
          Left (ArchiveRefused "scheduled backup version, length, or checksum changed")
      | otherwise ->
          Right
            ScheduledReceiptEvidence
              { scheduledReceipt = checked ^. #receipt
              , scheduledObjectVersion = version
              , scheduledReceiptVersion = checked ^. #listed . #receiptVersion
              , scheduledObjectLength = storedLength (digest ^. #stored)
              , scheduledReceiptLength = checked ^. #receiptLength
              , scheduledReceiptDigest = checked ^. #receiptDigest
              }
  where
    version = checked ^. #listed . #objectVersion

-- | Accepted history already bound the signing and source proof at ingestion.
-- Recheck its exact current provider versions and bytes without requiring an
-- older receipt to match the latest CronJob metadata or source incarnation.
verifyAcceptedScheduledReceipt ::
  ObjectReader -> Text -> ScopeDeclaration -> IO (Either Text ())
verifyAcceptedScheduledReceipt reader expectedAddress scope =
  fmap (fmap (const ())) (verifyAcceptedScheduledReceiptPoint reader expectedAddress scope)

-- | Read the timestamp from the exact previously accepted bytes, never from
-- an editable scope override or the provider's upload/modification timestamp.
verifyAcceptedScheduledReceiptPoint ::
  ObjectReader -> Text -> ScopeDeclaration -> IO (Either Text (Maybe UTCTime))
verifyAcceptedScheduledReceiptPoint reader expectedAddress scope =
  withSystemTempDirectory "nagare-accepted-scheduled-receipt" $ \scratch ->
    case pins of
      Left reason -> pure (Left reason)
      Right
        ( objectAddress
          , objectVersion
          , objectLength
          , objectHash
          , receiptAddress
          , receiptVersion
          , receiptLength
          , receiptHash
          ) -> do
          checkedObject <-
            verifyOne
              "backup object"
              objectAddress
              objectVersion
              objectLength
              (scratch <> "/object")
          case checkedObject of
            Left reason -> pure (Left reason)
            Right (_, actualHash) -> do
              if actualHash /= objectHash
                then pure (Left "accepted scheduled backup object checksum changed")
                else do
                  checkedReceipt <-
                    verifyOne
                      "receipt"
                      receiptAddress
                      receiptVersion
                      receiptLength
                      (scratch <> "/receipt")
                  case checkedReceipt of
                    Left reason -> pure (Left reason)
                    Right (receiptFile, _) -> do
                      bytes <- BS.readFile receiptFile
                      let actualDigest = contentDigest bytes
                      pure $
                        if actualDigest == receiptHash
                          then recoveryPoint bytes
                          else Left "accepted scheduled receipt digest changed"
  where
    recoveryPoint bytes = do
      value <- first (const "accepted scheduled receipt is malformed") (eitherDecodeStrict bytes)
      case value of
        Object root | KM.lookup "version" root == Just (Number 4) -> Right Nothing
        Object root
          | KM.lookup "version" root `elem` [Just (Number 5), Just (Number 6)]
          , Just (Object payload) <- KM.lookup "payload" root
          , Just (String stamp) <- KM.lookup "recoveryPoint" payload ->
              Just
                <$> maybe
                  (Left "accepted scheduled receipt recovery point is invalid")
                  Right
                  (parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" (T.unpack stamp))
        _ -> Left "accepted scheduled receipt has no supported recovery point format"
    fields = scopeOverrides scope
    required key =
      maybe
        (Left ("accepted scheduled receipt lacks " <> key))
        Right
        (Map.lookup key fields)
    positive key = do
      value <- required key
      case reads (T.unpack value) of
        [(number, "")] | number > (0 :: Integer) -> Right number
        _ -> Left ("accepted scheduled receipt has invalid " <> key)
    pins = do
      objectAddress <- required "scheduled.backup.object"
      objectVersion <- required "scheduled.backup.object.version"
      objectLength <- positive "scheduled.backup.object.length"
      objectHash <- required "scheduled.backup.object.sha256"
      _ <- mkContentDigest objectHash
      receiptAddress <- required "scheduled.backup.receipt"
      receiptVersion <- required "scheduled.backup.receipt.version"
      receiptLength <- positive "scheduled.backup.receipt.length"
      receiptDigest <- required "scheduled.backup.receipt.digest"
      receiptHash <- mkContentDigest receiptDigest
      if objectAddress == expectedAddress
        && receiptAddress == objectAddress <> ".receipt.json"
        && all (not . T.null) [objectVersion, receiptVersion]
        then
          pure
            ( objectAddress
            , objectVersion
            , objectLength
            , objectHash
            , receiptAddress
            , receiptVersion
            , receiptLength
            , receiptHash
            )
        else Left "accepted scheduled receipt has invalid exact pins"
    verifyOne label address version expectedLength path = do
      current <- readObjectToFile reader address Nothing path
      case current of
        Left reason -> pure (Left reason)
        Right currentInfo -> do
          exact <- readObjectToFile reader address (Just version) (path <> "-exact")
          case exact of
            Left reason -> pure (Left reason)
            Right exactInfo -> do
              currentLength <- getFileSize path
              exactLength <- getFileSize (path <> "-exact")
              currentHash <- sha256File path
              exactHash <- sha256File (path <> "-exact")
              pure $
                if currentInfo == exactInfo
                  && storedVersion currentInfo == version
                  && storedLength currentInfo == expectedLength
                  && currentLength == expectedLength
                  && exactLength == expectedLength
                  && currentHash == exactHash
                  then Right (path, currentHash)
                  else Left ("accepted scheduled " <> label <> " version or bytes changed")

sha256File :: FilePath -> IO Text
sha256File path = do
  bytes <- LBS.readFile path
  pure (T.pack (show (hashlazy bytes :: Digest SHA256)))

-- | An accepted run as a chain walk sees it (EP-288), from the attributes its
-- ingestion recorded. A run ingested from a version 4 or 5 receipt has no
-- link; malformed attributes give 'Nothing', which a walk treats as missing.
acceptedChainRun :: ScopeDeclaration -> Maybe ChainRun
acceptedChainRun scope = do
  run <- field "scheduled.backup.id"
  digest <- field "scheduled.backup.receipt.digest" >>= either (const Nothing) Just . mkContentDigest
  link <- case field "scheduled.backup.chain.full" of
    Nothing -> pure Nothing
    Just full -> do
      baseReceipt <- traverse (either (const Nothing) Just . mkContentDigest) (field "scheduled.backup.chain.base.receipt.digest")
      let base = field "scheduled.backup.chain.base"
      guard (isJust base == isJust baseReceipt)
      pure (Just ChainLink {full = full, base = base, baseReceipt = baseReceipt, state = Nothing})
  pure ChainRun {run = run, link = link, receiptDigest = digest}
  where
    field key = Map.lookup key (scopeOverrides scope)

-- | A verified run as a chain walk sees it, from its parsed receipt.
receiptChainRun :: ScheduledReceiptEvidence -> ChainRun
receiptChainRun evidence =
  ChainRun
    { run = physicalIdentityText (scheduledJobUid (scheduledReceipt evidence))
    , link = scheduledChain (scheduledReceipt evidence)
    , receiptDigest = scheduledReceiptDigest evidence
    }

-- | A run not yet accepted, as a chain walk sees it: its receipt read at one
-- version (the current one when 'Nothing') and authenticated with the
-- schedule's key. 'Nothing' when it cannot be read, does not authenticate or
-- names another run, which a walk reports as missing.
listedChainRun :: (Text -> Maybe Text -> FilePath -> IO (Either Text StoredObject)) -> Text -> Text -> Maybe Text -> Text -> IO (Maybe ChainRun)
listedChainRun readOne signingKey receiptAddress version run =
  withSystemTempDirectory "nagare-chain-receipt" $ \scratch -> do
    let path = scratch <> "/receipt"
    stored <- readOne receiptAddress version path
    case stored of
      Left _ -> pure Nothing
      Right _ -> do
        bytes <- BS.readFile path
        pure $ case authenticatedReceiptChain signingKey bytes of
          Right (named, link) | named == run -> Just ChainRun {run = run, link = link, receiptDigest = contentDigest bytes}
          _ -> Nothing
