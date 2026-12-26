-- | Storage command options. Executable-private CLI boundary.
module Nagare.Cli.Options.Storage
  ( StoreCommonOpts (..)
  , CsiChoice (..)
  , StorageCommand (..)
  )
where

import Nagare.Dsl.Prelude

-- | Options shared by every @env@/@secret@ subcommand: enough to load the config
-- and resolve @(name, namespace)@, plus the positional @APP@ for readability. The
-- config file uses @-f/--config@ here (not @--file@) so @env sync@'s dotenv
-- argument can use @--file@.
data StoreCommonOpts = StoreCommonOpts
  { app :: !String
  -- ^ positional APP (informational; identity comes from the loaded config)
  , file :: !FilePath
  -- ^ -f/--config, default nagare/Config.hs
  , ghcEnv :: !(Maybe FilePath)
  }
  deriving stock (Generic, Show)

-- | EP-299: which store holds a volume's copies, and the namespace of a volume whose
-- config is not at hand.
data CsiChoice = CsiChoice
  { csi :: !Bool
  , namespace :: !(Maybe String)
  }
  deriving stock (Generic, Show)

-- | The @storage@ subcommands (EP-35). Both reuse 'StoreCommonOpts' (positional
-- APP + @-f@ config + @--ghc-env@); identity and the declared volume set come
-- from the loaded config. 'StorageInspect' adds a positional @VOLUME@. EP-36
-- extends this with a @StorageSnapshot@ constructor (Integration Point IP5).
data StorageCommand
  = StorageList StoreCommonOpts
  | -- | EP-299: the disk snapshot capability of the context.
    StorageCsiStatus
  | -- | EP-299: VOLUME; the accepted disk snapshots of one volume.
    StorageSnapshots StoreCommonOpts String CsiChoice
  | -- | VOLUME
    StorageInspect StoreCommonOpts String
  | -- | VOLUME, --bucket, --expires-at, --snapshot-id, --save-plan, --dry-run
    StorageSnapshot StoreCommonOpts String (Maybe String) (Maybe String) (Maybe String) (Maybe FilePath) Bool CsiChoice
  | -- | VOLUME, BACKUP_ID, --bucket, --into-live, --dry-run, --restore-id, --save-plan, --scheduled-run (EP-183 M3), backend, --verify-upload-probe (EP-299)
    StorageRestore StoreCommonOpts String String (Maybe String) Bool Bool (Maybe String) (Maybe FilePath) Bool CsiChoice Bool
  | -- | VOLUME, BACKUP_ID, --bucket, --save-plan
    StoragePrune StoreCommonOpts String String (Maybe String) FilePath CsiChoice
  | -- | EP-300: VOLUME, SNAPSHOT_ID, --receipt, --quantum, --save-plan, --namespace
    StoragePin StoreCommonOpts String String FilePath String FilePath CsiChoice
  | -- | EP-300: VOLUME, SNAPSHOT_ID, --save-plan, --namespace
    StorageUnpin StoreCommonOpts String String FilePath CsiChoice
  | -- | APP, VOLUME, --namespace, --restore-id, --bucket, --offline-object-store, --offline-credentials, --save-plan (EP-183 M4)
    StorageRestoreRebuilt String String (Maybe String) String (Maybe String) (Maybe String) (Maybe FilePath) FilePath
  | -- | APP, VOLUME, --namespace, --bucket, --backup-id, --all, --save-plan (EP-183 M3)
    StorageBackupReceipts String String (Maybe String) (Maybe String) (Maybe String) Bool (Maybe FilePath)
  | -- | APP, VOLUME, --namespace, --bucket, --save-plan (EP-183 M3)
    StoragePruneScheduledBackups String String (Maybe String) (Maybe String) FilePath
  | -- | APP, VOLUME, --namespace, --backup-id, --bucket, --failed-review, --save-plan (EP-183 M3)
    StorageRecoverScheduledPrune String String (Maybe String) String (Maybe String) FilePath FilePath
  deriving stock (Generic, Show)
