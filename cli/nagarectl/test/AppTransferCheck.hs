-- | A protected Application can carry its existing standalone identities and native bytes forward.
module AppTransferCheck (checkProtectedServiceTransfer) where

import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Nagare.Dsl.Prelude
import Nagare.Dsl.Types (serviceNameText)
import Nagare.Inventory.Application
  ( ApplicationScopeInput (..)
  , acceptedApplicationReleaseLogWithIdentity
  , compileApplicationRetryWithServiceIdentity
  , compileApplicationScope
  , compileStandaloneServiceWithRelease
  )
import Nagare.Resource.Application (applicationScopeId)
import Nagare.Resource.Inventory
  ( ManagedResource
  , ResourceBundle (contributions)
  , ScopeDeclaration
  , mkScopeSnapshot
  , scopeBundles
  , scopeId
  )
import Nagare.Resource.Types (ContextBinding (ContextBinding), ResourceId, ScopeId, mkContextId, mkName, mkScopeGeneration)
import Nagare.Static.Release (addRelease)
import Test.Tasty.HUnit ((@?=))

checkProtectedServiceTransfer ::
  ScopeId ->
  ApplicationScopeInput ->
  IO (ScopeDeclaration, Map ResourceId (ManagedResource, ByteString))
checkProtectedServiceTransfer serviceOwner input = do
  let app = scopeApplication input
  service <- maybe (fail "fixture has no protected Service") pure (app ^. #service)
  let protectedService = service & #databases .~ [] & #brokers .~ [] & #access .~ app ^. #access
      transferApp =
        app
          & #name
          .~ protectedService
          ^. #name
          & #env
          .~ Map.empty
          & #workers
          .~ []
          & #databases
          .~ []
          & #service
          ?~ protectedService
      rollout = scopeRollout input & #appName .~ serviceNameText (service ^. #name) & #appEnv .~ Map.empty
      transferInput = input {scopeApplication = transferApp, scopeRollout = rollout, scopeDatabaseRecovery = Map.empty}
      (prior, release) = scopeRelease input
      cluster = scopeCluster input
  (previous, previousNative) <-
    either (fail . show) pure $
      compileStandaloneServiceWithRelease
        serviceOwner
        protectedService
        rollout
        cluster
        (scopeNamespace input)
        (scopeImage input)
        Map.empty
        Map.empty
        Map.empty
        Map.empty
        Map.empty
        Map.empty
        (scopeAccessBinding input)
        prior
        release
        (scopeSource input)
  (transferredScopes, transferredNative) <-
    either (fail . show) pure $
      compileApplicationRetryWithServiceIdentity (Just serviceOwner) (const False) transferInput
  transferred <- case transferredScopes of
    [scope] -> pure scope
    _ -> fail "expected one transferred Application"
  owner <- either (fail . show) pure (applicationScopeId transferApp)
  scopeId transferred @?= owner
  Map.map snd transferredNative @?= Map.map snd previousNative
  concatMap contributions (scopeBundles transferred) @?= concatMap contributions (scopeBundles previous)
  binding <- either (fail . show) pure (ContextBinding <$> mkContextId "transfer-fixture" <*> mkName "project")
  generation <- either (fail . show) pure (mkScopeGeneration 1)
  snapshot <-
    either (fail . show) pure $
      mkScopeSnapshot binding (Map.singleton owner (generation, transferred)) Map.empty
  acceptedApplicationReleaseLogWithIdentity (Just serviceOwner) snapshot transferredNative transferApp cluster
    @?= Right (addRelease release prior)
  either (fail . show) pure (compileApplicationScope input)
