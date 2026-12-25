# Persistent disk CSI driver and snapshot controller

`driver.yaml.tmpl` is Nagare's own manifest for the opt-in volume snapshot capability (ExecPlan 299). It
is derived from the upstream releases below, all under the Apache License 2.0, and its header lists every
change. Every image is pinned by the digest of its multi-architecture index in `registry.k8s.io`. The three
snapshot definitions are the unmodified upstream files in `cluster/bootstrap/vendor/`.

| Component | Version | Source |
| --- | --- | --- |
| Persistent disk CSI driver | v1.29.1 | <https://github.com/kubernetes-sigs/gcp-compute-persistent-disk-csi-driver/tree/v1.29.1/deploy/kubernetes/base> |
| csi-provisioner | v6.4.1 | <https://github.com/kubernetes-csi/external-provisioner/tree/v6.4.1/deploy/kubernetes> |
| csi-attacher | v4.13.1 | <https://github.com/kubernetes-csi/external-attacher/tree/v4.13.1/deploy/kubernetes> |
| csi-snapshotter, snapshot-controller, definitions | v8.7.1 | <https://github.com/kubernetes-csi/external-snapshotter/tree/v8.7.1> |
| csi-node-driver-registrar | v2.18.1 | <https://github.com/kubernetes-csi/node-driver-registrar/tree/v2.18.1> |

The driver stays at v1.29.1 although upstream has a v1.30.1 release: `registry.k8s.io` publishes no image
for it. Check the registry, not only the release page, before moving a pin.

On 2026-12-25 a k3s v1.35.12 API server accepted the definitions and this manifest under strict field
validation. That proves the objects, not the driver: provisioning, attachment and snapshots on a Compute
Engine VM are proved only by the cloud drill of ExecPlan 299.
