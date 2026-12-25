-- | EP-299 M2: once the disk CSI driver may attach disks to the VM, a reviewed cloud
-- change must not detach them. Pulumi declares only the shared data disk, so a
-- refreshed stack sees every driver-attached disk as one to remove.
--
-- This wraps the Pulumi operations of a context that has the driver. Each saved plan is
-- judged against the VM's live attachments, which are read again right before and after
-- the change.
module Nagare.Inventory.Adapters.AttachedDisks
  ( DiskAttachmentGuard (..)
  , LiveAttachments (..)
  , guardAttachedDisks
  , attachmentRegistrations
  , decodeLiveAttachments
  , previewKeepsAttachments
  , savedPlanKeepsAttachments
  )
where

import Data.Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.Foldable (for_, traverse_)
import Data.Generics.Labels ()
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Infra.Plan (gceInstanceType)
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.Pulumi
import Nagare.Inventory.Cloud (NativeRegistration (..))
import Nagare.Inventory.Journal (FailureClass (KnownNoEffect))
import Nagare.Resource.Types

data DiskAttachmentGuard = DiskAttachmentGuard
  { instanceMember :: !NativeRegistration
  , dataDiskMember :: !NativeRegistration
  , readInstance :: !(IO (Either Text ByteString))
  -- ^ The live VM as Compute's JSON.
  }
  deriving stock (Generic)

-- | The VM's incarnation, whether the reviewed data disk is attached as @nagare-data@,
-- and the names of its other non-boot disks.
data LiveAttachments = LiveAttachments
  { incarnation :: !Text
  , dataDiskAttached :: !Bool
  , others :: ![Text]
  }
  deriving stock (Eq, Show, Generic)

-- | The VM and data disk among a context's registrations.
attachmentRegistrations :: [NativeRegistration] -> Maybe (NativeRegistration, NativeRegistration)
attachmentRegistrations registrations =
  (,)
    <$> find ((("::" <> gceInstanceType) `within`) . registrationPulumiUrn) registrations
    <*> find ((dataDisk `T.isSuffixOf`) . registrationPulumiUrn) registrations
  where
    within token urn = T.drop 2 token `T.isInfixOf` urn
    dataDisk = "gcp:compute/disk:Disk::nagare-data"

