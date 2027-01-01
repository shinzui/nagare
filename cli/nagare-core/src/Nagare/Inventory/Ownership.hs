-- | Who owns a resource at given scope revisions, read from the declarations
-- and never from the resource's ID (IR-70). An ID is stable: it keeps the
-- scope that created the resource after another scope has taken it over, so the
-- same ID can have different owners at different revisions.
module Nagare.Inventory.Ownership
  ( Ownership
  , composedOwnership
  , resourceOwners
  , plannedOwners
  , operationOwners
  , desiredScopes
  , movedBetween
  )
where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Dsl.Prelude
import Nagare.Inventory.Adapter
  ( OperationAction (MigrateResource, RetireResource)
  , PlannedOperation (plannedAction, plannedResources)
  )
import Nagare.Inventory.Plan.Types
  ( MigrationProof (migrationProofOwner)
  , RetentionProof (retentionOwner)
  , ReviewDocument (reviewCollections, reviewDesiredRevisions, reviewMigrations)
  )
import Nagare.Inventory.ScopeMember (decodeScopeMember)
import Nagare.Inventory.Store (ScopeRevision (revisionDigest))
import Nagare.Resource.Inventory
  ( Declaration (Managed)
  , ScopeDeclaration
  , composedDeclarations
  , declarationId
  , scopeBundles
  )
import Nagare.Resource.Types (ContentDigest, ResourceId, ScopeId, resourceIdText)

-- | The owners of every declared resource at one set of scope revisions.
newtype Ownership = Ownership (Map ResourceId (Set ScopeId))
  deriving stock (Eq, Show)

-- | The ownership the composed scopes declare. A managed resource belongs to
-- its declared owner, including one composed from several scopes'
-- contributions. An external resource or an observed child belongs to each
-- scope that declares it. Two managed owners of one ID are corrupt evidence.
composedOwnership :: Map ScopeId ScopeDeclaration -> Either Text Ownership
composedOwnership scopes = do
  composed <- first (T.pack . show) (composedDeclarations scopes)
  let managed = Map.fromListWith (<>) [(resource ^. #identity, Set.singleton (resource ^. #owner)) | Managed resource <- composed]
      declared =
        Map.fromListWith
          (<>)
          [ (declarationId declaration, Set.singleton scope)
          | (scope, declaration') <- Map.toAscList scopes
          , bundle <- scopeBundles declaration'
          , declaration <- bundle ^. #declarations
          ]
  case [resource | (resource, owners) <- Map.toAscList managed, Set.size owners > 1] of
    resource : _ -> Left ("several scopes own " <> resourceIdText resource)
    [] -> Right (Ownership (Map.union managed declared))

-- | The owners of a resource. An ID the scopes do not declare has none to
-- report, which is an error and never an empty answer.
resourceOwners :: Ownership -> ResourceId -> Either Text (Set ScopeId)
resourceOwners (Ownership owners) resource =
  maybe (Left ("no reviewed scope declares " <> resourceIdText resource)) Right (Map.lookup resource owners)

-- | The owners of one resource of a reviewed operation. A collection's
-- resource belongs to the scope its retention proof names, and a migration
-- stage's to the scope its source proof names; every other operation acts on
-- the review's desired declarations.
plannedOwners :: ReviewDocument -> Ownership -> PlannedOperation -> ResourceId -> Either Text (Set ScopeId)
plannedOwners document ownership operation resource = case plannedAction operation of
  RetireResource | Just proof <- Map.lookup resource (reviewCollections document) -> Right (Set.singleton (retentionOwner proof))
  MigrateResource _ | Just proof <- Map.lookup resource (reviewMigrations document) -> Right (Set.singleton (migrationProofOwner proof))
  _ -> resourceOwners ownership resource

-- | The distinct owners of all of a reviewed operation's resources.
operationOwners :: ReviewDocument -> Ownership -> PlannedOperation -> Either Text (Set ScopeId)
operationOwners document ownership operation =
  Set.unions <$> traverse (plannedOwners document ownership operation) (NE.toList (plannedResources operation))

-- | A review's desired scopes, decoded from the members its bundle holds.
desiredScopes :: ReviewDocument -> Map ContentDigest ByteString -> Either Text (Map ScopeId ScopeDeclaration)
desiredScopes document members = Map.traverseWithKey decoded (reviewDesiredRevisions document)
  where
    decoded scope revision =
      let digest = revisionDigest revision
       in first (T.pack . show) (decodeScopeMember scope digest (Map.lookup digest members))

-- | For each resource both revisions declare under different owners, every
-- scope that owns it at either.
movedBetween :: Ownership -> Ownership -> [Set ScopeId]
movedBetween (Ownership earlier) (Ownership later) =
  [owners <> owners' | (owners, owners') <- Map.elems (Map.intersectionWith (,) earlier later), owners /= owners']
