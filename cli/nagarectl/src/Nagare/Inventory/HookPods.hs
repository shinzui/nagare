-- | IR-66: the Pods of superseded pre-deploy hooks. Every release leaves its
-- completed hook Job in accepted history, and the Job's exited container keeps
-- that release's image out of reach of both image prunes. After a deploy
-- converges, the terminal Pods of a task's earlier completed hook Jobs are
-- deleted. The Jobs, their proofs and the newest completed hook's Pod stay, as
-- does every Pod of a failed or unfinished Job.
module Nagare.Inventory.HookPods
  ( HookJob (..)
  , RetiredPods (..)
  , acceptedHookJobs
  , retireSupersededHookPods
  )
where

import Data.Aeson (Value, eitherDecodeStrict', object, withObject, (.=))
import Data.Aeson.Types (Object, Parser, parseEither, (.:), (.:?))
import Data.Generics.Labels ()
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime)
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Inventory.Adapters.KubernetesReadiness (jobCompleted)
import Nagare.Inventory.Application.Tasks (isHookScope)
import Nagare.Inventory.KubernetesTransport (KubernetesRuntimeConfig (runtimeGuard), invokeKubectl)
import Nagare.Inventory.Plan (InventoryHistory, historyAccepted, historyConverged, historyHead)
import Nagare.Inventory.Store (headIncarnations)
import Nagare.Resource.Canonical (canonicalValue)
import Nagare.Resource.Inventory (Declaration (Managed), declarations, scopeBundles, scopeOverrides)
import Nagare.Resource.Types (PhysicalIdentity, ProviderAddress (Kubernetes), ScopeId, nameText, physicalIdentityText)
import System.Exit (ExitCode (..))

-- | An accepted pre-deploy hook Job whose completion is proved, with the UID
-- recorded when it was created.
data HookJob = HookJob
  { namespace :: !Text
  , task :: !Text
  , name :: !Text
  , uid :: !PhysicalIdentity
  }
  deriving stock (Eq, Ord, Show, Generic)

-- | The deleted Pods, as @namespace/name@, and what could not be done.
data RetiredPods = RetiredPods
  { deleted :: ![Text]
  , problems :: ![Text]
  }
  deriving stock (Eq, Show, Generic)

instance Semigroup RetiredPods where
  RetiredPods leftDeleted leftProblems <> RetiredPods rightDeleted rightProblems =
    RetiredPods (leftDeleted <> rightDeleted) (leftProblems <> rightProblems)

instance Monoid RetiredPods where
  mempty = RetiredPods [] []