guardAttachedDisks :: DiskAttachmentGuard -> PulumiAdapterOps -> PulumiAdapterOps
guardAttachedDisks guarded ops =
  ops
    { pulumiPrepareSavedPlan = \operation ->
        attachments >>= \case
          Left reason -> pure (Left reason)
          Right Nothing -> pulumiPrepareSavedPlan ops operation
          Right (Just live) -> do
            prepared <- pulumiPrepareSavedPlan ops operation
            pure $ do
              preparation <- prepared
              previewKeepsAttachments instanceUrn dataDiskUrn live (preparationPreview preparation)
              pure preparation
    , pulumiApplySavedPlan = \operation planBytes ->
        attachments >>= \case
          Left reason -> refused reason
          Right Nothing -> pulumiApplySavedPlan ops operation planBytes
          Right (Just before) -> case savedPlanKeepsAttachments instanceUrn dataDiskUrn before planBytes of
            Left reason -> refused reason
            Right () -> do
              applied <- pulumiApplySavedPlan ops operation planBytes
              case applied of
                AdapterEffectCompleted -> settled before <$> attachments
                _ -> pure applied
    }
  where
    instanceUrn = registrationPulumiUrn (guarded ^. #instanceMember)
    dataDiskUrn = registrationPulumiUrn (guarded ^. #dataDiskMember)
    refused = pure . AdapterEffectFailed . KnownNoEffect

    -- Nothing when the stack holds no VM, as during a teardown.
    attachments = do
      let vm = registrationResource (guarded ^. #instanceMember)
          disk = registrationResource (guarded ^. #dataDiskMember)
      observed <- pulumiObserveResources ops [vm, disk]
      case fmap observationMap observed of
        Left reason -> pure (Left reason)
        Right facts -> case (Map.lookup vm facts, Map.lookup disk facts) of
          (Just (ConfirmedAbsent _), _) -> pure (Right Nothing)
          (Just (ObservedPresent _), Just (ObservedPresent physical)) -> do
            body <- readInstance guarded
            pure $ do
              live <- body >>= decodeLiveAttachments (physicalIdentityText physical)
              unless
                (live ^. #dataDiskAttached)
                (Left ("the VM does not have the reviewed data disk " <> physicalIdentityText physical <> " attached as nagare-data; refusing any cloud change"))
              pure (Just live)
          _ -> pure (Left "the Pulumi stack does not prove the VM and its data disk; refusing a cloud change that could detach disks")

    settled before = \case
      Right (Just after)
        | after ^. #incarnation == before ^. #incarnation -> AdapterEffectCompleted
        | null (before ^. #others) -> AdapterEffectCompleted
        | otherwise -> AdapterEffectAmbiguous ("the VM was replaced while it had " <> T.intercalate ", " (before ^. #others) <> " attached")
      Right Nothing -> AdapterEffectCompleted
      Left reason -> AdapterEffectAmbiguous ("the cloud change ran, but the VM's disks are not proved: " <> reason)

-- | Compute's @instances describe@ JSON. The data disk is matched by its reviewed
-- identity and by the device name the host mounts it by.
decodeLiveAttachments :: Text -> ByteString -> Either Text LiveAttachments
decodeLiveAttachments dataDisk bytes = first (("the VM's attachments did not decode: " <>) . T.pack) (eitherDecodeStrict bytes >>= parseEither parser)
  where
    parser = withObject "instance" $ \root -> do
      incarnation <- root .: "id"
      disks <- root .: "disks" >>= traverse disk
      let isData (_, device, source) = device == "nagare-data" && ("/" <> dataDisk) `T.isSuffixOf` source
          extra (boot, device, _) = not boot && device /= "nagare-data"
      pure
        LiveAttachments
          { incarnation = incarnation
          , dataDiskAttached = any isData disks
          , others = [T.takeWhileEnd (/= '/') source | entry@(_, _, source) <- disks, extra entry]
          }
    disk :: Value -> Parser (Bool, Text, Text)
    disk = withObject "attached disk" $ \entry ->
      (,,) <$> entry .:? "boot" .!= False <*> entry .: "deviceName" <*> entry .: "source"

-- | Refuse a preview that changes what is attached to the VM, removes or replaces the
-- data disk, or replaces the VM while it holds another disk.
previewKeepsAttachments :: Text -> Text -> LiveAttachments -> ByteString -> Either Text ()
previewKeepsAttachments instanceUrn dataDiskUrn live bytes = do
  steps <- first (("the Pulumi preview did not decode: " <>) . T.pack) (eitherDecodeStrict bytes >>= parseEither (withObject "preview" (\root -> root .:? "steps" .!= [])))
  for_ (steps :: [Value]) $ \value -> do
    (op, urn, changed) <- first (("a Pulumi preview step did not decode: " <>) . T.pack) (parseEither step value)
    judge instanceUrn dataDiskUrn live urn op
    when
      (urn == instanceUrn && op == "update")
      ( case changed of
          [] -> Left "the Pulumi preview updates the VM without saying which properties change; refusing, because it could detach a disk"
          _ -> when (any ("attachedDisks" `T.isPrefixOf`) changed) (Left (detaches live))
      )
  where
    step = withObject "step" $ \entry -> do
      op <- entry .: "op"
      urn <- entry .: "urn"
      reasons <- entry .:? "diffReasons" .!= []
      detailed <- entry .:? "detailedDiff" .!= Nothing
      pure (op :: Text, urn :: Text, reasons <> maybe [] (map Key.toText . KM.keys) (detailed :: Maybe Object))

-- | The same rule on the saved plan itself, right before it runs: a disk may have been
-- attached since the review.
savedPlanKeepsAttachments :: Text -> Text -> LiveAttachments -> ByteString -> Either Text ()
savedPlanKeepsAttachments instanceUrn dataDiskUrn live bytes = do
  plans <- first (("the saved Pulumi plan did not decode: " <>) . T.pack) (eitherDecodeStrict bytes >>= parseEither (withObject "saved plan" (.: "resourcePlans")))
  for_ [instanceUrn, dataDiskUrn] $ \urn ->
    for_ (KM.lookup (Key.fromText urn) (plans :: Object)) $ \value -> do
      steps <- first (("the saved Pulumi plan did not decode: " <>) . T.pack) (parseEither (withObject "resource plan" (\entry -> entry .:? "steps" .!= [])) value)
      traverse_ (judge instanceUrn dataDiskUrn live urn) (steps :: [Text])

judge :: Text -> Text -> LiveAttachments -> Text -> Text -> Either Text ()
judge instanceUrn dataDiskUrn live urn op
  | not removes = Right ()
  | urn == dataDiskUrn = Left "the Pulumi plan deletes or replaces the shared data disk"
  | urn == instanceUrn && not (null (live ^. #others)) =
      Left ("the Pulumi plan deletes or replaces the VM while it has " <> T.intercalate ", " (live ^. #others) <> " attached; stop the workloads that use them first")
  | otherwise = Right ()
  where
    removes = op `notElem` ["same", "create", "update", "refresh", "import", "read"]

detaches :: LiveAttachments -> Text
detaches live =
  "the Pulumi plan changes the VM's attached disks (nagare-data"
    <> T.concat [", " <> name | name <- live ^. #others]
    <> "); refusing, because it could detach a volume in use"
