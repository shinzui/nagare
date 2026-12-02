-- | Data / SigningKeyEscrow. Executable-private CLI boundary for MasterPlan 23
-- decision D1: escrow each database's scheduled-backup signing key in
-- sops-encrypted operator material, and verify a scheduled receipt with only
-- that escrow and the object store. Neither command changes a provider or the
-- inventory, and verification never grants restore authority.
module Nagare.Cli.Data.SigningKeyEscrow
  ( defaultEscrowPath
  , defaultAppDatabaseEscrowPath
  , runEscrowSigningKey
  , runEscrowAppDatabaseSigningKey
  , runVerifyEscrowedBackup
  , decryptEscrow
  , escrowedReceiptEvidence
  , escrowedChainEvidence
  , escrowedAppDatabaseRun
  , withRecoveryStore
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM_, join)
import Data.Bits ((.&.), (.|.))
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Generics.Labels ()
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Time (diffUTCTime, getCurrentTime)
import Nagare.Cli.Data.ScheduledReceipts
  ( ScheduledSource (ScheduledSource)
  , resolveAppDatabaseScheduledSource
  , resolveScheduledSource
  )
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.ObjectStore (resolveStoreBackend)
import Nagare.Cli.Runtime.Target (activeTarget)
import Nagare.Cluster.GcsJob (StoreBackend (MinioBackend), storePrefixUrl)
import Nagare.Database.AppDatabase.Backup (appDatabaseBackupScheduleName)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Backup
  ( ScheduledBackupReceipt (..)
  , ScheduledReceiptExpectation (scheduledFormat)
  )
import Nagare.Inventory.BackupChain (ChainLink (..), chainBreakText, resolveChainWith)
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.ScheduledGcs (withScheduledObjectStore)
import Nagare.Inventory.ScheduledReceipt
  ( ScheduledReceiptEvidence (..)
  , inspectScheduledReceipt
  , receiptChainRun
  )
import Nagare.Inventory.ScheduledStore (ObjectReader (readObjectToFile), parseOfflineObjectStore, readOfflineCredentials, readSecretFieldWithUid, withOfflineObjectStore)
import Nagare.Inventory.ShomeiKeyEscrow
  ( ShomeiKeyEscrow (ShomeiKeyEscrow)
  , parseShomeiKeyEscrow
  , renderShomeiKeyEscrow
  , shomeiKeyEscrowPath
  , sopsEnvironment
  )
import Nagare.Inventory.SigningKeyEscrow
  ( EscrowDecision (..)
  , EscrowSourceKind (..)
  , SigningKeyEscrow (SigningKeyEscrow)
  , archivedEscrowPath
  , escrowDecision
  , escrowFormats
  , escrowObjectPrefix
  , escrowReceiptDatabases
  , escrowReceiptExpectation
  , parseSigningKeyEscrow
  , renderSigningKeyEscrow
  )
import Nagare.Resource.Types (digestText, physicalIdentityText)
import Nagare.Target (contextNameText, nagareConfigDir)
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute, renameFile)
import System.Exit (ExitCode (ExitSuccess), exitFailure)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (WriteMode), hClose, hSetBinaryMode)
import System.IO.Temp (withSystemTempDirectory)
import System.Posix.Files (fileMode, getFileStatus, groupModes, nullFileMode, otherModes)
import System.Posix.IO (OpenFileFlags (..), OpenMode (WriteOnly), defaultFileFlags, fdToHandle, openFd)
import System.Posix.Types (Fd)
import System.Process (CreateProcess (cwd, env), proc, readCreateProcessWithExitCode)

-- | Operator material lives beside the context's other sops-encrypted
-- cluster secrets (ADR 13), outside this repository.
defaultEscrowPath :: Text -> Text -> Text -> IO FilePath
defaultEscrowPath context namespaceName database = do
  config <- nagareConfigDir
  pure
    ( config
        </> "cluster-secrets"
        </> T.unpack context
        </> "backup-signing"
        </> T.unpack (namespaceName <> "-" <> database <> ".sops.yaml")
    )

