-- | EP-299 M1: what federates through a context's one workload identity pool, as
-- derived Pulumi config, and which catalog entries' intent each key belongs to.
module Nagare.Inventory.FederationAccess
  ( FederationKeys (..)
  , noFederation
  , federationKeys
  , federationConfig
  , federationEntryKeys
  )
where

import Data.Aeson (Value)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Nagare.Dsl.Prelude
import Nagare.Inventory.BucketCloudAccess (CloudAppBucket, appBucketConfigKeys, workloadIdentityConfig)
import Nagare.Inventory.Cloud (CloudCatalog (..), CloudCatalogEntry)
import Nagare.Inventory.CsiCloudAccess (csiSnapshotsConfig, forgeVerifierConfig)

-- | An entry hashes only its own keys, so enabling the disk CSI controller leaves
-- every bucket entry's intent as it was.
data FederationKeys = FederationKeys
  { bucketKeys :: ![(Text, Text)]
  -- ^ @nagare:appBuckets@ and @nagare:workloadIdentity@, with a bucket (EP-284).
  , poolKeys :: ![(Text, Text)]
  -- ^ @nagare:workloadIdentity@, when only the controller declares the pool.
  , csiKeys :: ![(Text, Text)]
  -- ^ @nagare:csiSnapshots@.
  , forgeKeys :: ![(Text, Text)]
  -- ^ @nagare:forgeVerifier@ (EP-300).
  }
  deriving stock (Eq, Show, Generic)

noFederation :: FederationKeys
noFederation = FederationKeys [] [] [] []

-- | From the project, context and project number, the accepted buckets, whether the
-- controller and the Forge verifier are declared, and the cluster's issuer and signing keys.
federationKeys :: Text -> Text -> Text -> [CloudAppBucket] -> Bool -> Bool -> (Text, Value) -> Either Text FederationKeys
federationKeys project context projectNumber buckets csi forge issuer =
  FederationKeys
    <$> appBucketConfigKeys project context (Just issuer) buckets
    <*> (if csi && null buckets then pure <$> workloadIdentityConfig issuer else Right [])
    <*> (if csi then pure <$> csiSnapshotsConfig context projectNumber else Right [])
    <*> (if csi && forge then pure <$> forgeVerifierConfig context projectNumber else Right [])

-- | The stack's config, each key once.
federationConfig :: FederationKeys -> [(Text, Text)]
federationConfig keys = Map.toList (Map.fromList (keys ^. #bucketKeys <> keys ^. #poolKeys <> keys ^. #csiKeys <> keys ^. #forgeKeys))

-- | The keys an entry's intent hashes. The controller's own entries leave out the
-- signing keys: a rotation rewrites the provider alone.
federationEntryKeys :: CloudCatalog -> FederationKeys -> CloudCatalogEntry -> [(Text, Text)]
federationEntryKeys catalog keys entry
  | entry `elem` catalogAppBuckets catalog = keys ^. #bucketKeys
  | entry `elem` catalogForgeVerifier catalog = keys ^. #forgeKeys
  | entry `notElem` catalogCsiSnapshots catalog = []
  | entry `elem` catalogWorkloadIdentityTemplate catalog = keys ^. #poolKeys
  | otherwise = keys ^. #csiKeys
