-- | Render a 'Database' to its Kubernetes manifest set (MasterPlan 9, IP2):
-- a StatefulSet, a ClusterIP Service, a PersistentVolumeClaim, and — for engines
-- that need server-side config (ClickHouse's memory cap) — a ConfigMap. The
-- managed credential Secret 'dbSecretName' is REFERENCED by name and key (via
-- @valueFrom.secretKeyRef@) but its data is NOT emitted: the password is
-- generated and written by EP-45 at create time. Every resource carries the IP3
-- labels @nagare.dev/managed-by@, @nagare.dev/database@, @nagare.dev/engine@ so
-- EP-45 and EP-47 can discover them.
--
-- The rendered shapes reproduce EP-43's verified manifests
-- (@docs/plans/43-managed-database-substrate-spike-and-stateful-rendering-feasibility.md@):
-- Postgres pins @PGDATA@ to a subdirectory of the mount; Redis takes its password
-- as the @--requirepass@ server flag (the image does not read a password env var
-- on its own); ClickHouse exposes both the native (9000) and HTTP (8123) ports
-- and mounts a @config.d@ memory cap so it stays within the small VM.
module Nagare.Dsl.Database.Render
  ( renderDatabase
  , databaseObjects
  , databaseCredentialTemplate
  , renderStatefulSet
  , renderDatabaseService
  , renderDatabasePvc
  , renderDatabaseConfigMap
  , statefulSetName
  , dbServiceName
  , dbPvcName
  , dbConfigMapName
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (Value, object, toJSON, (.=))
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (Pair)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Yaml.Pretty qualified as YP
import Nagare.Dsl.Database
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Types (Resources, RetentionPolicy (..), namespaceText, quantityText)

-- ---------------------------------------------------------------------------
-- Deterministic resource names (single owners; EP-45/47 discover by label).

-- | StatefulSet name for a database (= the database name).
statefulSetName :: Text -> Text
statefulSetName n = n

-- | ClusterIP Service name = the database name (stable in-cluster DNS).
dbServiceName :: Text -> Text
dbServiceName n = n

-- | PVC name for a database's data disk.
dbPvcName :: Text -> Text
dbPvcName n = "nagare-db-" <> n <> "-data"

-- | ConfigMap name for a server's configuration ('databaseServerConfig'):
-- ClickHouse's memory cap, or a PostgreSQL 17+ server's @pg_hba.conf@. One
-- name per database, kept from when only ClickHouse had one.
dbConfigMapName :: Text -> Text
dbConfigMapName n = "nagare-db-" <> n <> "-mem"

-- ---------------------------------------------------------------------------
-- Top-level: the manifest set, in apply order.

-- | Render every manifest a database needs, in the order EP-45 applies them
-- (PVC, then the optional ConfigMap, then the Service, then the StatefulSet;
-- EP-45 applies the credential Secret before all of these). Engines with no
-- extra config (Postgres, Redis) omit the ConfigMap.
renderDatabase :: Database -> [ByteString]
renderDatabase db =
  [renderDatabasePvc db]
    <> maybe [] (const [renderDatabaseConfigMap db]) (databaseServerConfig db)
    <> [renderDatabaseService db, renderStatefulSet db]

-- | The same objects as 'renderDatabase', before YAML presentation. Inventory
-- compilation uses these values so its claims cannot drift from the renderer.
databaseObjects :: Database -> [Value]
databaseObjects db =
  [pvcValue db]
    <> maybe [] (const [configMapValue db]) (databaseServerConfig db)
    <> [serviceValue db, statefulSetValue db]

-- | Stable metadata for a create-only credential. No password or Secret data
-- is present during review; the inventory executor fills the data only after
-- it has confirmed absence and reached the guarded mutation boundary.
databaseCredentialTemplate :: Database -> Value
databaseCredentialTemplate db =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "Secret"
    , "type" .= txt "Opaque"
    , "metadata"
        .= object
          [ "name" .= dbSecretName (nameText db)
          , "namespace" .= nsText db
          , "labels" .= dbLabels db
          , "annotations" .= object ["nagare.dev/credential-template" .= txt "database-v1"]
          ]
    ]

renderStatefulSet :: Database -> ByteString
renderStatefulSet = YP.encodePretty dbConfig . statefulSetValue

renderDatabaseService :: Database -> ByteString
renderDatabaseService = YP.encodePretty dbConfig . serviceValue

renderDatabasePvc :: Database -> ByteString
renderDatabasePvc = YP.encodePretty dbConfig . pvcValue

-- | Render the server's configuration ConfigMap. Only meaningful for a
-- database whose 'databaseServerConfig' is 'Just'; for others it emits an empty
-- @data@ block (callers use 'renderDatabase', which omits it).
renderDatabaseConfigMap :: Database -> ByteString
renderDatabaseConfigMap = YP.encodePretty dbConfig . configMapValue

-- ---------------------------------------------------------------------------
-- Shared helpers.

txt :: Text -> Text
txt = id

nsText :: Database -> Text
nsText db = namespaceText (db ^. #namespace)

nameText :: Database -> Text
nameText db = databaseNameText (db ^. #name)

-- | The IP3 labels stamped on every rendered resource.
dbLabels :: Database -> Value
dbLabels db =
  object
    [ "nagare.dev/managed-by" .= txt "nagarectl"
    , "nagare.dev/database" .= nameText db
    , "nagare.dev/engine" .= engineToken (db ^. #engine)
    ]

metadataValue :: Text -> Database -> Value
metadataValue n db =
  object
    [ "name" .= n
    , "namespace" .= nsText db
    , "labels" .= dbLabels db
    ]

-- ---------------------------------------------------------------------------
-- StatefulSet.

statefulSetValue :: Database -> Value
statefulSetValue db =
  object
    [ "apiVersion" .= txt "apps/v1"
    , "kind" .= txt "StatefulSet"
    , "metadata"
        .= object
          [ "name" .= statefulSetName (nameText db)
          , "namespace" .= nsText db
          , "labels" .= dbLabels db
          , "annotations"
              .= object
                [ "nagare.dev/version" .= engineVersionText (db ^. #version)
                , "nagare.dev/size" .= quantityText (db ^. #size)
                , "nagare.dev/retention" .= retentionToken (db ^. #retention)
                ]
          ]
    , "spec"
        .= object
          [ "serviceName" .= dbServiceName (nameText db)
          , "replicas" .= (1 :: Int)
          , "selector" .= object ["matchLabels" .= object ["nagare.dev/database" .= nameText db]]
          , "template"
              .= object
                [ "metadata" .= object (["labels" .= dbLabels db] <> configDigest)
                , "spec"
                    .= object
                      [ "containers" .= toJSON [containerValue db]
                      , "volumes" .= toJSON (podVolumes db)
                      ]
                ]
          ]
    ]
  where
    -- The config file is mounted with subPath, which Kubernetes never
    -- updates in a running container, so a config change rolls the pod.
    configDigest =
      [ "annotations" .= object ["nagare.dev/config-digest" .= T.pack (show (hash (TE.encodeUtf8 (config ^. #content)) :: Digest SHA256))]
      | Just config <- [databaseServerConfig db]
      ]
    retentionToken Retain = txt "Retain"
    retentionToken Delete = txt "Delete"

containerValue :: Database -> Value
containerValue db =
  object
    ( [ "name" .= engineToken eng
      , "image" .= (engineImage eng <> ":" <> engineVersionText (db ^. #version))
      ]
        <> commandPairs eng
        <> argumentPairs
        <> ["ports" .= toJSON (map containerPort (enginePorts eng))]
        <> ["env" .= toJSON (credentialEnv db)]
        <> resourcesPairs (db ^. #resources)
        <> ["readinessProbe" .= readinessProbe eng]
        <> ["volumeMounts" .= toJSON (volumeMounts db)]
    )
  where
    eng = db ^. #engine
    containerPort (_, p) = object ["containerPort" .= p]
    -- The image's entrypoint runs @postgres@ with arguments that start with @-@.
    argumentPairs = case databaseServerConfig db of
      Just config | not (null (config ^. #arguments)) -> ["args" .= toJSON (config ^. #arguments)]
      _ -> []

-- | Ready only once the server accepts connections, so consumers and backup Jobs
-- are not handed a database that refuses them while it starts or recovers.
-- Readiness only: a liveness probe could restart a slow crash recovery in a loop.
readinessProbe :: Engine -> Value
readinessProbe eng =
  object
    ( probeHandler eng
        <> [ "periodSeconds" .= (5 :: Int)
           , "timeoutSeconds" .= (5 :: Int)
           , "failureThreshold" .= (3 :: Int)
           ]
    )

-- | Postgres probes TCP on loopback: the image's first-boot init server listens
-- only on the Unix socket, so it is not reported ready mid-initialisation. Redis
-- answers @LOADING@ rather than @PONG@ while it reads its dump. ClickHouse's HTTP
-- @/ping@ needs no client binary in the image.
probeHandler :: Engine -> [Pair]
probeHandler Postgres =
  execProbe "pg_isready -q -h 127.0.0.1 -U \"$POSTGRES_USER\" -d \"$POSTGRES_DB\""
probeHandler Redis =
  execProbe "redis-cli -a \"$REDIS_PASSWORD\" --no-auth-warning ping | grep -q PONG"
probeHandler ClickHouse =
  ["httpGet" .= object ["path" .= txt "/ping", "port" .= (8123 :: Int)]]

execProbe :: Text -> [Pair]
execProbe script = ["exec" .= object ["command" .= toJSON (["sh", "-c", script] :: [Text])]]

-- | Redis takes its password as the @--requirepass@ server flag (the image does
-- not read a password env var on its own — EP-43). Postgres and ClickHouse read
-- their credentials directly from the env, so they need no command override.
commandPairs :: Engine -> [Pair]
commandPairs Redis =
  [ "command" .= toJSON (["sh", "-c"] :: [Text])
  , "args"
      .= toJSON
        ( ["exec redis-server --requirepass \"$REDIS_PASSWORD\" --dir /data --save 60 1 --appendonly no"] ::
            [Text]
        )
  ]
commandPairs _ = []

-- | The container env: any engine-specific literal (Postgres's @PGDATA@
-- subdirectory; ClickHouse's SQL access management, which lets the
-- administrator create app-database users and grants, EP-202) followed by one @valueFrom.secretKeyRef@ entry per startup
-- credential key (from the managed Secret 'dbSecretName').
credentialEnv :: Database -> [Value]
credentialEnv db = literalEnv eng <> map (secretEnvEntry secret) (engineStartupSecretKeys eng)
  where
    eng = db ^. #engine
    secret = dbSecretName (nameText db)

literalEnv :: Engine -> [Value]
literalEnv Postgres =
  [object ["name" .= txt "PGDATA", "value" .= txt "/var/lib/postgresql/data/pgdata"]]
literalEnv ClickHouse =
  [object ["name" .= txt "CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT", "value" .= txt "1"]]
literalEnv Redis = []

secretEnvEntry :: Text -> Text -> Value
secretEnvEntry secret key =
  object
    [ "name" .= key
    , "valueFrom" .= object ["secretKeyRef" .= object ["name" .= secret, "key" .= key]]
    ]

-- | The container @volumeMounts@: the data disk at the engine data path, plus —
-- for ClickHouse — the memory-cap config file mounted into @config.d@.
volumeMounts :: Database -> [Value]
volumeMounts db =
  [object ["name" .= txt "data", "mountPath" .= engineDataPath eng]]
    <> case databaseServerConfig db of
      Just config ->
        [ object
            [ "name" .= txt "config"
            , "mountPath" .= (config ^. #mountPath)
            , "subPath" .= (config ^. #file)
            ]
        ]
      Nothing -> []
  where
    eng = db ^. #engine

-- | The pod @volumes@: the data PVC, plus — for ClickHouse — the config
-- ConfigMap.
podVolumes :: Database -> [Value]
podVolumes db =
  [ object
      [ "name" .= txt "data"
      , "persistentVolumeClaim" .= object ["claimName" .= dbPvcName (nameText db)]
      ]
  ]
    <> case databaseServerConfig db of
      Just _ ->
        [ object
            [ "name" .= txt "config"
            , "configMap" .= object ["name" .= dbConfigMapName (nameText db)]
            ]
        ]
      Nothing -> []

-- | The @resources@ block (reuses the @requests@/@limits@ shape of the app
-- renderer): each sub-block omitted when it has no quantities; the whole block
-- omitted when 'resources' is absent or empty.
resourcesPairs :: Maybe Resources -> [Pair]
resourcesPairs Nothing = []
resourcesPairs (Just res)
  | null reqs && null lims = []
  | otherwise = ["resources" .= object (reqBlock <> limBlock)]
  where
    reqs = quantities (res ^. #cpu) (res ^. #memory)
    lims = quantities (res ^. #cpuLimit) (res ^. #memoryLimit)
    reqBlock = if null reqs then [] else ["requests" .= object reqs]
    limBlock = if null lims then [] else ["limits" .= object lims]
    quantities mc mm =
      maybe [] (\q -> ["cpu" .= quantityText q]) mc
        <> maybe [] (\q -> ["memory" .= quantityText q]) mm

-- ---------------------------------------------------------------------------
-- ClusterIP Service.

serviceValue :: Database -> Value
serviceValue db =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "Service"
    , "metadata" .= metadataValue (dbServiceName (nameText db)) db
    , "spec"
        .= object
          [ "type" .= txt "ClusterIP"
          , "selector" .= object ["nagare.dev/database" .= nameText db]
          , "ports" .= toJSON (map portEntry (enginePorts (db ^. #engine)))
          ]
    ]
  where
    portEntry (pn, p) = object ["name" .= pn, "port" .= p, "targetPort" .= p]

-- ---------------------------------------------------------------------------
-- PVC.

pvcValue :: Database -> Value
pvcValue db =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "PersistentVolumeClaim"
    , "metadata" .= metadataValue (dbPvcName (nameText db)) db
    , "spec"
        .= object
          [ "accessModes" .= toJSON (["ReadWriteOnce"] :: [Text])
          , "storageClassName" .= txt "local-path"
          , "resources" .= object ["requests" .= object ["storage" .= quantityText (db ^. #size)]]
          ]
    ]

-- ---------------------------------------------------------------------------
-- ConfigMap (the server's configuration file).

configMapValue :: Database -> Value
configMapValue db =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "ConfigMap"
    , "metadata" .= metadataValue (dbConfigMapName (nameText db)) db
    , "data" .= object [fromText (config ^. #file) .= (config ^. #content) | Just config <- [databaseServerConfig db]]
    ]

-- ---------------------------------------------------------------------------
-- YAML key ordering (mirrors Nagare.Dsl.Render.knativeConfig's approach with a
-- local rank table for the StatefulSet/Service/PVC/ConfigMap key set).

dbConfig :: YP.Config
dbConfig = YP.setConfCompare keyCompare YP.defConfig

keyCompare :: Text -> Text -> Ordering
keyCompare a b = compare (rank a, a) (rank b, b)
  where
    rank :: Text -> Int
    rank k = maybe maxBound id (lookup k ranks)
    ranks :: [(Text, Int)]
    ranks =
      [ -- top-level document keys
        ("apiVersion", 0)
      , ("kind", 1)
      , ("metadata", 2)
      , ("spec", 3)
      , ("data", 4)
      , -- metadata
        ("name", 0)
      , ("namespace", 1)
      , ("labels", 2)
      , -- labels (non-alphabetical contract order)
        ("nagare.dev/managed-by", 0)
      , ("nagare.dev/database", 1)
      , ("nagare.dev/engine", 2)
      , -- StatefulSet spec
        ("serviceName", 0)
      , ("replicas", 1)
      , ("selector", 2)
      , ("template", 3)
      , ("matchLabels", 0)
      , -- pod spec
        ("containers", 0)
      , ("volumes", 1)
      , -- container
        ("image", 1)
      , ("command", 2)
      , ("args", 3)
      , ("ports", 4)
      , ("env", 5)
      , ("resources", 6)
      , ("readinessProbe", 7)
      , ("volumeMounts", 8)
      , -- probe
        ("exec", 0)
      , ("httpGet", 0)
      , ("path", 0)
      , ("periodSeconds", 3)
      , ("timeoutSeconds", 4)
      , ("failureThreshold", 5)
      , -- port entry
        ("containerPort", 1)
      , ("port", 2)
      , ("targetPort", 3)
      , -- env entry
        ("value", 1)
      , ("valueFrom", 2)
      , ("secretKeyRef", 0)
      , ("key", 1)
      , -- resources
        ("requests", 0)
      , ("limits", 1)
      , ("cpu", 0)
      , ("memory", 1)
      , ("storage", 0)
      , -- volumeMount entry
        ("mountPath", 1)
      , ("subPath", 2)
      , -- pod volume entry
        ("persistentVolumeClaim", 1)
      , ("configMap", 2)
      , ("claimName", 0)
      , -- PVC spec
        ("accessModes", 0)
      , ("storageClassName", 1)
      , -- Service spec
        ("type", 0)
      ]