-- | An app database's escrow keeps to its own directory, as its backups keep to
-- their own key space, so it never shares a path with a server of the same name.
defaultAppDatabaseEscrowPath :: Text -> Text -> Text -> IO FilePath
defaultAppDatabaseEscrowPath context namespaceName appDatabase = do
  config <- nagareConfigDir
  pure
    ( config
        </> "cluster-secrets"
        </> T.unpack context
        </> "backup-signing"
        </> "app-databases"
        </> T.unpack (namespaceName <> "-" <> appDatabase <> ".sops.yaml")
    )

runEscrowSigningKey :: Maybe String -> Text -> Text -> Maybe FilePath -> IO ()
runEscrowSigningKey mctx database namespaceName output = do
  source <- resolveScheduledSource mctx database namespaceName Nothing
  context <- escrowScheduledSource DatabaseEscrow source ("nagare-dbbackup-" <> database) defaultEscrowPath database namespaceName output
  when (database == "shomei-db" && namespaceName == "nagare-system") (escrowShomeiKey context)

-- | F145: the same escrow for one app database's schedule. Its receipts name the
-- shared server's StatefulSet and claim, which is what the escrow records.
runEscrowAppDatabaseSigningKey :: Maybe String -> Text -> Text -> Maybe FilePath -> IO ()
runEscrowAppDatabaseSigningKey mctx appDatabase namespaceName output = do
  source <- resolveAppDatabaseScheduledSource mctx appDatabase namespaceName Nothing
  void (escrowScheduledSource AppDatabaseEscrow source (appDatabaseBackupScheduleName appDatabase) defaultAppDatabaseEscrowPath appDatabase namespaceName output)

escrowScheduledSource ::
  EscrowSourceKind ->
  ScheduledSource ->
  Text ->
  (Text -> Text -> Text -> IO FilePath) ->
  Text ->
  Text ->
  Maybe FilePath ->
  IO Text