-- | The proved hook Jobs of every task that one of these scopes ran a hook of,
-- one list per task. A Job without a recorded UID is left out: it is never
-- taken for the accepted one (ADR 27).
acceptedHookJobs :: InventoryHistory -> Set ScopeId -> [[HookJob]]
acceptedHookJobs history changed =
  [ map snd jobs
  | jobs <- Map.elems tasks
  , any ((`Set.member` changed) . fst) jobs
  ]
  where
    tasks = Map.fromListWith (<>) [((job ^. #namespace, job ^. #task), [(scope, job)]) | (scope, job) <- proved]
    proved =
      [ (scope, HookJob (nameText namespace') task' (nameText name') uid')
      | (scope, (revision, declaration)) <- Map.toList (historyAccepted history)
      , isHookScope scope
      , Map.lookup scope (historyConverged history) == Just revision
      , Just task' <- [Map.lookup "task" (scopeOverrides declaration)]
      , bundle <- scopeBundles declaration
      , Managed member <- declarations bundle
      , Kubernetes _ "batch" kind (Just namespace') name' <- [member ^. #address]
      , nameText kind == "job"
      , Just uid' <- [Map.lookup (member ^. #identity) (headIncarnations (historyHead history))]
      ]

-- | Delete the terminal Pods of every Job but the newest of each task's
-- completed ones. The live Job must carry the recorded UID and be Complete, a
-- Pod must be controlled by exactly that Job, and each DELETE carries the
-- Pod's UID, so a replaced Job or Pod is left alone.
retireSupersededHookPods :: KubernetesRuntimeConfig -> [[HookJob]] -> IO RetiredPods
retireSupersededHookPods config tasks
  | Map.null byNamespace = pure mempty
  | otherwise =
      runtimeGuard config >>= \case
        Left reason -> pure (problem ("cluster guard refused: " <> reason))
        Right () -> mconcat <$> traverse (uncurry retireIn) (Map.toList byNamespace)
  where
    problem reason = RetiredPods [] [reason]
    -- A task with one completed hook has nothing superseded.
    byNamespace = Map.fromListWith (<>) [(job ^. #namespace, [jobs]) | jobs@(job : _ : _) <- tasks]
    retireIn ns jobs = do
      live <- list (["get", "job"] <> map (T.unpack . (^. #name)) (concat jobs) <> ["--namespace", T.unpack ns, "-o", "json", "--ignore-not-found"])
      case live >>= traverse completedJob of
        Left reason -> pure (problem reason)
        Right found -> do
          let superseded = Set.unions (map (supersededJobs (Map.fromList (catMaybes found))) jobs)
          if Set.null superseded
            then pure mempty
            else do
              pods <- list ["get", "pods", "--namespace", T.unpack ns, "-l", "batch.kubernetes.io/job-name", "-o", "json"]
              case pods >>= traverse terminalJobPod of
                Left reason -> pure (problem reason)
                Right terminal ->
                  mconcat <$> traverse (delete ns) [(pod, podUid) | (owner, pod, podUid) <- catMaybes terminal, owner `Set.member` superseded]
    delete ns (pod, podUid) = case deleteRequest ns pod podUid of
      Left reason -> pure (problem reason)
      Right (arguments, body) -> do
        result <- invokeKubectl config arguments (T.unpack body)
        pure $ case result of
          Right (ExitSuccess, _, _) -> RetiredPods [ns <> "/" <> pod] []
          Right (ExitFailure _, _, errors) -> problem ("Pod " <> ns <> "/" <> pod <> ": " <> T.strip (T.pack errors))
          Left reason -> problem ("Pod " <> ns <> "/" <> pod <> ": " <> reason)
    list arguments = do
      result <- invokeKubectl config arguments ""
      pure $ case result of
        Left reason -> Left reason
        Right (ExitFailure _, _, errors) -> Left (T.strip (T.pack errors))
        Right (ExitSuccess, output, _)
          | T.null (T.strip (T.pack output)) -> Right []
          | otherwise -> first T.pack (eitherDecodeStrict' (TE.encodeUtf8 (T.pack output)) >>= parseEither (withObject "List" (.: "items")))

-- | The live Jobs of one task that a later completed one supersedes. Jobs that
-- completed at the same time are all kept.
supersededJobs :: Map Text (Text, UTCTime) -> [HookJob] -> Set Text
supersededJobs live jobs = Set.fromList [uid' | (uid', at') <- completed, any ((> at') . snd) completed]
  where
    completed =
      [ (uid', at')
      | job <- jobs
      , Just (uid', at') <- [Map.lookup (job ^. #name) live]
      , uid' == physicalIdentityText (job ^. #uid)
      ]

-- | A live Job's name, UID and completion time, when it is Complete.
completedJob :: Value -> Either Text (Maybe (Text, (Text, UTCTime)))
completedJob value
  | not (jobCompleted value) = Right Nothing
  | otherwise = first T.pack . flip parseEither value . withObject "Job" $ \root -> do
      metadata <- root .: "metadata"
      status <- root .: "status"
      Just <$> ((,) <$> metadata .: "name" <*> ((,) <$> metadata .: "uid" <*> status .: "completionTime"))

-- | The controlling Job's UID, the name and the UID of a finished Pod.
terminalJobPod :: Value -> Either Text (Maybe (Text, Text, Text))
terminalJobPod = first T.pack . parseEither (withObject "Pod" parse)
  where
    parse root = do
      metadata <- root .: "metadata" :: Parser Object
      owners <- fromMaybe [] <$> metadata .:? "ownerReferences" >>= traverse controllingJob
      deleting <- metadata .:? "deletionTimestamp" :: Parser (Maybe Text)
      phase <- root .:? "status" >>= maybe (pure Nothing) (.:? "phase") :: Parser (Maybe Text)
      case catMaybes owners of
        [owner] | isNothing deleting, phase `elem` [Just "Succeeded", Just "Failed"] -> Just <$> ((owner,,) <$> metadata .: "name" <*> metadata .: "uid")
        _ -> pure Nothing
    controllingJob reference = do
      kind <- reference .: "kind" :: Parser Text
      controller <- fromMaybe False <$> reference .:? "controller"
      owner <- reference .: "uid"
      pure (if controller && kind == "Job" then Just owner else Nothing)

deleteRequest :: Text -> Text -> Text -> Either Text ([String], Text)
deleteRequest ns pod podUid = do
  bytes <-
    canonicalValue
      ( object
          [ "apiVersion" .= ("meta.k8s.io/v1" :: Text)
          , "kind" .= ("DeleteOptions" :: Text)
          , "preconditions" .= object ["uid" .= podUid]
          ]
      )
  pure (["delete", "--raw", "/api/v1/namespaces/" <> T.unpack ns <> "/pods/" <> T.unpack pod, "-f", "-"], TE.decodeUtf8 bytes)
