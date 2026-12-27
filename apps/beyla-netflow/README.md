# K3s egress measurement plan

## Goal

Measure internet-bound traffic from K3s workloads and reconcile workload-level flow metrics with bytes transmitted by each node. The measurements must cover ARC runners (including DIND), AI Factory, ordinary pods, and traffic that bypasses the local caches.

## Stage 1 in this change

- Run Beyla on every eligible K3s node, including control-plane nodes and nodes without topology labels.
- Keep the existing CIDR-aggregated cache and inbound flow series.
- Export public IPv4 internet egress from the K3s pod CIDR (`10.42.0.0/16`) to Alloy. Aggregate it by node, namespace, and transport. Replace the source owner name with a constant for this series so ephemeral runner names do not create churn. Do not export pod names or public destination IPs.
- Exclude the more-specific public ranges `185.242.32.0/22` (Sysclay/DC), `87.205.14.224/32` (LDC egress/Tailscale), and `20.52.52.88/32` (admin workstation/Tailscale) from internet egress. They are known mesh/admin destinations even though their addresses are globally routable.
- Use Alloy's built-in Unix exporter with only the `netdev` collector to export `node_network_transmit_bytes_total` for each interface. Mount host `/proc` and `/sys` read-only. This is a node-level reference counter; it includes non-internet traffic and must not be summed across virtual and physical interfaces.
- Send the new series through the existing Grafana Cloud metrics destination. This stage does not change the cache dashboard or route metrics to another backend.

## Rollout and acceptance

1. Sync the GitOps Application and confirm one Beyla and one Alloy metrics pod are Ready on every K3s node, including all control-plane nodes.
2. Confirm Alloy's exporter is healthy and `node_network_transmit_bytes_total` is present with `node` and `device` labels for each node interface.
3. Generate a controlled public IPv4 request from a test pod and confirm the corresponding `beyla_network_flow_bytes` series increments with the test namespace, node, and transport. Confirm requests to the known public DC/mesh/admin ranges do not enter the internet series, and cache/inbound series still arrive.
4. Compare the node's interface counter deltas with router NetFlow/IPFIX for the same interval. Identify the actual uplink device per node and document expected differences caused by internal traffic, retransmissions, and observation points.
5. Only after these checks, add dashboard panels and alerts for egress totals and gaps.

## Follow-up stages

### Stage 2: complete classification and attribution

- Inventory Pod CIDRs, IPv6 status, interfaces, routes, and SNAT points for every K3s node and egress site.
- Add IPv6 pod egress once the cluster's IPv6 Pod CIDR and internal ranges are known; verify that RFC1918, ULA, Tailscale, and inter-DC traffic are not classified as public internet.
- Add a low-cardinality per-pod or owner view only where needed. Keep an aggregated namespace view for routine dashboards.
- Correlate ARC runner pod identity and workflow `run_id`; treat DIND traffic as traffic from the runner pod unless runtime-level telemetry can identify the nested container.
- Treat host-originated image pulls as node-level traffic. Correlate them with containerd pull events and registry-cache access logs to identify images and bytes; Beyla pod metrics alone cannot attribute a pull that happens before a pod starts.

### Stage 3: reconciliation and operations

- Collect NetFlow/IPFIX at each internet egress router, including KRA, and compare router totals with node uplink counters and Beyla pod-flow totals.
- Maintain an allowlist of public Tailscale/mesh peer addresses so they do not fall into the public-internet catch-all CIDR.
- Add Grafana panels for pod egress by DC, node, namespace, and transport; host uplink bytes by device; cache hits/upstream bytes; and a reconciliation gap.
- Alert on missing per-node telemetry, exporter/Beyla health failures, and sustained gaps between router totals and node/workload metrics.

## Limits of Stage 1

- Pod egress attribution is IPv4-only until the cluster's IPv6 Pod CIDR is verified and added.
- The source metric is aggregated by namespace, not `run_id` or individual runner pod.
- Host network counters include all transmitted traffic on each interface; they are not an internet-only counter. Router flow reconciliation and interface inventory are needed to identify the public uplink and calculate the internet total.
- Host-network pods and pre-start image pulls are visible only in host/interface totals in this stage.
- A public Tailscale peer not listed in the CIDR table can be counted as internet traffic until the peer address is added. The three known public DC/mesh/admin ranges listed above are already excluded.

## References

- [Beyla network metrics](https://grafana.com/docs/beyla/latest/network/)
- [Beyla network metric attributes and cardinality](https://grafana.com/docs/beyla/latest/metrics/cardinality/)
- [Alloy `prometheus.exporter.unix`](https://grafana.com/docs/alloy/latest/reference/components/prometheus/prometheus.exporter.unix/)