escrowScheduledSource kind source schedule defaultPath database namespaceName output = do
  let ScheduledSource active _ _ statefulSource pvcUid signingUid _ expectation _ _ _ = source
  statefulUid <- maybe (dieT "a database backup source has no StatefulSet") pure statefulSource
  let context = contextNameText (active ^. #contextName)
  (secretUid, key) <-
    readSecretFieldWithUid context namespaceName (schedule <> "-signing") "HMAC_KEY"
      >>= either dieT pure
  unless
    (secretUid == Just (physicalIdentityText signingUid))
    (dieT "signing Secret changed between observation and read; rerun the escrow")
  let escrow =
        SigningKeyEscrow
          context
          namespaceName
          database
          (scheduledFormat expectation)
          signingUid
          statefulUid
          pvcUid
          key
          kind
  path <- maybe (defaultPath context namespaceName database) pure output >>= makeAbsolute
  exists <- doesFileExist path
  decision <- if exists then Just . (`escrowDecision` escrow) <$> decryptEscrow path else pure Nothing
  case decision of
    Just AlreadyEscrowed ->
      TIO.putStrLn ("Signing key already escrowed for " <> namespaceName <> "/" <> database <> " at " <> T.pack path)
    Just DifferentEscrow ->
      dieT "an escrow with a different key or source identity exists; refusing to overwrite it"
    _ -> do
      createDirectoryIfMissing True (takeDirectory path)
      ciphertext <- sopsEncrypt path (renderSigningKeyEscrow escrow)
      roundTrip <- sopsDecryptBytes parseSigningKeyEscrow (takeDirectory path) ciphertext
      unless
        (roundTrip == Right escrow)
        (dieT "the encrypted escrow does not decrypt with the available age key; check .sops.yaml recipients and SOPS_AGE_KEY_FILE")
      when (decision == Just KeepPrevious) $ do
        previous <- decryptEscrow path
        let archived = archivedEscrowPath path previous
        taken <- doesFileExist archived
        when taken (dieT ("a kept escrow already exists at " <> T.pack archived <> "; refusing to overwrite it"))
        renameFile path archived
        TIO.putStrLn ("Kept the replaced database's escrow at " <> T.pack archived <> "; its older backups still verify with it through --escrow.")
      createExclusive path ciphertext
      TIO.putStrLn ("Escrowed the scheduled-backup signing key for " <> namespaceName <> "/" <> database <> " at " <> T.pack path)
      TIO.putStrLn "Keep this file in the context's private operator repository; it verifies receipts without the cluster."
  pure context

-- | F146: Shomei's restored rows are unreadable without its key-encryption key,
-- so the escrow that makes a restore possible takes the key as well.
escrowShomeiKey :: Text -> IO ()
escrowShomeiKey context = do
  (_, key) <- readSecretFieldWithUid context "nagare-system" "nagare-shomei-keys" "key-encryption-key" >>= either dieT pure
  let escrow = ShomeiKeyEscrow context key
  path <- shomeiKeyEscrowPath context
  exists <- doesFileExist path
  if exists
    then do
      stored <- BS.readFile path >>= sopsDecryptBytes parseShomeiKeyEscrow (takeDirectory path) >>= either dieT pure
      unless (stored == escrow) (dieT "an escrow of a different Shomei key exists; refusing to overwrite it")
      TIO.putStrLn ("Shomei's key-encryption key already escrowed at " <> T.pack path)
    else do
      createDirectoryIfMissing True (takeDirectory path)
      ciphertext <- sopsEncrypt path (renderShomeiKeyEscrow escrow)
      roundTrip <- sopsDecryptBytes parseShomeiKeyEscrow (takeDirectory path) ciphertext
      unless
        (roundTrip == Right escrow)
        (dieT "the encrypted Shomei key does not decrypt with the available age key; check .sops.yaml recipients and SOPS_AGE_KEY_FILE")
      createExclusive path ciphertext
      TIO.putStrLn ("Escrowed Shomei's key-encryption key at " <> T.pack path <> ". Keep it in the private operator repository; a restored Shomei database is unreadable without it.")

-- | Verify one scheduled receipt with only the escrow and the object store.
-- Success is evidence about stored bytes; restore still requires reviewed
-- ingestion of the receipt.
-- An offline target (F41) reads a copied local object store at an explicit
-- loopback endpoint, so verification does not need the source cluster.
runVerifyEscrowedBackup :: Maybe String -> Text -> Text -> FilePath -> Maybe String -> Text -> Maybe (String, FilePath) -> IO ()
runVerifyEscrowedBackup mctx requestedDatabase requestedNamespace escrowPath bucketArg backupId offline = do
  active <- activeTarget mctx
  escrow@(SigningKeyEscrow context namespaceName database _ _ _ _ _ kind) <- decryptEscrow escrowPath
  unless
    (context == contextNameText (active ^. #contextName))
    (dieT "the escrow belongs to another context")
  unless
    (database == requestedDatabase && namespaceName == requestedNamespace)
    (dieT "the escrow belongs to another database or namespace")
  backend <- resolveStoreBackend mctx bucketArg
  chain <- escrowedChainEvidence escrow backend backupId offline >>= either dieT pure
  evidence <- maybe (dieT "the chain has no runs") pure (lastRun chain)
  now <- getCurrentTime
  let receipt = scheduledReceipt evidence
  TIO.putStrLn ("Verified scheduled backup " <> backupId <> " of " <> namespaceName <> "/" <> database <> " with the escrowed signing key.")
  TIO.putStrLn ("  object:  " <> scheduledObjectAddress receipt <> " (version " <> scheduledObjectVersion evidence <> ")")
  TIO.putStrLn ("  receipt: version " <> scheduledReceiptVersion evidence)
  TIO.putStrLn ("  sha256:  " <> scheduledSha256 receipt)
  -- EP-289: a chain point restores only with every run it depends on.
  forM_ (scheduledChain receipt) $ \link -> do
    TIO.putStrLn ("  chain:   " <> T.pack (show (length chain)) <> " runs from the full " <> link ^. #full <> ", each verified with the escrowed key")
    forM_ (take (length chain - 1) chain) $ \base ->
      TIO.putStrLn ("    base " <> physicalIdentityText (scheduledJobUid (scheduledReceipt base)) <> " (object version " <> scheduledObjectVersion base <> ", sha256 " <> scheduledSha256 (scheduledReceipt base) <> ")")
  -- EP-183 M4: what a rebuild decision names as this recovery point. A rebuild
  -- names server volumes, never an app database's run.
  when
    (kind == DatabaseEscrow)
    (TIO.putStrLn ("  rebuild recovery point: " <> scheduledObjectAddress receipt <> ".receipt.json@" <> digestText (scheduledReceiptDigest evidence)))
  case scheduledRecoveryPoint receipt of
    Just point ->
      TIO.putStrLn
        ( "  recovery point: "
            <> T.pack (show point)
            <> " (age "
            <> T.pack (show (floor (diffUTCTime now point) :: Integer))
            <> "s)"
        )
    Nothing -> TIO.putStrLn "  recovery point: none (version-4 receipt)"
  TIO.putStrLn "This is evidence only; restore requires reviewed ingestion of the receipt."

-- | Read and verify one scheduled receipt and its archive with only the
-- escrowed key and the object store, never the cluster or the inventory store.
escrowedReceiptEvidence :: SigningKeyEscrow -> StoreBackend -> Text -> Maybe (String, FilePath) -> IO (Either Text ScheduledReceiptEvidence)
escrowedReceiptEvidence escrow backend backupId offline =
  fmap fst <$> escrowedReceiptWithBytes escrow backend backupId offline

-- | A run and every run it depends on, oldest first, each read and verified
-- with the escrowed key alone (EP-289). A run that is not a chain point is a
-- chain of one.
escrowedChainEvidence :: SigningKeyEscrow -> StoreBackend -> Text -> Maybe (String, FilePath) -> IO (Either Text [ScheduledReceiptEvidence])
escrowedChainEvidence escrow backend backupId offline =
  escrowedReceiptEvidence escrow backend backupId offline >>= \case
    Left reason -> pure (Left reason)
    Right selected -> do
      found <- newIORef (Map.singleton backupId selected)
      let lookupRun run =
            escrowedReceiptEvidence escrow backend run offline >>= \case
              Left _ -> pure Nothing
              Right one -> Just (receiptChainRun one) <$ modifyIORef' found (Map.insert run one)
      resolved <- resolveChainWith lookupRun (receiptChainRun selected)
      verified <- readIORef found
      pure $ case resolved of
        Left broken -> Left (chainBreakText backupId broken)
        Right runs -> maybe (Left "a verified run went missing") Right (traverse (\run -> Map.lookup (run ^. #run) verified) runs)

-- | An app database's run with the databases its verified receipt names.
escrowedAppDatabaseRun :: SigningKeyEscrow -> StoreBackend -> Text -> IO (Either Text (ScheduledReceiptEvidence, [Text]))
escrowedAppDatabaseRun escrow backend backupId = do
  verified <- escrowedReceiptWithBytes escrow backend backupId Nothing
  pure $ do
    (evidence, bytes) <- verified
    unless
      (contentDigest bytes == scheduledReceiptDigest evidence)
      (Left "the receipt changed while it was verified; run the command again")
    (evidence,) <$> escrowReceiptDatabases bytes

-- | The run is read under each format the escrow covers ('escrowFormats');
-- a run id names one Job, so at most one exists.
escrowedReceiptWithBytes :: SigningKeyEscrow -> StoreBackend -> Text -> Maybe (String, FilePath) -> IO (Either Text (ScheduledReceiptEvidence, BS.ByteString))
escrowedReceiptWithBytes escrow backend backupId offline = go (escrowFormats escrow) Nothing
  where
    go [] failure = pure (Left (fromMaybe "the escrow covers no format" failure))
    go (format : rest) failure =
      escrowedReceiptAt escrow backend backupId format offline >>= \case
        Right found -> pure (Right found)
        Left reason -> go rest (Just (fromMaybe reason failure))

escrowedReceiptAt :: SigningKeyEscrow -> StoreBackend -> Text -> Text -> Maybe (String, FilePath) -> IO (Either Text (ScheduledReceiptEvidence, BS.ByteString))
escrowedReceiptAt escrow@(SigningKeyEscrow context _ _ _ _ _ _ key _) backend backupId format offline = do
  let prefix = storePrefixUrl backend (escrowObjectPrefix escrow)
      receiptAddress = prefix <> backupId <> "." <> format <> ".receipt.json"
  withRecoveryStore context backend offline $ \reader ->
    withSystemTempDirectory "nagare-escrowed-receipt" $ \scratch -> do
      current <- readObjectToFile reader receiptAddress Nothing (scratch </> "receipt")
      case current of
        Left reason -> pure (Left reason)
        Right _ -> do
          bytes <- BS.readFile (scratch </> "receipt")
          case escrowReceiptExpectation escrow prefix bytes of
            Left reason -> pure (Left reason)
            Right expectation -> fmap (,bytes) <$> inspectScheduledReceipt reader expectation backupId key

-- | Read a recovery point's objects through the context's object store, or
-- (local mode, F41) an offline copy of it at an explicit loopback endpoint,
-- so verification does not need the lost cluster.
withRecoveryStore :: Text -> StoreBackend -> Maybe (String, FilePath) -> (ObjectReader -> IO (Either Text a)) -> IO (Either Text a)
withRecoveryStore context backend offline action = case (offline, backend) of
  (Nothing, _) -> join <$> withScheduledObjectStore context backend action
  (Just (endpoint, credentialFile), MinioBackend ref) -> do
    user <- readOfflineCredentials credentialFile
    case (,) <$> parseOfflineObjectStore (T.pack endpoint) <*> user of
      Left reason -> pure (Left reason)
      Right (origin, selected) -> join <$> withOfflineObjectStore origin selected ref action
  (Just _, _) -> pure (Left "--offline-object-store applies only to a local MinIO object store")

decryptEscrow :: FilePath -> IO SigningKeyEscrow
decryptEscrow path = do
  exists <- doesFileExist path
  unless exists (dieT ("signing-key escrow not found: " <> T.pack path))
  ciphertext <- BS.readFile path
  sopsDecryptBytes parseSigningKeyEscrow (takeDirectory path) ciphertext >>= either dieT pure

-- | Plaintext travels on standard input only, never in argv or a temp file.
-- Running from the destination directory lets sops find the operator's
-- @.sops.yaml@ creation rules beside the escrow.
sopsEncrypt :: FilePath -> BS.ByteString -> IO BS.ByteString
sopsEncrypt path plaintext = do
  environment <- sopsEnvironment
  outcome <-
    try
      ( readCreateProcessWithExitCode
          ( proc
              "sops"
              ["encrypt", "--filename-override", path, "--input-type", "yaml", "--output-type", "yaml", "/dev/stdin"]
          )
            { cwd = Just (takeDirectory path)
            , env = Just environment
            }
          (BC.unpack plaintext)
      ) ::
      IO (Either IOException (ExitCode, String, String))
  case outcome of
    Right (ExitSuccess, ciphertext, _) | not (null ciphertext) -> pure (BC.pack ciphertext)
    Right (_, _, errors) -> dieT ("sops could not encrypt the escrow: " <> T.strip (T.pack errors))
    Left _ -> dieT "sops is not available; install sops and configure .sops.yaml for the escrow directory"

sopsDecryptBytes :: (BS.ByteString -> Either Text a) -> FilePath -> BS.ByteString -> IO (Either Text a)
sopsDecryptBytes parse directory ciphertext = do
  environment <- sopsEnvironment
  outcome <-
    try
      ( readCreateProcessWithExitCode
          (proc "sops" ["decrypt", "--input-type", "yaml", "--output-type", "yaml", "/dev/stdin"])
            { cwd = Just directory
            , env = Just environment
            }
          (BC.unpack ciphertext)
      ) ::
      IO (Either IOException (ExitCode, String, String))
  pure $ case outcome of
    Right (ExitSuccess, plaintext, _) -> parse (BC.pack plaintext)
    Right _ -> Left "could not decrypt the escrow with the available age key"
    Left _ -> Left "sops is not available"

-- | Create-only: an escrow appearing concurrently is never overwritten.
createExclusive :: FilePath -> BS.ByteString -> IO ()
createExclusive path bytes = do
  opened <- try (openFd path WriteOnly defaultFileFlags {exclusive = True, creat = Just 0o600}) :: IO (Either IOException Fd)
  case opened of
    Left _ -> dieT "the escrow file appeared while writing; refusing to overwrite it"
    Right fd -> do
      handle <- fdToHandle fd
      hSetBinaryMode handle True
      BS.hPut handle bytes
      hClose handle

lastRun :: [a] -> Maybe a
lastRun = foldl (\_ one -> Just one) Nothing
