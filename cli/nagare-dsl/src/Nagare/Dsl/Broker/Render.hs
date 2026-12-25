-- | Render broker manifests from the provider-neutral 'Broker' model.
--
-- Redpanda is the only provider rendered in v1. The resource names and labels
-- are Nagare-owned so later lifecycle and observability code can discover
-- brokers without parsing Redpanda-specific details.
module Nagare.Dsl.Broker.Render
  ( renderBroker
  , renderedBrokerDurability
  , renderBrokerStatefulSet
  , renderBrokerService
  , renderBrokerPvc
  , brokerStatefulSetName
  , brokerServiceName
  , brokerPvcName
  , brokerBootstrapServers
  )
where

import Data.Aeson (Result (Success), Value (..), fromJSON, object, toJSON, (.=))
import Data.Aeson.KeyMap qualified as KM
import Data.Aeson.Types (Pair)
import Data.ByteString (ByteString)
import Data.Generics.Labels ()
import Data.Text qualified as Text
import Data.Yaml.Pretty qualified as YP
import Nagare.Dsl.Broker
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Dsl.Types (Resources, mkQuantity, namespaceText, quantityText)
import Text.Read (readMaybe)

renderBroker :: Broker -> [ByteString]
renderBroker broker =
  case broker ^. #provider of
    Redpanda -> [renderBrokerPvc broker, renderBrokerService broker, renderBrokerStatefulSet broker]
    Tansu -> error "Tansu broker rendering is reserved for a future provider implementation"

renderBrokerStatefulSet :: Broker -> ByteString
renderBrokerStatefulSet = YP.encodePretty brokerConfig . statefulSetValue

renderBrokerService :: Broker -> ByteString
renderBrokerService = YP.encodePretty brokerConfig . serviceValue

renderBrokerPvc :: Broker -> ByteString
renderBrokerPvc = YP.encodePretty brokerConfig . pvcValue

brokerStatefulSetName :: Text -> Text
brokerStatefulSetName = id

brokerServiceName :: Text -> Text
brokerServiceName = id

brokerPvcName :: Text -> Text
brokerPvcName n = "nagare-broker-" <> n <> "-data"

