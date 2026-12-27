-- | EP-300 M3: what Nagare can prove to Kotei's Forge about a pinned snapshot and the
-- disks restored from it.
--
-- Every judgement is pure over one round of captured reads. It gives a complete status,
-- or the reason to write none, and then the previous one expires. The definition of a
-- @VolumeProof@ is Kotei's; the status values are Nagare's.
module Nagare.Forge.Proof
  ( Site (..)
  , Pin (..)
  , parsePin
  , Status (..)
  , Request (..)
  , Proof (..)
  , parseProof
  , finished
  , Fence (..)
  , Waits (..)
  , Round (..)
  , judgeSnapshot
  , judgeClaim
  , needsWrite
  , observationSeconds
  , closeSettleSeconds
  , provisionSettleSeconds
  , textAt
  , nameOf
  , setField
  )
where

import Data.Aeson hiding ((.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Read qualified as TR
import Data.Time (NominalDiffTime, UTCTime, addUTCTime)
import Nagare.Dsl.Prelude
import Nagare.Inventory.CsiEvidence
import Nagare.Inventory.Digest (contentDigest)
import Nagare.Resource.Types (digestText)

-- | The one namespace and disk location a verifier speaks for.
data Site = Site
  { target :: !CsiTarget
  , namespace :: !Text
  , verifier :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | One operator approval, as @storage pin-snapshot@ recorded it.
data Pin = Pin
  { held :: !Bool
  , approval :: !Text
  , manifest :: !Text
  , quantum :: !Integer
  , expires :: !UTCTime
  , namespace :: !Text
  , snapshot :: !Text
  , snapshotUid :: !Text
  , snapshotHandle :: !Text
  , googleId :: !Text
  , sourceDisk :: !Text
  }
  deriving stock (Eq, Show, Generic)

-- | A pin's ConfigMap.
parsePin :: Value -> Either Text Pin
parsePin = decoded "pin" $ \root -> do
  fields <- root .: "data"
  state :: Text <- fields .: "state"
  held <- case state of
    "pinned" -> pure True
    "unpinned" -> pure False
    _ -> fail "unknown state"
  quantum <- fields .: "quantum" >>= maybe (fail "invalid quantum") pure . quantityBytes
  Pin held
    <$> fields .: "approval"
    <*> fields .: "manifest"
    <*> pure quantum
    <*> fields .: "expires"
    <*> fields .: "namespace"
    <*> fields .: "snapshot"
    <*> fields .: "snapshot.uid"
    <*> fields .: "snapshot.handle"
    <*> fields .: "snapshot.google.id"
    <*> fields .: "source.disk"

-- | One complete observation. A field that is not known is left out.
data Status = Status
  { verifier :: !Text
  , approval :: !Text
  , validUntil :: !UTCTime
  , fenced :: !Bool
  , manifest :: !(Maybe Text)
  , origin :: !(Maybe Text)
  , backing :: !(Maybe Text)
  , pinned :: !(Maybe Bool)
  , quantum :: !(Maybe Integer)
  , request :: !(Maybe Text)
  , uid :: !(Maybe Text)
  , volumeUid :: !(Maybe Text)
  , disk :: !(Maybe Text)
  , bytes :: !(Maybe Integer)
  , exclusive :: !(Maybe Bool)
  , detached :: !(Maybe Bool)
  , closed :: !(Maybe Bool)
  , deleted :: !(Maybe Bool)
  }
  deriving stock (Eq, Show, Generic)

instance ToJSON Status where toJSON = genericToJSON defaultOptions {omitNothingFields = True}

instance FromJSON Status

-- | What Kotei asked for. Only 'closed' ever changes, once.
data Request = Request
  { request :: !Text
  , job :: !Text
  , source :: !Text
  , bytes :: !Integer
  , closed :: !Bool
  }
  deriving stock (Eq, Show, Generic)

data Proof = Proof
  { name :: !Text
  , objectUid :: !Text
  , spec :: !(Maybe Request)
  -- ^ 'Nothing' for a snapshot's proof.
  , status :: !(Maybe Status)
  }
  deriving stock (Eq, Show, Generic)

parseProof :: Value -> Either Text Proof
parseProof = decoded "proof" $ \root -> do
  metadata <- root .: "metadata"
  body <- root .: "spec"
  digest <- body .:? "request"
  Proof
    <$> metadata .: "name"
    <*> metadata .: "uid"
    <*> traverse (\found -> Request found <$> body .: "job" <*> body .: "source" <*> body .: "bytes" <*> body .: "closed") digest
    <*> root .:? "status"

-- | A deleted disk's proof is never judged again. It is kept until its own end.
finished :: Status -> Bool
finished status = status ^. #deleted == Just True

-- | What was seen of the namespace's admission policy in this round.
data Fence = Fence
  { inForce :: !Bool
  , refusesClaim :: !Bool
  -- ^ The policy itself refused a dry-run create of this very claim, after its request
  -- was seen closed.
  }
  deriving stock (Eq, Show, Generic)

-- | When this verifier first saw the request closed, and the claim missing. A restart
-- forgets both and waits again.
data Waits = Waits
  { closedSince :: !(Maybe UTCTime)
  , missingSince :: !(Maybe UTCTime)
  }
  deriving stock (Eq, Show, Generic)

-- | Complete lists, read in this order, all after the proofs and the fence.
data Round = Round
  { startedAt :: !UTCTime
  , claims :: ![Value]
  , volumes :: ![Value]
  , pods :: ![Value]
  , attachments :: ![Value]
  , disks :: ![Value]
  }
  deriving stock (Eq, Show, Generic)

-- | How long an observation holds.
observationSeconds :: NominalDiffTime
observationSeconds = 300

-- | Longer than the API server lets one request run: a create admitted just before the
-- request closed is stored by then.
closeSettleSeconds :: NominalDiffTime
closeSettleSeconds = 90

-- | Longer than one attempt of the driver's provisioner (250 seconds): a disk begun for a
-- claim that was never bound is listed by then.
provisionSettleSeconds :: NominalDiffTime
provisionSettleSeconds = 300

-- | A deleted disk's proof outlives every retry of the release that waits for it.
retentionSeconds :: NominalDiffTime
retentionSeconds = 30 * 24 * 60 * 60

digestOf :: Text -> Text
digestOf = digestText . contentDigest . TE.encodeUtf8

blank :: Site -> Pin -> UTCTime -> Status
blank site pin end =
  Status
    { verifier = site ^. #verifier
    , approval = pin ^. #approval
    , validUntil = end
    , fenced = True
    , manifest = Nothing
    , origin = Nothing
    , backing = Just (digestOf (pin ^. #snapshotHandle))
    , pinned = Nothing
    , quantum = Nothing
    , request = Nothing
    , uid = Nothing
    , volumeUid = Nothing
    , disk = Nothing
    , bytes = Nothing
    , exclusive = Nothing
    , detached = Nothing
    , closed = Nothing
    , deleted = Nothing
    }

-- | The pinned snapshot, its content object and Google's copy are still the approved ones.
-- A released or expired pin says so at once, rather than letting the last proof run out.
judgeSnapshot :: Site -> Fence -> UTCTime -> Pin -> Value -> Value -> Value -> Either Text Status
judgeSnapshot site fence startedAt pin snapshot content provider = do
  require (fence ^. #inForce) "the admission policy is not in force"
  require (pin ^. #namespace == site ^. #namespace) "the pin is for another namespace"
  if not (pin ^. #held) || startedAt >= pin ^. #expires
    then Right (described (addUTCTime observationSeconds startedAt) False)
    else do
      contentName <- first troubleText (snapshotContentName snapshot)
      join' $ flip (decoded "snapshot") snapshot $ \root -> do
        metadata <- root .: "metadata"
        found <- (,) <$> metadata .: "name" <*> metadata .: "uid"
        class' <- root .: "spec" >>= (.:? "volumeSnapshotClassName")
        pure $ do
          require (found == (pin ^. #snapshot, pin ^. #snapshotUid)) "the snapshot is not the approved one"
          require (class' == Just csiSnapshotClassName) "the snapshot is of another class"
      join' $ flip (decoded "snapshot content") content $ \root -> do
        metadata <- root .: "metadata"
        found <- metadata .: "name"
        spec <- root .: "spec"
        reference <- spec .: "volumeSnapshotRef"
        holder <- (,,) <$> reference .:? "namespace" <*> reference .:? "name" <*> reference .:? "uid"
        driver <- spec .:? "driver"
        deletion :: Maybe Text <- spec .:? "deletionPolicy"
        origin <- spec .: "source" >>= (.:? "volumeHandle")
        state <- root .: "status"
        ready <- state .:? "readyToUse"
        handle <- state .:? "snapshotHandle"
        pure $ do
          require (found == contentName && not (terminating content)) "the snapshot content is not the bound one, or is being deleted"
          require (holder == (Just (pin ^. #namespace), Just (pin ^. #snapshot), Just (pin ^. #snapshotUid))) "the content belongs to another snapshot"
          require (driver == Just csiDriverName && deletion == Just "Retain") "the content's driver or deletion policy differs"
          require (origin == Just (pin ^. #sourceDisk)) "the content was taken from another disk"
          require (ready == Just True && handle == Just (pin ^. #snapshotHandle)) "the content is not ready, or names another copy"
      join' $ flip (decoded "Google snapshot") provider $ \root -> do
        link :: Text <- root .: "selfLink"
        identity <- root .: "id"
        state :: Maybe Text <- root .:? "status"
        pure $ do
          require (("/" <> pin ^. #snapshotHandle) `T.isSuffixOf` link && identity == pin ^. #googleId) "Google's snapshot is not the approved one"
          require (state == Just "READY") "Google's snapshot is not ready"
      Right (described (min (pin ^. #expires) (addUTCTime observationSeconds startedAt)) True)
  where
    described end holds =
      blank site pin end
        & #manifest
        .~ Just (pin ^. #manifest)
        & #origin
        .~ Just (digestOf (pin ^. #sourceDisk))
        & #pinned
        .~ Just holds
        & #quantum
        .~ Just (pin ^. #quantum)

-- | One request, its claim and its disk.
--
-- Identities once published are kept: Kotei compares them after the objects are gone, and
-- another object under the same name is refused.
judgeClaim :: Site -> Fence -> Waits -> Round -> Pin -> Proof -> Either Text Status
judgeClaim site fence waits round' pin proof = do
  require (fence ^. #inForce) "the admission policy is not in force"
  asked <- maybe (Left "the proof is not a claim's") Right (proof ^. #spec)
  require (pin ^. #namespace == site ^. #namespace && pin ^. #snapshot == asked ^. #source) "the pin is for another snapshot"
  require (asked ^. #closed || pin ^. #held) "the snapshot is no longer pinned"
  for_' (proof ^. #status) $ \prior ->
    require (prior ^. #request == Just (asked ^. #request) && prior ^. #approval == pin ^. #approval) "the last status is about another request or approval"
  claim <- atMostOne "claims" [value | value <- round' ^. #claims, nameOf value == Just (proof ^. #name)]
  claimUid <- traverse (maybe (Left "the claim has no UID") Right . objectUid') claim
  uid <- same "claim" (before #uid) claimUid
  bound <- case claim of
    Just value | not (terminating value) -> do
      restoresFrom asked value
      liveDisk value
    _ -> Right Nothing
  when (isNothing bound && isJust (before #volumeUid) && maybe False (not . terminating) claim) (Left "the claim lost its volume")
  volumeUid <- same "volume" (before #volumeUid) (view (#binding . #volumeUid) <$> bound)
  disk <- same "disk" (before #disk) (digestOf . view (#binding . #volumeHandle) <$> bound)
  let holders = [value | value <- round' ^. #volumes, holds uid bound value]
      volumeNames = [found | Just found <- map nameOf holders] <> [provisionedName (site ^. #target) found | Just found <- [uid]]
      mounting = [value | value <- round' ^. #pods, mounts value]
      attached = [value | value <- round' ^. #attachments, attaches volumeNames value]
  owned <- filterE (ownDisk uid) (round' ^. #disks)
  users <- concat <$> traverse diskUsers owned
  let free = null mounting && null attached && null users
      -- Kotei sends one create for each request, so none can follow a claim that was seen.
      fencedOff = asked ^. #closed && fence ^. #refusesClaim && (isJust uid || settled closeSettleSeconds (waits ^. #closedSince))
      gone =
        fencedOff
          && isNothing claim
          && null holders
          && null owned
          && free
          && (isJust volumeUid || settled provisionSettleSeconds (waits ^. #missingSince))
      sole = length holders == 1 && length mounting <= 1 && length users <= 1 && all oncePod (maybeToList' claim <> holders)
  Right $
    blank site pin (addUTCTime (if gone then retentionSeconds else observationSeconds) (round' ^. #startedAt))
      & #request
      .~ Just (asked ^. #request)
      & #uid
      .~ uid
      & #volumeUid
      .~ volumeUid
      & #disk
      .~ disk
      & #bytes
      .~ ((view #size <$> bound) <|> (proof ^. #status >>= view #bytes))
      & #exclusive
      .~ (sole <$ bound)
      & #detached
      .~ (if fencedOff || (not (asked ^. #closed) && isJust bound) then Just free else Nothing)
      & #closed
      .~ Just fencedOff
      & #deleted
      .~ Just gone
  where
    before :: Lens' Status (Maybe Text) -> Maybe Text
    before field = proof ^. #status >>= view field
    settled period = maybe False (\since -> round' ^. #startedAt >= addUTCTime period since)
    same :: Text -> Maybe Text -> Maybe Text -> Either Text (Maybe Text)
    same what old new = case (old, new) of
      (Just a, Just b) | a /= b -> Left ("the " <> what <> " was replaced")
      _ -> Right (old <|> new)
    restoresFrom asked value = join' $ flip (decoded "claim") value $ \root -> do
      origin <- root .: "spec" >>= (.:? "dataSource")
      named <- traverse (\found -> (,) <$> found .:? "kind" <*> found .:? "name") origin
      pure (require (named == Just (Just ("VolumeSnapshot" :: Text), Just (asked ^. #source))) "the claim is not restored from the requested snapshot")
    liveDisk value = case claimVolumeName value of
      Left (Waiting _) -> Right Nothing
      Left (Refused reason) -> Left reason
      Right volumeName -> do
        volume <- one "volume" [found | found <- round' ^. #volumes, nameOf found == Just volumeName]
        uid <- maybe (Left "the claim has no UID") Right (objectUid' value)
        provider <- one "disk" [found | found <- round' ^. #disks, textAt ["name"] found == Just (provisionedName (site ^. #target) uid)]
        binding <- first troubleText (bindClaim (site ^. #target) (site ^. #namespace, proof ^. #name) value volume provider)
        origin <- restoredFrom provider
        require (origin == Just (pin ^. #googleId)) "Google made the disk from another snapshot"
        size <- maybe (Left "Google's disk has no size") Right (textAt ["sizeGb"] provider >>= wholeNumber)
        pure (Just Bound {binding, size = size * 1073741824})
    holds uid bound value =
      (isJust uid && textAt ["spec", "claimRef", "uid"] value == uid)
        || (textAt ["spec", "claimRef", "namespace"] value == Just (site ^. #namespace) && textAt ["spec", "claimRef", "name"] value == Just (proof ^. #name))
        || maybe False (\found -> textAt ["spec", "csi", "volumeHandle"] value == Just (found ^. #binding . #volumeHandle)) bound
    mounts value =
      Just True
        == flip
          parseMaybe
          value
          ( withObject "pod" $ \root -> do
              volumes <- root .: "spec" >>= \spec -> spec .:? "volumes" .!= []
              names <- traverse (\volume -> volume .:? "persistentVolumeClaim" >>= maybe (pure Nothing) (.:? "claimName")) volumes
              pure (Just (proof ^. #name) `elem` names)
          )
    attaches names value = maybe False (`elem` names) (textAt ["spec", "source", "persistentVolumeName"] value)
    -- The sidecar names a disk after its claim's UID, and the driver writes the claim's name
    -- into the disk's description. The second finds a disk whose claim was never seen.
    ownDisk uid = decoded "Google disk" $ \root -> do
      found <- root .: "name"
      description <- root .:? "description" .!= ""
      let made = decodeStrictText description >>= parseMaybe (withObject "description" (\about -> (,) <$> about .: "kubernetes.io/created-for/pvc/namespace" <*> about .: "kubernetes.io/created-for/pvc/name"))
      pure (Just found == (provisionedName (site ^. #target) <$> uid) || made == Just (site ^. #namespace, proof ^. #name))
    diskUsers :: Value -> Either Text [Text]
    diskUsers = decoded "Google disk" (\root -> root .:? "users" .!= [])
    oncePod value = Just [String "ReadWriteOncePod"] == flip parseMaybe value (withObject "object" (\root -> root .: "spec" >>= (.: "accessModes")))

data Bound = Bound
  { binding :: !ClaimBinding
  , size :: !Integer
  }
  deriving stock (Generic)

-- | Whether a new observation must be written: it says something else, or the last one has
-- used up a third of its time.
needsWrite :: UTCTime -> Maybe Status -> Status -> Bool
needsWrite now old new = case old of
  Nothing -> True
  Just prior ->
    (prior & #validUntil .~ new ^. #validUntil) /= new
      || (not (finished prior) && addUTCTime (observationSeconds * 2 / 3) now >= prior ^. #validUntil && new ^. #validUntil > prior ^. #validUntil)

decoded :: Text -> (Object -> Parser a) -> Value -> Either Text a
decoded what parser = first ((("the " <> what <> " did not decode: ") <>) . T.pack) . parseEither (withObject (T.unpack what) parser)

join' :: Either Text (Either Text a) -> Either Text a
join' = either Left id

require :: Bool -> Text -> Either Text ()
require holds reason = unless holds (Left reason)

for_' :: Maybe a -> (a -> Either Text ()) -> Either Text ()
for_' found act = maybe (Right ()) act found

maybeToList' :: Maybe a -> [a]
maybeToList' = maybe [] pure

filterE :: (a -> Either Text Bool) -> [a] -> Either Text [a]
filterE keep values = map fst . filter snd . zip values <$> traverse keep values

one :: Text -> [a] -> Either Text a
one what = \case
  [single] -> Right single
  [] -> Left ("the " <> what <> " is missing")
  _ -> Left ("several objects are the " <> what)

atMostOne :: Text -> [a] -> Either Text (Maybe a)
atMostOne what = \case
  [] -> Right Nothing
  [single] -> Right (Just single)
  _ -> Left ("several " <> what <> " have one name")

textAt :: [Text] -> Value -> Maybe Text
textAt path value = case (path, value) of
  ([], String text) -> Just text
  (key : rest, Object fields) -> KM.lookup (Key.fromText key) fields >>= textAt rest
  _ -> Nothing

nameOf, objectUid' :: Value -> Maybe Text
nameOf = textAt ["metadata", "name"]
objectUid' = textAt ["metadata", "uid"]

setField :: Text -> Value -> Value -> Value
setField key new = \case
  Object fields -> Object (KM.insert (Key.fromText key) new fields)
  other -> other

terminating :: Value -> Bool
terminating = isJust . textAt ["metadata", "deletionTimestamp"]

wholeNumber :: Text -> Maybe Integer
wholeNumber text = case TR.decimal text of
  Right (number, "") -> Just number
  _ -> Nothing
