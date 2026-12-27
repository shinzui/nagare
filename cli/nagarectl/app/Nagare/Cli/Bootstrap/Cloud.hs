-- | Bootstrap / Cloud. Executable-private CLI boundary.
module Nagare.Cli.Bootstrap.Cloud
  ( buildCloudStageCandidate
  )
where

import Control.Exception (IOException, try)
import Control.Monad (forM)
import Data.Generics.Labels ()
import Data.List.NonEmpty qualified as NE
import Data.Map qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Cli.Bootstrap.CsiIdentity (requireUnclaimedCsiIdentity)
import Nagare.Cli.Inventory.CloudCatalog (loadCloudCatalog)
import Nagare.Cli.Inventory.Foundation (foundationCsiPhase, foundationDeployerKeys, foundationFederationKeys, foundationForgeDeclared, foundationImageLink)
import Nagare.Cli.Runtime.Error (dieT)
import Nagare.Cli.Runtime.Posture (ActivePosture (..))
import Nagare.Context.Posture (WebRules (WebRulesAbsent))
import Nagare.Dsl.ContentDomain (contentDomainSlug)
import Nagare.Dsl.Prelude
import Nagare.Init (seedKeysFor, servedContentDomains)
import Nagare.Inventory.Adapters.PulumiRuntime
  ( decodePhysicalResources
  )
import Nagare.Inventory.BucketCloudAccess (catalogAppBucketGrants, cloudAppBuckets)
import Nagare.Inventory.Cloud qualified as InventoryCloud
import Nagare.Inventory.CsiCloudAccess (csiCloudDeclared, csiFederationAccepted)
import Nagare.Inventory.DeployerCloudAccess (cloudDelegatedDeployers)
import Nagare.Inventory.Digest qualified as InventoryDigest
import Nagare.Inventory.FederationAccess (federationEntryKeys)
import Nagare.Inventory.VmPower (retainVmPowerIntents)
import Nagare.Platform.Workspace (PlatformWorkspace)
import Nagare.Resource.Inventory qualified as ResourceInventory
import Nagare.Resource.Policy qualified as ResourcePolicy
import Nagare.Resource.Reference qualified as ResourceReference
import Nagare.Resource.Types qualified as Resource
import Nagare.Target (ActiveTarget, IngressMode (IngressCloudflareTunnel), Mode (Cloud), contextNameText)
import System.Exit (ExitCode (ExitFailure, ExitSuccess))
import System.Process (readProcessWithExitCode)

-- Admit one dependency layer per review. Every member of an admitted layer
-- has its own journal operation; later registrations remain explicit native
-- bookkeeping until their prerequisites have receipts.
buildCloudStageCandidate ::
  ActivePosture ->
  ActiveTarget ->
  PlatformWorkspace ->
  ResourceInventory.ScopeSnapshot ->
  IO (Maybe ResourceInventory.CompositionCandidate)