brokerBootstrapServers :: Broker -> Text
brokerBootstrapServers broker =
  brokerServiceName (nameText broker)
    <> "."
    <> nsText broker
    <> ".svc.cluster.local:"
    <> tshow (brokerProviderKafkaPort (broker ^. #provider))

txt :: Text -> Text
txt = id

nameText :: Broker -> Text
nameText broker = brokerNameText (broker ^. #name)

nsText :: Broker -> Text
nsText broker = namespaceText (broker ^. #namespace)

providerText :: Broker -> Text
providerText broker = brokerProviderToken (broker ^. #provider)

brokerLabels :: Broker -> Value
brokerLabels broker =
  object
    [ "nagare.dev/managed-by" .= txt "nagarectl"
    , "nagare.dev/broker" .= nameText broker
    , "nagare.dev/broker-provider" .= providerText broker
    ]

podLabels :: Broker -> Value
podLabels broker =
  object
    [ "app.kubernetes.io/name" .= providerText broker
    , "nagare.dev/managed-by" .= txt "nagarectl"
    , "nagare.dev/broker" .= nameText broker
    , "nagare.dev/broker-provider" .= providerText broker
    ]

metadataValue :: Text -> Broker -> Value
metadataValue n broker =
  object
    [ "name" .= n
    , "namespace" .= nsText broker
    , "labels" .= brokerLabels broker
    ]

statefulSetValue :: Broker -> Value
statefulSetValue broker =
  object
    [ "apiVersion" .= txt "apps/v1"
    , "kind" .= txt "StatefulSet"
    , "metadata"
        .= object
          [ "name" .= brokerStatefulSetName (nameText broker)
          , "namespace" .= nsText broker
          , "labels" .= brokerLabels broker
          , "annotations"
              .= ( object $
                     [ "nagare.dev/version" .= brokerVersionText (broker ^. #version)
                     , "nagare.dev/size" .= quantityText (broker ^. #storageSize)
                     ]
                       <> ["nagare.dev/broker-durability" .= brokerDurabilityToken mode | mode == BrokerDurable]
                 )
          ]
    , "spec"
        .= object
          [ "serviceName" .= brokerServiceName (nameText broker)
          , "replicas" .= (1 :: Int)
          , "selector"
              .= object
                [ "matchLabels"
                    .= object
                      [ "app.kubernetes.io/name" .= providerText broker
                      , "nagare.dev/broker" .= nameText broker
                      ]
                ]
          , "template"
              .= object
                [ "metadata" .= object ["labels" .= podLabels broker]
                , "spec"
                    .= object
                      [ "terminationGracePeriodSeconds" .= (30 :: Int)
                      , "securityContext"
                          .= object
                            [ "fsGroup" .= (101 :: Int)
                            , "fsGroupChangePolicy" .= txt "OnRootMismatch"
                            ]
                      , "containers" .= toJSON [redpandaContainer broker]
                      , "volumes" .= toJSON [dataVolume broker]
                      ]
                ]
          ]
    ]
  where
    mode = brokerDurability broker

redpandaContainer :: Broker -> Value
redpandaContainer broker =
  object
    ( [ "name" .= txt "redpanda"
      , "image" .= (brokerProviderImage Redpanda <> ":" <> brokerVersionText (broker ^. #version))
      , "imagePullPolicy" .= txt "IfNotPresent"
      , "command" .= toJSON redpandaCommand
      , "ports" .= toJSON redpandaPorts
      ]
        <> ["lifecycle" .= durableLifecycle | brokerDurability broker == BrokerDurable]
        <> resourcesPairs (broker ^. #sizing . #resources)
        <> [ "startupProbe" .= readinessProbe 60
           , "readinessProbe" .= readinessProbe 6
           , "volumeMounts"
               .= toJSON
                 [ object
                     [ "name" .= txt "data"
                     , "mountPath" .= txt "/var/lib/redpanda/data"
                     ]
                 ]
           ]
    )
  where
    sizing' = broker ^. #sizing
    redpandaCommand =
      startPrefix (brokerDurability broker)
        <> startArgs (nameText broker) (nsText broker) (tshow (sizing' ^. #smp)) (quantityText (sizing' ^. #memory))
    redpandaPorts =
      [ object ["name" .= txt "kafka", "containerPort" .= (9092 :: Int)]
      , object ["name" .= txt "admin", "containerPort" .= (9644 :: Int)]
      , object ["name" .= txt "rpc", "containerPort" .= (33145 :: Int)]
      ]

startPrefix :: BrokerDurability -> [Text]
startPrefix BrokerDevelopment = ["/usr/bin/rpk", "redpanda", "start", "--mode", "dev-container"]
startPrefix BrokerDurable = ["/bin/sh", "-ec", durableStart, "nagare-redpanda"]

startArgs :: Text -> Text -> Text -> Text -> [Text]
startArgs name namespace cores memory =
  [ "--smp"
  , cores
  , "--memory"
  , memory
  , "--reserve-memory"
  , "0M"
  , "--overprovisioned"
  , "--node-id"
  , "0"
  , "--kafka-addr"
  , "internal://0.0.0.0:9092"
  , "--advertise-kafka-addr"
  , "internal://" <> host <> ":9092"
  , "--rpc-addr"
  , "0.0.0.0:33145"
  , "--advertise-rpc-addr"
  , name <> "-0." <> host <> ":33145"
  , "--set"
  , "redpanda.empty_seed_starts_cluster=true"
  , "--set"
  , "redpanda.auto_create_topics_enabled=false"
  ]
  where
    host = brokerServiceName name <> "." <> namespace <> ".svc.cluster.local"

-- | Recognize only the exact managed startup contract. Sizing may differ
-- from the next request and a reviewed restart may have stamped the template.
renderedBrokerDurability :: Value -> Maybe BrokerDurability
renderedBrokerDurability (Object root) = do
  guard (KM.lookup "kind" root == Just (String "StatefulSet"))
  Object metadata <- KM.lookup "metadata" root
  String name <- KM.lookup "name" metadata
  String namespace <- KM.lookup "namespace" metadata
  Object labels <- KM.lookup "labels" metadata
  guard (KM.lookup "nagare.dev/broker" labels == Just (String name))
  guard (KM.lookup "nagare.dev/broker-provider" labels == Just (String "redpanda"))
  Object annotations <- KM.lookup "annotations" metadata
  mode <- case KM.lookup "nagare.dev/broker-durability" annotations of
    Nothing -> Just BrokerDevelopment
    Just (String "durable") -> Just BrokerDurable
    _ -> Nothing
  Object spec <- KM.lookup "spec" root
  Object template <- KM.lookup "template" spec
  Object pod <- KM.lookup "spec" template
  Array containers <- KM.lookup "containers" pod
  [Object container] <- pure (foldr (:) [] containers)
  guard (KM.lookup "name" container == Just (String "redpanda") && not (KM.member "args" container))
  guard (KM.lookup "lifecycle" container == if mode == BrokerDurable then Just durableLifecycle else Nothing)
  command <- KM.lookup "command" container
  Success argv <- pure (fromJSON command)
  let prefix = startPrefix mode
  "--smp" : cores : "--memory" : memory : _ <- pure (drop (length prefix) argv)
  Just n <- pure (readMaybe (Text.unpack cores) :: Maybe Int)
  guard (n > 0 && tshow n == cores)
  Right _ <- pure (mkQuantity memory)
  guard (argv == prefix <> startArgs name namespace cores memory)
  pure mode
renderedBrokerDurability _ = Nothing

-- rpk selects dev-container from the loaded config before applying --set.
durableStart :: Text
durableStart =
  Text.unlines
    [ "set -eu"
    , "/usr/bin/rpk redpanda config set redpanda.developer_mode false"
    , "exec /usr/bin/rpk redpanda start \"$@\""
    ]

-- PostStart gates readiness even on initialized storage. A lost set reply
-- must be resolved by reading the effective value, never by a second write.
durableLifecycle :: Value
durableLifecycle =
  object ["postStart" .= object ["exec" .= object ["command" .= command]]]
  where
    command = ["timeout", "-k", "5", "180", "/bin/sh", "-ec", reconcile]
    reconcile =
      Text.unlines
        [ "set -eu"
        , "config() { timeout -k 1 5 /usr/bin/rpk cluster config \"$@\" -X admin.hosts=127.0.0.1:9644; }"
        , "attempted=no"
        , "while :; do"
        , "  if value=$(config get write_caching_default); then"
        , "    case \"$value\" in"
        , "      false|'\"false\"') exit 0 ;;"
        , "      true|'\"true\"')"
        , "        if [ \"$attempted\" = no ]; then"
        , "          attempted=yes"
        , "          config set write_caching_default false || echo 'checking uncertain cache write' >&2"
        , "        fi ;;"
        , "      *) echo 'unexpected write_caching_default' >&2; exit 1 ;;"
        , "    esac"
        , "  fi"
        , "  sleep 1"
        , "done"
        ]

readinessProbe :: Int -> Value
readinessProbe failureThreshold =
  object
    [ "httpGet"
        .= object
          [ "path" .= txt "/v1/status/ready"
          , "port" .= txt "admin"
          ]
    , "failureThreshold" .= failureThreshold
    , "periodSeconds" .= (5 :: Int)
    ]

dataVolume :: Broker -> Value
dataVolume broker =
  object
    [ "name" .= txt "data"
    , "persistentVolumeClaim" .= object ["claimName" .= brokerPvcName (nameText broker)]
    ]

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

serviceValue :: Broker -> Value
serviceValue broker =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "Service"
    , "metadata" .= metadataValue (brokerServiceName (nameText broker)) broker
    , "spec"
        .= object
          [ "type" .= txt "ClusterIP"
          , "selector"
              .= object
                [ "app.kubernetes.io/name" .= providerText broker
                , "nagare.dev/broker" .= nameText broker
                ]
          , "ports"
              .= toJSON
                [ object
                    [ "name" .= txt "kafka"
                    , "port" .= brokerProviderKafkaPort (broker ^. #provider)
                    , "targetPort" .= txt "kafka"
                    ]
                , object
                    [ "name" .= txt "admin"
                    , "port" .= (9644 :: Int)
                    , "targetPort" .= txt "admin"
                    ]
                ]
          ]
    ]

pvcValue :: Broker -> Value
pvcValue broker =
  object
    [ "apiVersion" .= txt "v1"
    , "kind" .= txt "PersistentVolumeClaim"
    , "metadata" .= metadataValue (brokerPvcName (nameText broker)) broker
    , "spec"
        .= object
          [ "accessModes" .= toJSON (["ReadWriteOnce"] :: [Text])
          , "storageClassName" .= txt "local-path"
          , "resources" .= object ["requests" .= object ["storage" .= quantityText (broker ^. #storageSize)]]
          ]
    ]

brokerConfig :: YP.Config
brokerConfig = YP.setConfCompare keyCompare YP.defConfig

keyCompare :: Text -> Text -> Ordering
keyCompare a b = compare (rank a, a) (rank b, b)
  where
    rank :: Text -> Int
    rank k = maybe maxBound id (lookup k ranks)
    ranks :: [(Text, Int)]
    ranks =
      [ ("apiVersion", 0)
      , ("kind", 1)
      , ("metadata", 2)
      , ("spec", 3)
      , ("name", 0)
      , ("namespace", 1)
      , ("labels", 2)
      , ("nagare.dev/managed-by", 0)
      , ("nagare.dev/broker", 1)
      , ("nagare.dev/broker-provider", 2)
      , ("app.kubernetes.io/name", 0)
      , ("serviceName", 0)
      , ("replicas", 1)
      , ("selector", 2)
      , ("template", 3)
      , ("matchLabels", 0)
      , ("terminationGracePeriodSeconds", 0)
      , ("securityContext", 1)
      , ("containers", 2)
      , ("volumes", 3)
      , ("fsGroup", 0)
      , ("fsGroupChangePolicy", 1)
      , ("image", 1)
      , ("imagePullPolicy", 2)
      , ("command", 3)
      , ("ports", 4)
      , ("resources", 5)
      , ("startupProbe", 6)
      , ("readinessProbe", 7)
      , ("volumeMounts", 8)
      , ("containerPort", 1)
      , ("port", 2)
      , ("targetPort", 3)
      , ("requests", 0)
      , ("limits", 1)
      , ("cpu", 0)
      , ("memory", 1)
      , ("storage", 0)
      , ("httpGet", 0)
      , ("path", 0)
      , ("failureThreshold", 1)
      , ("periodSeconds", 2)
      , ("mountPath", 1)
      , ("persistentVolumeClaim", 1)
      , ("claimName", 0)
      , ("accessModes", 0)
      , ("storageClassName", 1)
      , ("type", 0)
      ]

tshow :: (Show a) => a -> Text
tshow = Text.pack . show
