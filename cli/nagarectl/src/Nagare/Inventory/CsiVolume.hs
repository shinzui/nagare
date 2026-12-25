-- | EP-299 M3: application volumes on a persistent disk of their own. A claim is bound to
-- the platform's reviewed storage class by a dependency, which is also how an accepted
-- claim's storage is read back: no accepted review needs decoding to refuse a change.
module Nagare.Inventory.CsiVolume
  ( csiStorageClassId
  , volumeStorageDependencies
  , claimStorage
  , gcePdVolumesAvailable
  , volumeStorageAdmits
  , gcePdNotice
  , guardStorageClass
  )
where

import Data.Aeson (Value (..))
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Dsl.Render (storageClassName)
import Nagare.Dsl.Types (Volume, VolumeStorage (..), quantityText, volumeNameText, volumeStorage)
import Nagare.Inventory.Adapter (Adapter (..), OperationAction (CreateResource), PlannedOperation (..), PrepareError (PrepareRefused))
import Nagare.Inventory.Components.CsiSnapshots (csiDriverName, csiSnapshotsScopeId, csiStorageClassAddress, csiStorageClassId)
import Nagare.Resource.Inventory
import Nagare.Resource.Reference (Dependency (OrderedAfter))
import Nagare.Resource.Types
import Nagare.Target (Mode (Cloud), TargetProfile)

-- | What a claim waits for besides its namespace.
volumeStorageDependencies :: ResourceId -> Volume -> [Dependency]
volumeStorageDependencies cluster volume = case volumeStorage volume of
  LocalPathStorage -> []
  GcePdStorage -> [OrderedAfter (csiStorageClassId cluster)]

-- | The storage a compiled or accepted claim is bound to; 'Nothing' for another kind.
claimStorage :: ManagedResource -> Maybe VolumeStorage
claimStorage resource = case resource ^. #address of
  Kubernetes cluster "" kind (Just _) _
    | nameText kind == "persistentvolumeclaim" ->
        Just (if OrderedAfter (csiStorageClassId cluster) `elem` resource ^. #dependencies then GcePdStorage else LocalPathStorage)
  _ -> Nothing

-- | Why this context cannot take these volumes, before anything is compiled.
gcePdVolumesAvailable :: TargetProfile -> [ScopeId] -> [Volume] -> Either Text ()
gcePdVolumesAvailable profile accepted volumes = case [volumeNameText (volume ^. #name) | volume <- volumes, volumeStorage volume == GcePdStorage] of
  [] -> Right ()
  names
    | profile ^. #mode /= Cloud -> refuse names "need a cloud context; a local context has no Compute Engine disks"
    | not (profile ^. #csiSnapshotsEnabled) && csiSnapshotsScopeId `notElem` accepted ->
        refuse names "need CSI snapshots; enable them with nagarectl context create NAME --force --enable-csi-snapshots --save-plan DIR, then run platform bootstrap"
    | csiSnapshotsScopeId `notElem` accepted -> refuse names "need the disk driver, which is requested but not installed; run platform bootstrap until its stages converge"
    | otherwise -> Right ()
  where
    refuse names reason = Left ("gce-pd volumes " <> T.intercalate ", " names <> " " <> reason)

-- | Every candidate's claims: none may change storage, because Kubernetes cannot move an
-- existing claim to another class, and none may be new on a persistent disk once the
-- context turned the capability off.
volumeStorageAdmits :: Bool -> Map ScopeId ScopeDeclaration -> Map ResourceId ManagedResource -> [ScopeChange] -> Either Text ()
volumeStorageAdmits enabled accepted retained changes = case concatMap judge proposed of
  [] -> Right ()
  refused -> Left (T.intercalate "\n" refused)
  where
    collected = [resource | CollectRetained resource <- changes]
    known =
      Map.fromList
        [ (resource ^. #address, storage)
        | resource <- Map.elems (foldr Map.delete retained collected) <> concatMap members (Map.elems accepted)
        , Just storage <- [claimStorage resource]
        ]
    proposed = [resource | ReplaceScope scope <- changes, resource <- members scope]
    members scope = [resource | bundle <- scopeBundles scope, Managed resource <- bundle ^. #declarations]
    judge resource = case (claimStorage resource, Map.lookup (resource ^. #address) known) of
      (Just wanted, Just held)
        | wanted /= held ->
            [ claimName resource
                <> " is a "
                <> storageClassName held
                <> " claim and cannot become "
                <> storageClassName wanted
                <> "; declare a volume with a new name, copy the data, then remove the old one"
            ]
      (Just GcePdStorage, Nothing)
        | not enabled -> [claimName resource <> " needs a new persistent disk, but CSI snapshots are disabled for this context"]
      _ -> []
    claimName resource = case resource ^. #address of
      Kubernetes _ _ _ (Just namespace) name -> nameText namespace <> "/" <> nameText name
      _ -> resourceIdText (resource ^. #identity)

-- | What a preview says about each separate disk.
gcePdNotice :: [Volume] -> [Text]
gcePdNotice volumes =
  [ "volume "
      <> volumeNameText (volume ^. #name)
      <> " is a separate "
      <> quantityText (volume ^. #size)
      <> " Compute Engine disk, billed for its full size while the claim exists; the context needs CSI snapshots enabled"
  | volume <- volumes
  , volumeStorage volume == GcePdStorage
  ]

-- | Read the live class again before a persistent disk claim is reviewed and before it is
-- created: the claim is immutable, and a class changed by hand would provision another
-- kind of disk under the reviewed name.
guardStorageClass :: (ProviderAddress -> IO (Either Text Value)) -> Map ResourceId (ManagedResource, ByteString) -> Adapter -> Adapter
guardStorageClass readClass specs adapter =
  adapter
    { adapterPrepare = \operation ->
        checked operation >>= either (pure . Left . PrepareRefused (plannedOperationId operation)) (const (adapterPrepare adapter operation))
    , adapterPreflight = \operation prepared -> checked operation >>= either (pure . Left) (const (adapterPreflight adapter operation prepared))
    }
  where
    checked operation
      | plannedAction operation == CreateResource
      , cluster : _ <- [target | identity <- NE.toList (plannedResources operation), Just (resource, _) <- [Map.lookup identity specs], claimStorage resource == Just GcePdStorage, Kubernetes target _ _ _ _ <- [resource ^. #address]] =
          either (Left . ("the live nagare-pd storage class could not be read: " <>)) sameClass <$> readClass (csiStorageClassAddress cluster)
      | otherwise = pure (Right ())
    sameClass = \case
      Object live
        | KM.lookup "provisioner" live == Just (String csiDriverName)
        , KM.lookup "volumeBindingMode" live == Just (String "WaitForFirstConsumer")
        , Just (Object parameters) <- KM.lookup "parameters" live
        , KM.lookup "type" parameters == Just (String "pd-balanced")
        , KM.lookup "csi.storage.k8s.io/fstype" parameters == Just (String "ext4") ->
            Right ()
      _ -> Left "the live nagare-pd storage class differs from the reviewed one; run platform bootstrap to review it"
