-- | The Kubernetes kinds the adapter admits for each capability, as lists so
-- the recovery model's kind table (ADR 25) can be checked against them;
-- internal implementation behind Nagare.Inventory.Adapters.KubernetesRuntime.
module Nagare.Inventory.Adapters.KubernetesKinds
  ( readinessKinds
  , supportedUpdateKinds
  , stuckPodReplacementKinds
  )
where

import Nagare.Dsl.Prelude

-- | The (API group, kind) pairs with a proved conditional update form.
supportedUpdateKinds :: [(Text, Text)]
supportedUpdateKinds =
  [ ("", "namespace")
  , ("", "configmap")
  , ("", "service")
  , ("", "secret")
  , ("", "persistentvolumeclaim")
  , ("", "resourcequota")
  , -- EP-300: a later release may revise a Forge namespace's admission rules.
    ("admissionregistration.k8s.io", "validatingadmissionpolicy")
  , ("apps", "deployment")
  , ("apps", "statefulset")
  , -- EP-299: the persistent disk CSI node plugin.
    ("apps", "daemonset")
  , ("serving.knative.dev", "service")
  , -- EP-246: a carried route takes Knative's per-route TLS opt-out in place.
    ("serving.knative.dev", "domainmapping")
  , ("batch", "cronjob")
  , ("networking.k8s.io", "networkpolicy")
  , -- EP-248: revoking a delegation empties its deployer's Roles in place.
    ("rbac.authorization.k8s.io", "role")
  , -- EP-235: the lifecycle worker's ClusterRole names exactly the signing
    -- Secrets of accepted schedules and subscriptions, recompiled in place.
    ("rbac.authorization.k8s.io", "clusterrole")
  ]

-- | The (API group, kind) pairs whose stuck pod the adapter replaces through
-- a reviewed operation (EP-181, RES-4 G3).
stuckPodReplacementKinds :: [(Text, Text)]
stuckPodReplacementKinds = [("apps", "statefulset")]

-- | The (API group, kind) pairs whose readiness the adapter waits for; a Job
-- can also fail terminally.
readinessKinds :: [(Text, Text)]
readinessKinds =
  [ ("batch", "job")
  , ("apiextensions.k8s.io", "customresourcedefinition")
  , ("cert-manager.io", "certificate")
  , ("cert-manager.io", "clusterissuer")
  , ("serving.knative.dev", "service")
  , ("serving.knative.dev", "domainmapping")
  , -- EP-285: a content route's Kourier Ingress.
    ("networking.internal.knative.dev", "ingress")
  , ("apps", "deployment")
  , ("apps", "statefulset")
  , ("apps", "daemonset")
  , ("snapshot.storage.k8s.io", "volumesnapshot")
  ]
