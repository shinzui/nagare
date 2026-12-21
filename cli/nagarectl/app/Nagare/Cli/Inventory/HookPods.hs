-- | IR-66: after a converged review that ran a pre-deploy hook, delete the Pods
-- of that task's earlier completed hooks.
module Nagare.Cli.Inventory.HookPods
  ( retireHookPods
  , retireHookPodsAfterReview
  )
where

import Control.Exception (SomeAsyncException, SomeException, fromException, throwIO, try)
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Nagare.Cli.Runtime.Cluster (guardKubernetesContext)
import Nagare.Dsl.Prelude
import Nagare.Inventory.Application (isHookScope)
import Nagare.Inventory.Command qualified as Inventory
import Nagare.Inventory.HookPods (acceptedHookJobs, retireSupersededHookPods)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (KubernetesRuntimeConfig))
import Nagare.Inventory.Plan (ReviewDocument, loadInventoryHistory, reviewBaseRevisions, reviewDesiredRevisions)
import Nagare.Resource.Types (ScopeId, mkContextId)
import Nagare.Target (ActiveTarget, contextNameText)
import System.IO (stderr)

-- | 'retireHookPods' for the scopes a review changed.
retireHookPodsAfterReview :: ActiveTarget -> ReviewDocument -> IO ()
retireHookPodsAfterReview active document =
  retireHookPods active (Map.keysSet (Map.differenceWith changed (reviewDesiredRevisions document) (reviewBaseRevisions document)))
  where
    changed desired base = if desired == base then Nothing else Just desired

-- | Reports on stderr and never fails: the release has converged, and the next
-- deploy retires whatever this one could not.
retireHookPods :: ActiveTarget -> Set ScopeId -> IO ()
retireHookPods active scopes = unless (Set.null hooks) $ do
  outcome <- try run
  case outcome of
    Right () -> pure ()
    Left (failure :: SomeException)
      | Just (_ :: SomeAsyncException) <- fromException failure -> throwIO failure
      | otherwise -> report "not retired; the next deploy retries"
  where
    hooks = Set.filter isHookScope scopes
    report line = TIO.hPutStrLn stderr ("superseded hook Pods: " <> line)
    run = do
      let name = contextNameText (active ^. #contextName)
      opened <- Inventory.openTargetStoreReadOnly active
      loaded <- either (pure . Left . T.show) (fmap (first T.show) . loadInventoryHistory) opened
      case (,) <$> loaded <*> mkContextId name of
        Left reason -> report ("not retired (" <> reason <> "); the next deploy retries")
        Right (history, context) -> do
          result <- retireSupersededHookPods (KubernetesRuntimeConfig context name (fmap (() <$) (guardKubernetesContext active))) (acceptedHookJobs history hooks)
          unless (null (result ^. #deleted)) (report ("deleted " <> T.show (length (result ^. #deleted))))
          mapM_ (\reason -> report ("not retired (" <> reason <> "); the next deploy retries")) (result ^. #problems)
