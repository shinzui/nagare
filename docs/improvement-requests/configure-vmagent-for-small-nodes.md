---
type: Improvement Request
title: Configure vmagent for small nodes
description: Let each Nagare context review vmagent memory and concurrency settings and reduce duplicate scrape work so metrics collection fits smaller machines.
generated:
  by: process:codex
  at: "2026-12-02T21:12:00Z"
requestId: IR-62
status: proposed
origin: mori://tan/tan-ng-labs
acceptanceCriteria:
  - id: AC-1
    statement: A context can set vmagent memory requests and limits, remote-write queue count, and scrape concurrency through reviewed configuration.
    verification: Review and apply a small-node configuration on a disposable cluster. Confirm the VMAgent resource and pod expose the selected values. Verify that changing VM CPU count leaves explicitly configured concurrency unchanged.
  - id: AC-2
    statement: The k3s scrape configuration can drop duplicate control-plane families from the kubelet stream while preserving kubelet and volume metrics.
    verification: Check that the apiserver stream still has its control-plane metrics, the kubelet stream keeps its own metrics including kubelet_volume_stats_used_bytes, and cAdvisor continues to provide container CPU and memory data.
  - id: AC-3
    statement: A documented small-node configuration sustains normal collection within its configured memory budget.
    verification: Run representative k3s scrapes on a 2- or 4-vCPU context for 24 hours with regular backup jobs. Check for zero vmagent OOM restarts, continuous node-exporter scrapes, and a remote-write backlog that drains after bursts.
---

# Configure vmagent for small nodes

Labs kept the packaged 256 MiB vmagent limit when the VM grew from four to eight vCPUs on
2026-11-23. Live telemetry shows the remote-write queue count doubling from 8 to 16 after the
resize. Scrape volume had also grown. By December 2, the k3s apiserver and kubelet `/metrics`
targets each returned about 57,000 samples and 8 MiB per scrape. Both carried roughly 47,000
control-plane series. A live heap profile attributed most sampled memory to outgoing batch
buffers and scrape processing. vmagent restarted roughly 270 times in 24 hours, leaving
gaps in node-exporter metrics. The Labs operator increased the memory limit to 512 MiB.

Extend the reviewed observability settings from [IR-40](mori://shinzui/nagare/okf/improvement-requests/concepts/IR-40)
to cover vmagent concurrency as well as memory. Allow a context to set its remote-write queue count
and limit concurrent scrape processing, with explicit settings taking precedence over CPU-derived
defaults. Carry the settings through plan, apply, and reconciliation. Provide a reviewed way to cut
duplicate k3s control-plane samples from the kubelet stream and document which settings affect fetch
size, batching, and memory. Preserve the packaged defaults for contexts without overrides.
