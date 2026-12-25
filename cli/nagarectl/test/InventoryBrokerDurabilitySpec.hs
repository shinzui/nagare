module InventoryBrokerDurabilitySpec (brokerDurabilityTests) where

import Control.Monad (forM_)
import Data.Aeson (object, (.=))
import Data.ByteString qualified as BS
import Data.Either (isLeft)
import Data.Generics.Labels ()
import Data.IORef
import Data.List.NonEmpty (NonEmpty (..))
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Nagare.Dsl.Broker (BrokerDurability (..), withBrokerDurability)
import Nagare.Dsl.Load (loadBroker)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapter
import Nagare.Inventory.Adapters.Kubernetes
import Nagare.Inventory.Adapters.KubernetesRuntime (statefulSetReady)
import Nagare.Inventory.Components.Foundation
import Nagare.Inventory.DataService
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Inventory.Plan
import Nagare.Inventory.Store
import Nagare.Resource.Inventory
import Nagare.Resource.Policy (RecoveryIntent (..), mkSecretRef)
import Nagare.Resource.Types
import Test.Tasty
import Test.Tasty.HUnit

brokerDurabilityTests :: TestTree
brokerDurabilityTests = testCase "broker durability transition preserves claims and waits for one rollout" $ do
  fixture <- loadBroker "../nagare-dsl/test/fixtures/broker/redpanda/nagare/Config.hs" >>= right
  let platform = ok (mkScopeId Platform "foundation")
      cluster = mintResourceId platform (ok (mkLogicalKey "cluster")) (ok (mkName "resource"))
      ns = mintResourceId platform (ok (mkLogicalKey "foundation")) (ok (mkName "namespace-personal"))
      recovery = RecoveryIntent (ok (mkName "backup")) (mkSecretRef (ok (mkName "key")) (ok (mkName "v1")) :| [])
  (bundle, _) <- compileFoundation (FoundationInput platform cluster "../../cluster/bootstrap/job-runs/resourcequota.yaml" []) >>= right
  foundation <- right (mkScopeDeclaration platform [bundle])
  forM_ [fixture, fixture & #topics .~ [], fixture & #logicalKey .~ Just (ok (mkLogicalKey "pinned"))] $ \legacy -> do
    let durable = withBrokerDurability BrokerDurable legacy
        owner = ok (mkScopeId Standalone (if isJust (legacy ^. #logicalKey) then "broker-pinned" else "broker-events"))
        compile broker = ok (compileStandaloneBroker broker owner cluster ns recovery (SourceLocation "test" "broker"))
        (before, old) = compile legacy
        (after, new) = compile durable
        target = ok (brokerStatefulSetId durable owner)
        members scope = Map.fromList [(r ^. #identity, r) | b <- scopeBundles scope, Managed r <- declarations b]
        review = reviewBrokerDurability
    Map.delete target old @?= Map.delete target new
    Map.delete target (members before) @?= Map.delete target (members after)
    let original = members before Map.! target
    ((members after Map.! target) & #spec .~ original ^. #spec) @?= original
    brokerTopicChangeRequiresReview after before @?= False
    review legacy Nothing False before old @?= Right Nothing
    review durable Nothing True before old @?= Right (Just "broker durability development -> durable")
    review legacy (Just BrokerDevelopment) True after new @?= Right (Just "broker durability durable -> development")
    review durable Nothing False after new @?= Right Nothing
    assertBool "accepted unsafe transition or missing evidence" $
      all
        isLeft
        [ review durable Nothing False before old
        , review legacy Nothing True after new
        , review legacy (Just BrokerDevelopment) False after new
        , review durable Nothing True before Map.empty
        , review durable Nothing True before new
        , review durable Nothing True before (Map.adjust (\(r, _) -> (r, "{}")) target old)
        ]
    operations <- planned foundation before after
    map (\op -> (plannedAction op, plannedResources op)) operations @?= [(UpdateResource, target :| [])]
    repeatPlan <- planned foundation after after
    map plannedAction repeatPlan @?= []
    [operation] <- pure operations
    rollout target operation (snd (old Map.! target)) new

planned :: ScopeDeclaration -> ScopeDeclaration -> ScopeDeclaration -> IO [PlannedOperation]
planned foundation prior requested = do
  store <- newMemoryStore
  let generation = ok (mkScopeGeneration 1)
      binding = ContextBinding context (ok (mkName "project"))
      snapshot = ok (mkScopeSnapshot binding (Map.fromList [(scopeId s, (generation, s)) | s <- [foundation, prior]]) Map.empty)
      dummy = ok (mkScopeDeclaration (ok (mkScopeId Standalone "dummy")) [])
      candidate = ok (composeInventory snapshot (ReplaceScope requested :| []))
      uid r = ok (mkPhysicalIdentity ("uid-" <> resourceIdText r))
  _ <- initializeStore store binding "durability" >>= right
  priorHead <- seedInventoryHistory store (ok (composeInventory snapshot (ReplaceScope dummy :| []))) >>= right
  let recorded = Map.fromList [(r ^. #identity, uid (r ^. #identity)) | s <- [foundation, prior], b <- scopeBundles s, Managed r <- declarations b]
  _ <- replaceHeadIfGenerationMatches store (Just (headGeneration priorHead)) priorHead {headGeneration = headGeneration priorHead + 1, headIncarnations = recorded} >>= right
  history <- loadInventoryPlanningHistory store candidate >>= right
  let required = requiredResources (observationRequirements candidate history)
      observed = ok (observationSet [(r, ObservedPresent (uid r)) | r <- Set.toList required])
  proposalOperations <$> right (planChanges candidate noLifecycleDecisions history observed)

rollout :: ResourceId -> PlannedOperation -> BS.ByteString -> Map.Map ResourceId (ManagedResource, BS.ByteString) -> Assertion
rollout target operation previous native = do
  let uid = ok (mkPhysicalIdentity ("uid-" <> resourceIdText target))
      old = contentDigest previous
      new = contentDigest (snd (native Map.! target))
      ready :: Int -> Int -> Int -> Bool
      ready observed running updated =
        statefulSetReady $
          object
            [ "metadata" .= object ["generation" .= (2 :: Int)]
            , "spec" .= object ["replicas" .= (1 :: Int)]
            , "status" .= object ["observedGeneration" .= observed, "readyReplicas" .= running, "updatedReplicas" .= updated]
            ]
  map (\(o, r, u) -> ready o r u) [(1, 1, 1), (2, 1, 0), (2, 0, 1), (2, 1, 1)] @?= [False, False, False, True]
  state <- newIORef (KubernetesPresent uid "1" (Just target) old, Just old)
  count <- newIORef (0 :: Int)
  let ops = KubernetesAdapterOps context (const (readIORef state)) $ \_ -> do
        modifyIORef' count (+ 1)
        writeIORef state (KubernetesNotReady uid "2" (Just target) new, Just new)
        pure (AdapterEffectAmbiguous "reply lost")
      adapter = mkKubernetesAdapter native ops
  prepared <- adapterPrepare adapter operation >>= right
  let summary = preparedPublicSummary prepared
  assertBool "missing review impact" $ all (\t -> T.isInfixOf t summary) ["durability durable", "write_caching_default=false", "interrupts service"]
  assertBool "leaked private script" (not (T.isInfixOf "/usr/bin/rpk" summary))
  adapterExecute adapter operation prepared >>= (@?= AdapterEffectAmbiguous "reply lost")
  adapterVerify adapter operation prepared >>= assertBool "failed hook converged" . isLeft
  adapterRecover adapter operation prepared >>= \case
    RecoveryUnresolved _ -> pure ()
    other -> assertFailure (show other)
  writeIORef state (KubernetesPresent uid "3" (Just target) new, Just new)
  proof <- adapterVerify adapter operation prepared >>= right
  adapterRecover adapter operation prepared >>= (@?= RecoveryProvedComplete proof)
  writeIORef state (KubernetesPresent (ok (mkPhysicalIdentity "replacement")) "4" (Just target) new, Just new)
  adapterVerify adapter operation prepared >>= assertBool "replacement verified" . isLeft
  adapterRecover adapter operation prepared >>= \case
    RecoveryUnresolved _ -> pure ()
    other -> assertFailure (show other)
  readIORef count >>= (@?= 1)

context :: ContextId
context = ok (mkContextId "fixture")

ok :: (Show e) => Either e a -> a
ok = either (error . show) id

right :: (Show e) => Either e a -> IO a
right = either (fail . show) pure