buildCloudStageCandidate current active workspace snapshot
  | active ^. #profile . #mode /= Cloud = pure Nothing
  | otherwise = do
      (catalogBytes, loadedCatalog) <- loadCloudCatalog workspace
      let ActivePosture {posture = ingressPosture, retainedDnsName = retained} = current
      let rawCatalog = if ingressPosture ^. #webRules == WebRulesAbsent then InventoryCloud.withTunnelPerimeter retained loadedCatalog else loadedCatalog
      let profile = active ^. #profile
          acceptedScopes = map snd (Map.elems (ResourceInventory.snapshotScopes snapshot))
      -- EP-248 D6: one principal per accepted, active delegation, as the
      -- foundation stack's derived config declares them.
      deployerKeys <- foundationDeployerKeys active acceptedScopes
      -- EP-284, EP-299: the derived config of the buckets and the disk CSI
      -- controller, which their entries' intent hashes.
      federation <- foundationFederationKeys active acceptedScopes
      let csiPhase = foundationCsiPhase active acceptedScopes
      -- The controller's grant trusts whoever may create its Kubernetes account.
      when (csiCloudDeclared csiPhase && not (csiFederationAccepted acceptedScopes)) (requireUnclaimedCsiIdentity active snapshot)
      catalog <-
        either
          dieT
          pure
          ( Right . InventoryCloud.withForgeVerifier (foundationForgeDeclared active acceptedScopes) . InventoryCloud.withCsiSnapshots (csiCloudDeclared csiPhase)
              =<< InventoryCloud.withAppBuckets (catalogAppBucketGrants (cloudAppBuckets acceptedScopes))
              =<< InventoryCloud.withContentDomains (map contentDomainSlug (servedContentDomains profile ingressPosture))
              =<< InventoryCloud.withDelegatedDeployers
                (map (^. #name) (cloudDelegatedDeployers profile acceptedScopes))
                ( InventoryCloud.withCloudInstanceName
                    (either (error . T.unpack) (\name -> name) (Resource.mkName (profile ^. #instanceName)))
                    rawCatalog
                )
          )
      imageLink <-
        foundationImageLink
          active
          ( concatMap
              (concatMap ResourceInventory.declarations . ResourceInventory.scopeBundles . snd)
              (Map.elems (ResourceInventory.snapshotScopes snapshot))
          )
      let owner =
            either
              (error . T.unpack)
              (\scope -> scope)
              (Resource.mkScopeId Resource.Platform "cloud")
          entries =
            InventoryCloud.selectedCloudCatalog
              (profile ^. #nixCacheEnabled)
              (isJust imageLink)
              (profile ^. #cdnEnabled)
              (profile ^. #adminApiEnabled)
              (profile ^. #lifecycleEventsEnabled)
              catalog
          acceptedMembers = case Map.lookup owner (ResourceInventory.snapshotScopes snapshot) of
            Nothing -> []
            Just (_, scope) ->
              [ member
              | bundle <- ResourceInventory.scopeBundles scope
              , ResourceInventory.Managed member <- ResourceInventory.declarations bundle
              ]
          acceptedUrns =
            Set.fromList
              [ urn
              | member <- acceptedMembers
              , Resource.PulumiUrn urn <- [member ^. #address]
              ]
      stack <-
        either
          dieT
          pure
          ( Resource.mkName
              (contextNameText (active ^. #contextName))
          )
      project <- either dieT pure (Resource.mkName (profile ^. #project))
      context <-
        either
          dieT
          pure
          ( Resource.mkContextId
              (contextNameText (active ^. #contextName))
          )
      catalogUrns <-
        either
          dieT
          pure
          (traverse (InventoryCloud.cloudCatalogUrn stack catalog) entries)
      let expectedUrns = Set.fromList catalogUrns
      unless
        ( Set.isSubsetOf acceptedUrns expectedUrns
            && length acceptedMembers == Set.size acceptedUrns
        )
        (dieT "accepted cloud scope differs from the selected Pulumi resource catalog")
      exported <-
        try
          ( readProcessWithExitCode
              "pulumi"
              [ "-C"
              , workspace ^. #pulumiDir
              , "stack"
              , "export"
              , "--stack"
              , T.unpack (Resource.nameText stack)
              , "--show-secrets=false"
              ]
              ""
          )
          >>= \case
            Left (err :: IOException) ->
              dieT
                ("could not inspect reviewed cloud stack: " <> T.pack (show err))
            Right (ExitFailure code, _, err) ->
              dieT
                ("reviewed cloud stack export failed (exit " <> T.pack (show code) <> "): " <> T.pack err)
            Right (ExitSuccess, out, _) -> pure out
      physical <-
        either
          dieT
          pure
          (decodePhysicalResources (TE.encodeUtf8 (T.pack exported)))
      let missing =
            [ urn
            | urn <- catalogUrns
            , not (Set.member urn acceptedUrns && Map.member urn physical)
            ]
          intentDigest entry =
            InventoryDigest.contentDigest
              ( catalogBytes
                  <> TE.encodeUtf8
                    ( T.pack
                        ( show
                            ( seedKeysFor profile ingressPosture retained
                                <> [ ("nagare:nagareImageSelfLink", link)
                                   | entry `elem` InventoryCloud.catalogImageEnabled catalog
                                   , link <- maybe [] pure imageLink
                                   ]
                                <> [ key
                                   | entry `elem` InventoryCloud.catalogDelegatedDeployers catalog
                                   , key <- deployerKeys
                                   ]
                                <> federationEntryKeys catalog federation entry
                            )
                        )
                    )
              )
          -- A delegated deployer's accepted members whose intent moved: a
          -- revoked delegation disables its account in place (EP-248 D7), so
          -- the stage is planned although nothing is missing. Other entries
          -- hash the whole catalog into their intent, so they are left to a
          -- missing member, as before.
          acceptedSpecs = Map.fromList [(urn, member ^. #spec) | member <- acceptedMembers, Resource.PulumiUrn urn <- [member ^. #address]]
          deployerDrift =
            [ urn
            | (entry, urn) <- zip entries catalogUrns
            , entry `elem` InventoryCloud.catalogDelegatedDeployers catalog
            , Just spec <- [Map.lookup urn acceptedSpecs]
            , spec /= ResourceInventory.NativeObject (intentDigest entry)
            ]
          -- EP-284: a retired bucket disables its accounts, a changed rule or a rebuilt
          -- cluster's JWKS changes its config, so their drift plans the stage too.
          bucketDrift =
            [ urn
            | (entry, urn) <- zip entries catalogUrns
            , entry `elem` InventoryCloud.catalogAppBuckets catalog || entry `elem` InventoryCloud.catalogCsiSnapshots catalog || entry `elem` InventoryCloud.catalogForgeVerifier catalog
            , Just spec <- [Map.lookup urn acceptedSpecs]
            , spec /= ResourceInventory.NativeObject (intentDigest entry)
            ]
          -- EP-243: a move disables the web rules in place, a change only the seed carries, so their
          -- drift plans the stage too.
          webRuleDrift =
            [ urn
            | (entry, urn) <- zip entries catalogUrns
            , Resource.nameText (InventoryCloud.catalogKey entry) `elem` InventoryCloud.tunnelWebRuleKeys
            , Just spec <- [Map.lookup urn acceptedSpecs]
            , spec /= ResourceInventory.NativeObject (intentDigest entry)
            ]
      case missing <> deployerDrift <> bucketDrift <> webRuleDrift of
        [] -> pure Nothing
        _ -> do
          let admitted = entries
              resourceId entry =
                Resource.mintResourceId
                  owner
                  ( either
                      (error . T.unpack)
                      (\key -> key)
                      (Resource.mkLogicalKey (Resource.nameText (InventoryCloud.catalogKey entry)))
                  )
                  (InventoryCloud.catalogNativeName entry)
              stackOwner =
                either
                  (error . T.unpack)
                  (\scope -> scope)
                  (Resource.mkScopeId Resource.Platform "cloud-foundation")
              stackId =
                Resource.mintResourceId
                  stackOwner
                  (either (error . T.unpack) (\key -> key) (Resource.mkLogicalKey "pulumi-stack"))
                  stack
          resources <- forM admitted $ \entry -> do
            urn <- either dieT pure (InventoryCloud.cloudCatalogUrn stack catalog entry)
            key <-
              either
                dieT
                pure
                ( Resource.mkLogicalKey
                    (Resource.nameText (InventoryCloud.catalogKey entry))
                )
            let predecessors =
                  [ resourceId prior
                  | prior <- admitted
                  , InventoryCloud.catalogLayer prior < InventoryCloud.catalogLayer entry
                  ]
                dependencies =
                  map
                    ResourceReference.OrderedAfter
                    (if null predecessors then [stackId] else predecessors)
            pure
              ( InventoryCloud.CloudResource
                  key
                  (InventoryCloud.catalogNativeName entry)
                  (InventoryCloud.PulumiAddress urn)
                  []
                  (intentDigest entry)
                  ResourcePolicy.Protect
                  ResourcePolicy.Stateless
                  ResourcePolicy.Public
                  dependencies
                  ( Resource.SourceLocation
                      "infra/pulumi/resource-catalog.json"
                      (Resource.nameText (InventoryCloud.catalogNativeName entry))
                  )
                  (InventoryCloud.catalogNativeType entry)
                  (InventoryCloud.catalogNativeName entry)
                  urn
                  InventoryCloud.ManagedRegistration
              )
          compiled <-
            either
              (dieT . T.pack . show)
              pure
              ( InventoryCloud.compileCloudScope
                  (InventoryCloud.CloudDeclarationBundle 1 context project stack owner resources)
              )
          scope <- case Map.lookup owner (ResourceInventory.snapshotScopes snapshot) of
            Nothing -> pure compiled
            Just (_, prior) -> either dieT pure (retainVmPowerIntents prior compiled)
          Just
            <$> either
              (dieT . T.pack . show)
              pure
              ( ResourceInventory.composeInventory
                  snapshot
                  (ResourceInventory.ReplaceScope scope NE.:| [])
              )
