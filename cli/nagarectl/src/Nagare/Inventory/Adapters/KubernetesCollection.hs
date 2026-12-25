-- | The conditional DELETE request for reviewed retained collection. Server
-- preconditions bind the exact UID and resourceVersion; propagation follows
-- each admitted kind's controller children.
module Nagare.Inventory.Adapters.KubernetesCollection
  ( collectionDeleteRequest
  , collectionKinds
  , collectionPathPrefix
  )
where

import Data.Aeson
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Nagare.Dsl.Prelude hiding ((.=))
import Nagare.Resource.Types
import Nagare.Resource.Wire (canonicalValue)

collectionDeleteRequest :: ProviderAddress -> PhysicalIdentity -> Text -> Either Text ([String], Text)
collectionDeleteRequest address uid revision = case address of
  Kubernetes _ "serving.knative.dev" kind (Just _) _
    | nameText kind == "domainmapping" ->
        Left "an Orphan DomainMapping DELETE strands its gateway KIngress; collect it with its controller descendants"
  Kubernetes _ group kind (Just namespace) name
    | Just prefix <- collectionPathPrefix group (nameText kind) -> do
        bytes <-
          canonicalValue
            ( object
                [ "apiVersion" .= ("meta.k8s.io/v1" :: Text)
                , "kind" .= ("DeleteOptions" :: Text)
                , "preconditions"
                    .= object
                      ["uid" .= physicalIdentityText uid, "resourceVersion" .= revision]
                , "propagationPolicy" .= collectionPropagation group (nameText kind)
                ]
            )
        let path =
              prefix
                <> "/namespaces/"
                <> T.unpack (nameText namespace)
                <> "/"
                <> T.unpack (plural (nameText kind))
                <> "/"
                <> T.unpack (nameText name)
        pure (["delete", "--raw", path, "-f", "-"], TE.decodeUtf8 bytes)
  _ -> Left "conditional collection does not support this Kubernetes kind"

-- | Job and StatefulSet Pods are exclusive controller children: orphaning them
-- would leave a running database writer on a retained PVC after its
-- StatefulSet is gone. Other admitted kinds have no controlled children.
collectionPropagation :: Text -> Text -> Text
collectionPropagation "batch" "job" = "Background"
collectionPropagation "apps" "statefulset" = "Background"
-- EP-285: cert-manager owns the Certificate's Secret; Orphan would keep the private key.
collectionPropagation "cert-manager.io" "certificate" = "Background"
collectionPropagation _ _ = "Orphan"

-- | The (API group, kind) pairs a reviewed collection can delete. The
-- recovery model's kind table (ADR 25) is checked against this list.
collectionKinds :: [(Text, Text)]
collectionKinds =
  [ (group, kind)
  | (group, kinds) <-
      [ ("", ["configmap", "secret", "service", "persistentvolumeclaim", "serviceaccount"])
      , ("apps", ["statefulset"])
      , ("rbac.authorization.k8s.io", ["role", "rolebinding"])
      , ("batch", ["cronjob", "job"])
      , ("serving.knative.dev", ["service"])
      , ("cert-manager.io", ["certificate"])
      , ("networking.internal.knative.dev", ["ingress"])
      , -- EP-299: a scratch restore's denial, and a snapshot through its prune.
        ("networking.k8s.io", ["networkpolicy"])
      , ("snapshot.storage.k8s.io", ["volumesnapshot"])
      ]
  , kind <- kinds
  ]

collectionPathPrefix :: Text -> Text -> Maybe String
collectionPathPrefix "" kind
  | kind `elem` ["configmap", "secret", "service", "persistentvolumeclaim", "serviceaccount"] = Just "/api/v1"
collectionPathPrefix "apps" "statefulset" = Just "/apis/apps/v1"
collectionPathPrefix "rbac.authorization.k8s.io" kind
  | kind `elem` ["role", "rolebinding"] = Just "/apis/rbac.authorization.k8s.io/v1"
collectionPathPrefix "batch" "cronjob" = Just "/apis/batch/v1"
collectionPathPrefix "batch" "job" = Just "/apis/batch/v1"
collectionPathPrefix "serving.knative.dev" "service" = Just "/apis/serving.knative.dev/v1"
collectionPathPrefix "cert-manager.io" "certificate" = Just "/apis/cert-manager.io/v1"
collectionPathPrefix "networking.internal.knative.dev" "ingress" = Just "/apis/networking.internal.knative.dev/v1alpha1"
collectionPathPrefix "networking.k8s.io" "networkpolicy" = Just "/apis/networking.k8s.io/v1"
collectionPathPrefix "snapshot.storage.k8s.io" "volumesnapshot" = Just "/apis/snapshot.storage.k8s.io/v1"
collectionPathPrefix _ _ = Nothing

-- | The resource's plural in its API path.
plural :: Text -> Text
plural kind
  | Just stem <- T.stripSuffix "y" kind = stem <> "ies"
  | "s" `T.isSuffixOf` kind = kind <> "es"
  | otherwise = kind <> "s"
