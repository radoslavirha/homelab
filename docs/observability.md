---
type: guide
description: How the LGTM stack on server3 collects metrics, logs and traces from every cluster, and how apps send telemetry to it.
tags: [observability, traefik, argocd, kubernetes]
---

# Observability

Central LGTM stack deployed on **server3** only. Collects metrics, logs, and traces from all workloads via a single OpenTelemetry push endpoint. Grafana provides the unified query and dashboard UI.

## Contents

- Architecture overview
- Components
- Internal service addresses
- k8s-monitoring signal flow
- Prometheus — TSDB only
- Loki — Monolithic mode
- Tempo — single-binary mode
- Grafana datasources and correlations
- Dashboards
- Grafana access
- Traefik integration
- Sending telemetry from an application
- Helm values — two-layer structure
- ArgoCD deployment structure
- Deploying / bootstrapping
- Alert routing — where a firing alert goes
- Failed logins against Authentik
- ArgoCD and workload alerting
- Certificate alerting and the renewal path
- Design decisions

## Architecture overview

```mermaid
graph LR
    subgraph Sources["Sources"]
        Traefik["Traefik<br/>(logs + metrics + traces<br/>OTLP gRPC)"]
        Apps["Any app<br/>(OTLP push)"]
    end

    subgraph Server3["SERVER3 — monitoring namespace"]
        subgraph Gateway["Alloy Receiver"]
            Alloy["alloy-receiver<br/>:4317 gRPC<br/>:4318 HTTP"]
        end
        
        Prometheus["Prometheus<br/>TSDB + remote-write"]
        Loki["Loki<br/>Monolithic<br/>filesystem storage"]
        Tempo["Tempo<br/>Single-binary<br/>metricsGenerator"]
        Grafana["Grafana<br/>Dashboards & queries"]
    end

    subgraph External["External endpoints<br/>via Traefik + ExternalDNS"]
        OTelGrpc["otel.server3.homelab.irha.cz:4317<br/>(gRPC)"]
        OTelHttp["otel.server3.homelab.irha.cz:4318<br/>(HTTP)"]
        GrafanaExt["grafana.irha.cz"]
    end

    Traefik -->|OTLP gRPC| Alloy
    Apps -->|OTLP push| Alloy
    
    Alloy -->|metrics| Prometheus
    Alloy -->|logs| Loki
    Alloy -->|traces| Tempo
    
    Tempo -->|span metrics| Prometheus
    
    Grafana -->|datasource| Prometheus
    Grafana -->|datasource| Loki
    Grafana -->|datasource| Tempo
    
    Alloy -.->|IngressRouteTCP| OTelGrpc
    Alloy -.->|HTTPRoute| OTelHttp
    Grafana -.->|HTTPRoute| GrafanaExt
```

**Prometheus never scrapes.** Apps push OTLP to `alloy-receiver`; infrastructure metrics are scraped locally by the same Alloy collector on each cluster. Everything reaches server3 over a single outbound path per cluster — no kube-prometheus-stack, no Prometheus scrape configs.

## Components

| Component | Chart | Version location | Helm values |
|-----------|-------|------------------|-------------|
| k8s-monitoring (Grafana Alloy) | `grafana/k8s-monitoring` | [`apps/observability/K8sMonitoring.yaml`](../gitops/argocd-manifests/apps/observability/K8sMonitoring.yaml) `targetRevision` | [shared](../gitops/helm-values/k8s-monitoring.yaml) · [server1](../gitops/helm-values/server1/k8s-monitoring.yaml) · [server2](../gitops/helm-values/server2/k8s-monitoring.yaml) · [server3](../gitops/helm-values/server3/k8s-monitoring.yaml) |
| Prometheus | `prometheus-community/prometheus` | [`server3/apps/observability/Prometheus.yaml`](../gitops/argocd-manifests/server3/apps/observability/Prometheus.yaml) `targetRevision` | [shared](../gitops/helm-values/prometheus.yaml) · [server3](../gitops/helm-values/server3/prometheus.yaml) |
| Loki | `grafana-community/loki` | [`server3/apps/observability/Loki.yaml`](../gitops/argocd-manifests/server3/apps/observability/Loki.yaml) `targetRevision` | [shared](../gitops/helm-values/loki.yaml) |
| Tempo | `grafana-community/tempo` | [`server3/apps/observability/Tempo.yaml`](../gitops/argocd-manifests/server3/apps/observability/Tempo.yaml) `targetRevision` | [shared](../gitops/helm-values/tempo.yaml) |
| Grafana | `grafana-community/grafana` | [`server3/apps/observability/Grafana.yaml`](../gitops/argocd-manifests/server3/apps/observability/Grafana.yaml) `targetRevision` | [shared](../gitops/helm-values/grafana.yaml) · [server3](../gitops/helm-values/server3/grafana.yaml) |

All charts are deployed by ArgoCD. k8s-monitoring runs on all clusters (managed by the `K8sMonitoring` ApplicationSet under [`roots/RootObservability.yaml`](../gitops/argocd-manifests/roots/RootObservability.yaml)). The LGTM stack (Prometheus, Grafana, Loki, Tempo) is server3-only, managed by [`roots/server3/RootObservability.yaml`](../gitops/argocd-manifests/roots/server3/RootObservability.yaml).

## Internal service addresses

| Service | ClusterIP address | Port |
|---------|-------------------|------|
| Alloy Receiver (gRPC) | `k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local` | 4317 |
| Alloy Receiver (HTTP) | `k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local` | 4318 |
| Prometheus | `prometheus.monitoring.svc.cluster.local` | 80 |
| Loki | `loki.monitoring.svc.cluster.local` | 3100 |
| Tempo (gRPC) | `tempo.monitoring.svc.cluster.local` | 4317 |
| Tempo (HTTP) | `tempo.monitoring.svc.cluster.local` | 3200 |
| Grafana | `grafana.monitoring.svc.cluster.local` | 80 |

## k8s-monitoring signal flow

The `k8s-monitoring` Helm chart deploys Grafana Alloy as the single telemetry ingestion layer. The `alloy-receiver` DaemonSet accepts inbound OTLP from applications and remote clusters, and also handles all local scraping and log collection.

### Collectors — one collapsed instance

Chart v4 removed the built-in named Alloy instances. Collectors are declared under `collectors:` in the shared base, and each feature names the one it runs on. The chart's default layout is **four** collectors, one per role. This repo collapses them into **one**, which is safe only because every cluster is single-node.

| Collector | Presets | Features assigned |
|-----------|---------|-------------------|
| `alloy-receiver` (DaemonSet) | `daemonset`, `filesystem-log-reader`, `otel-receiver`, `clustered` | `applicationObservability`, `clusterMetrics`, `hostMetrics`, `clusterEvents`, `podLogsViaLoki` |

Collapsing loses no telemetry — identical features, scrapes, and data, just one Alloy process instead of four.

It keeps the name `alloy-receiver` on purpose. The Service is `k8s-monitoring-alloy-receiver`, referenced by every app's OTLP URL, [traefik.yaml](../gitops/helm-values/traefik.yaml), the HTTPRoute, and the IngressRouteTCP. Keeping the name means the OTLP endpoint is a stable contract whether the collectors are collapsed or split.

`clusterMetrics` requires the `clustered` preset — the chart refuses to render without it. At one replica it is a no-op.

#### Going multi-node: split the collectors back

The four-way split exists for reasons that apply **only** to multi-node clusters:

| Role | Why the chart splits it | Why it's moot on one node |
|------|-------------------------|---------------------------|
| logs | DaemonSet, reads local `/var/log` | DaemonSet == 1 pod |
| metrics | clustering shards scrape targets across replicas | nothing to shard |
| singleton | >1 replica duplicates k8s events | only ever 1 replica |
| receiver | scales independently with ingest volume | ingest is small |

Adding a second node to any cluster **without splitting** causes: k8s events emitted once per node (N duplicates in Loki), duplicated scrape targets, and a single OOM taking out all telemetry at once. The exact replacement block is in the header comment of [gitops/helm-values/k8s-monitoring.yaml](../gitops/helm-values/k8s-monitoring.yaml).

### Pod logs — Loki pipeline, not OpenTelemetry

Chart v4 split pod-log collection into `podLogsViaLoki` and `podLogsViaOpenTelemetry`. This repo uses `podLogsViaLoki` on **all** clusters: the OpenTelemetry variant needs `otelcol.receiver.filelog`, which is still public-preview in Alloy and requires lowering the collector's `stabilityLevel`. The Loki-format logs are bridged into an OTLP destination automatically via `otelcol.receiver.loki` — on server1/server2 that is the forwarding destination to server3, and on server3 it is the local Loki destination, which is now `type: otlp` as well. So pod logs are Loki-format only up to the bridge; everything reaches Loki as OTLP.

### Supplemental telemetry services

Chart v4 moved kube-state-metrics and node-exporter into the `telemetryServices` subchart, where every service defaults to `deploy: false`. Both are enabled in the shared base — `clusterMetrics` needs kube-state-metrics and `hostMetrics` needs node-exporter. `windows-exporter` stays off (all nodes are Talos Linux).

### Metric allow-lists

Each `clusterMetrics` scrape target is filtered by the chart's built-in allow-list (`useDefaultAllowList: true`, the default). Extend it with `metricsTuning.includeMetrics` — the chart **concatenates** the default list and the additions, so nothing already collected is dropped. Replacing `useDefaultAllowList` instead is the risky path and is not used here.

Two adjustments are in place, both in `gitops/helm-values/k8s-monitoring.yaml`, and both exist to make probe failure visible:

**`kube_pod_status_ready`** (added to the kube-state-metrics allow-list) — the chart default carries `kube_pod_status_phase`, `kube_pod_status_reason` and the container restart/waiting series, but not this one. The custom apps gate readiness on MongoDB/EMQX, so a dependency outage takes their pods out of the Service Endpoints while `phase` stays `Running` and `restarts_total` stays flat. Without this metric that outage changes nothing in Prometheus and no alert can fire.

**`kubeletProbes`** (enabled; off by default) — kubelet's own `prober_*` counters, scraped from `/metrics/probes` on each node. This is a **separate scrape target** from `kube-state-metrics`, but it reuses the node discovery, serviceaccount token and TLS config of the existing `kubelet` scrape, so it needs no extra RBAC. `kube_pod_status_ready` says a pod is NotReady; `prober_probe_total` says *which* probe failed. `probe_type="Readiness"` failing while `probe_type="Liveness"` stays clean is what proves the shallow-liveness/deep-readiness split is working. It also surfaces probe flapping that never reaches `failureThreshold`.

`prober_probe_duration_seconds` is excluded — a histogram costing roughly 7× the rest of `prober_*`, answering a question (probe latency) that only matters when tuning `timeoutSeconds`. Timeouts still appear in `prober_probe_total` as `result="failed"`. The exclusion is applied post-scrape in Alloy, so it saves storage and remote-write, not scrape work.

> `prober_probe_total` carries a `pod_uid` label, which is regenerated on every pod restart — series accumulate with churn instead of staying flat. If cardinality grows, drop it with a `labeldrop` rule under `kubeletProbes.extraMetricProcessingRules`.

No alerting consumes either metric yet; that is a separate piece of work pending a notification channel.

### server3 fan-out routing (local)

| Signal | Destination | Chart destination `type` |
|--------|-------------|--------------------------|
| metrics | `http://prometheus.monitoring…:80/api/v1/write` | `prometheus` |
| logs | `http://loki.monitoring…:3100/otlp` (native OTLP, `/v1/logs`) | `otlp` |
| traces | `tempo.monitoring…:4317` (OTLP gRPC) | `otlp` |

#### Why logs use `type: otlp`, not `type: loki`

`type: loki` renders `otelcol.exporter.loki` — Alloy's own converter, explicitly *"unrelated to the standard `lokiexporter`"*. Three behaviours are hardcoded in it, and every one is fatal here:

- the log line is **always** the JSON envelope `{"body":…,"attributes":…,"resources":…}`; Alloy's converter has no `loki.format` hint
- `StructuredMetadata` is **always** `nil` — every case in its `convert_test.go`
- only resource attributes named in the `loki.resource.labels` hint become labels; everything else is folded back into the line

Everything arriving over OTLP passed through it: Traefik's logs, the pod logs server1/server2 bridge over the wire, and any SDK logs. The result was a double-encoded line whose only structured metadata was Loki's own `detected_level` guess — which then read `unknown`, because an escaped `\"level\":\"info\"` inside the envelope defeats the heuristic.

Loki's native OTLP ingest does the right thing instead: body → log line, resource attributes → index labels, and severity / `trace_id` / `span_id` / scope / every log attribute → structured metadata. See Grafana's own [native OTLP vs Loki exporter](https://grafana.com/docs/loki/latest/send-data/otel/native_otlp_vs_loki_exporter) comparison.

This is not new. The pre-k8s-monitoring OTel gateway already exported to `:3100/otlp` (`394db38^:gitops/helm-values/server3/otel-gateway.yaml`, exporter `otlp_http/loki`); the migration to k8s-monitoring regressed it.

**There is deliberately no second `type: loki` destination.** It would split the label schema by cluster — server3's own scraped logs on Loki-native labels, server1/server2's on OTel labels — because server3 cannot tell a bridged pod log from an SDK log. Both arrive on the same `otelcol.receiver.otlp`, and the chart exposes no `otelcol.connector.routing`. One destination, one schema, all three clusters.

#### Two overrides the destination needs

**`clusterLabels: []`.** The default `[cluster, k8s.cluster.name]` renders an *unconditional* `set(attributes["cluster"], "server3")` into the destination's transform, which every log passes through — including logs from server1/server2 that already carry the correct value, stamped by their own destination transform. Under `type: loki` that stamp only reached `loki.write`'s `external_labels`, so it corrupted the label while leaving the resource attribute intact (the old data shows `k8s_cluster_name=server3` sitting over `resources.k8s.cluster.name=server1`). Under native OTLP the resource attribute *is* the label, so the unconditional set would relabel every cluster's logs as server3. Guarded OTTL in `processors.transform.logs.resource` replaces it, setting the value only when absent.

**`delete_key(attributes, "loki.resource.labels")`.** `applicationObservability` sets this hint on the **resource** context; the otlp destination's built-in cleanup only deletes it from the **log** context, so it survives. Harmless when `otelcol.exporter.loki` consumed it — but native OTLP ingest files anything it does not recognise as structured metadata, leaving a literal `loki_resource_labels="cluster, namespace, job, pod"` on every record.

#### Resulting log shape

Verified by POSTing a synthetic record to the live Loki 3.7.1 `/otlp/v1/logs` (HTTP 204):

| | |
|---|---|
| **line** | the log body, verbatim |
| **index labels** | `k8s_cluster_name`, `k8s_namespace_name`, `k8s_pod_name`, `k8s_container_name`, `service_name`, `service_namespace` — Loki's `default_resource_attributes_as_index_labels` |
| **structured metadata** | `severity_text`, `severity_number`, `detected_level`, `trace_id`, `span_id`, `scope_name`, `cluster`, `stream`, and every log attribute |

> **Label names changed.** Queries now use the OTel names (`k8s_pod_name`, `k8s_namespace_name`, `k8s_cluster_name`) rather than the Loki-native ones (`pod`, `namespace`, `cluster`). `cluster`, `container` and `stream` still exist as **structured metadata** — filterable with `| cluster = "server1"`, just not indexed. Accepted deliberately; the alternative is adding them to Loki's `distributor.otlp_config.default_resource_attributes_as_index_labels`.

> For logs the chart's `logToResource` map does the heavy lifting on the bridged Loki-format pod logs, promoting `pod`/`namespace`/`container`/`service_name`/`deployment`/`statefulset`/… into their `k8s.*` and `service.*` resource-attribute equivalents before they reach Loki. That is why scraped pod logs land with the same index labels as SDK logs.

### server1/server2 forwarding (OTLP to server3)

All signals are forwarded via a single OTLP destination to `otel.server3.homelab.irha.cz:4317`, **over TLS but unauthenticated**. Traefik terminates against `server3-tls` on the `otlp-grpc` entrypoint and forwards plaintext h2c to `alloy-receiver` — gRPC without TLS is h2c, so the receiver holds no certificate. The route matches a real `HostSNI`, which is what makes the endpoint encrypted-only: `HostSNI(*)` would also match connections carrying no SNI at all.

Both senders verify the public chain (`tls.insecure: false`, no skip-verify) against the system roots in the Alloy image. What is still missing is proof of *who* is connecting: anything on the LAN that speaks TLS can inject telemetry. A bearer token would not help — `alloy-receiver` has never validated one, since k8s-monitoring exposes no server-side OTLP auth. Real authentication means mTLS: a Traefik `TLSOption` with `clientAuth` against an internal CA, plus a client certificate per cluster (the destination supports `tls.cert`/`tls.key`).

> **Why there is no bearer token.** An earlier design sent one. It cannot work over this transport: gRPC refuses to attach per-RPC credentials to an insecure channel — `the credentials require transport level security` — so combining `tls.insecure: true` with `auth.type: bearerToken` stops the exporter from starting at all, and no telemetry leaves the cluster. Nothing is lost by dropping it, because server3's `alloy-receiver` never validated the token either: `k8s-monitoring` exposes no server-side OTLP auth. The endpoint has always relied on private-network isolation.
>
> To get real authentication, terminate TLS on `otel.server3.homelab.irha.cz` and then reinstate `tls.insecure: false` plus the `auth` block and `collectorCommon.alloy.envFrom`. The `otel-auth-token` ExternalSecret is left in place on server1/server2 for exactly that. Traefik ForwardAuth in front of `alloy-receiver` remains the alternative.

## Prometheus — TSDB only

Prometheus runs in TSDB mode with `--web.enable-remote-write-receiver`. No scraping is configured. All metrics arrive via Alloy remote-write or directly from Tempo's metricsGenerator.

The Helm release is named `prometheus` and `server.fullnameOverride: prometheus` is set so the Kubernetes Service is `prometheus.monitoring.svc.cluster.local:9090` (without the default `-server` suffix).

Sub-components disabled: **alertmanager** (Prometheus's built-in alert router — routes firing alerts to email, Slack, PagerDuty, etc.; unnecessary for a homelab with no on-call), kube-state-metrics, prometheus-node-exporter, prometheus-pushgateway.

Retention: **30 days**. Storage: 20 Gi Longhorn PVC.

## Loki — Monolithic mode

Loki runs as a single binary (Monolithic deployment mode). Receives logs from Alloy on port 3100 via the **native OTLP endpoint** (`/otlp/v1/logs`) — not the Loki push API; see [Why logs use `type: otlp`](#why-logs-use-type-otlp-not-type-loki). Uses filesystem storage backed by a 20 Gi Longhorn PVC.

Structured metadata is required and is on by default for schema v13 + TSDB. All ingest defaults are untouched, including `distributor.otlp_config.default_resource_attributes_as_index_labels` — that list is what determines which resource attributes become index labels, and Loki caps index labels at 15 (current usage: ~6).

Auth is disabled (`auth_enabled: false`). Schema v13 (TSDB store). Self-monitoring and canary pods are disabled.

> **Note:** Loki v13.x renamed `SingleBinary` to `Monolithic` as the `deploymentMode` value. The `singleBinary:` config key still controls replica count and persistence.

## Tempo — single-binary mode

Tempo stores traces locally at `/var/tempo/traces` with a 20 Gi Longhorn PVC and a **14-day** retention (`336h`).

**metricsGenerator** is enabled. It derives RED metrics (rate, error, duration) from incoming traces and remote-writes them to Prometheus. This produces `traces_*` metric series in Prometheus, which Grafana uses for the service graph and span metrics features.

## Grafana datasources and correlations

Datasources are provisioned automatically via ConfigMaps watched by the Grafana sidecar (label `grafana_datasource: "1"`). All ConfigMaps live in [gitops/k8s-manifests/server3/grafana/](../gitops/k8s-manifests/server3/grafana/). Hand-built dashboards (label `grafana_dashboard: "1"`) load from the same directory — see [Dashboards](#dashboards) below.

| Datasource | UID | URL |
|------------|-----|-----|
| Prometheus | `prometheus` | `http://prometheus.monitoring.svc.cluster.local` (port 80, default) |
| Loki | `loki` | `http://loki.monitoring.svc.cluster.local:3100` |
| Tempo | `tempo` | `http://tempo.monitoring.svc.cluster.local:3200` |

### Cross-datasource correlations configured

- **Traces → Logs** (`tracesToLogsV2`): Tempo links to Loki with a `customQuery` filtering the **structured-metadata** field — `{k8s_cluster_name=~".+"} | trace_id = "$${__span.traceId}"`. `filterByTraceID` is off: it appends a *line* filter (`|= "<traceID>"`), and since logs moved to Loki's native OTLP ingest the trace ID is structured metadata, not text in the line, so that filter matches nothing.
- **Traces → Metrics** (`tracesToMetrics`): Tempo links to Prometheus `traces_spanmetrics_*` series (from metricsGenerator).
- **Service graph** (`serviceMap`): Tempo service graph queries Prometheus for topology.
- **Logs → Traces** (`derivedFields`): Loki links to Tempo via `matcherType: label` on `trace_id` — again structured metadata, so the previous `matcherRegex: "trace_id=(\w+)"` line scan no longer applies.
- **Node graph**: enabled on Tempo datasource.

> Both directions depend on `trace_id` being structured metadata. Anything that puts logs back on the Loki push API breaks both.

## Dashboards

Two delivery paths, both active at once, both provisioned — nothing is clicked into Grafana by hand.

| Path | Where it is declared | How it reaches Grafana | Folder comes from |
| --- | --- | --- | --- |
| **Declared** (upstream, third-party) | `dashboards:` in [gitops/helm-values/grafana.yaml](../gitops/helm-values/grafana.yaml) | the chart's `download-dashboards` initContainer curls the JSON at pod start | the `dashboardProviders` entry — one provider per folder |
| **Hand-built** (ours) | a ConfigMap in [gitops/k8s-manifests/server3/grafana/](../gitops/k8s-manifests/server3/grafana/) labelled `grafana_dashboard: "1"` | the sidecar writes it to the dashboards path and Grafana's file provisioner picks it up | the `grafana_folder` annotation on the ConfigMap |

Declaring costs three lines and stays current with upstream; the trade is that `download_dashboards.sh` runs `set -euf` with `curl -skf`, so an unreachable source fails the initContainer and **Grafana will not start** until it is back. Hand-building costs a JSON blob in git and never tracks upstream again.

### Current inventory

| Dashboard | Path | Folder | Covers |
| --- | --- | --- | --- |
| dotdc Kubernetes set (Global, Namespaces, Nodes, Pods, CoreDNS, API Server) | declared, pinned `v3.0.6` | `Kubernetes` | nodes, namespaces, pods, CoreDNS, control plane |
| Alloy mixin (resources, controller, opentelemetry) | declared, pinned `v1.18.0` | `Observability` | collector health and OTLP egress |
| ArgoCD | declared, pinned `v3.3.7` | `GitOps` | app sync/health, reconcile latency |
| [Traefik Opentelemetry](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.dashboard.traefik.opentelemetry.yaml) | hand-built | `Traefik` | ingress RED metrics + access/error logs |
| [Platform — Storage, Network & Telemetry](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.dashboard.platform.yaml) | hand-built | `Platform` | Longhorn, Cilium/Hubble, Tempo/Loki |
| [Loxone valves](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.dashboard.loxone.valves_temperature_humidity.yaml) | hand-built | `Loxone` | InfluxDB2 home telemetry |

### Screen an upstream dashboard before adopting it

Four checks, all answerable from the JSON and a handful of instant queries, in about a minute. Skipping any of them has already shipped a broken dashboard here at least once.

1. **Cluster variable — and panels that actually use it.** Three clusters remote-write into one Prometheus. A dashboard with no `cluster` variable sums server1 + server2 + server3 into a single series and renders it confidently. That is worse than an empty panel. Declaring the variable is not sufficient; walk the parsed panels (recursing into rows) and confirm the queries filter on it. Do not grep the raw JSON — the quotes are backslash-escaped and a naive grep returns 0 for dashboards that are filtering correctly.
2. **Metric names, by instant query.** Never by the metric-name index: the index still lists series that stopped being collected but are inside the 30-day retention, so a name can be listed and return nothing.
3. **The labels the queries filter on.** A dashboard can reference only metrics that exist and still be entirely blank. Cilium's `hubble-network-overview-namespace.json` referenced 4 live metrics with 8/8 queries cluster-filtered, and every panel was empty, because all of them filter on `source_namespace` / `destination_namespace` — labels Hubble does not emit unless its handlers are given context options.
4. **The value encoding, not just the label names.** grafana.com 16888 (Longhorn) passes checks 1–3 and still reports every degraded volume as healthy: it expects `longhorn_volume_robustness` to be numerically encoded (`== 1` healthy, `== 2` degraded), while this Longhorn emits a 0/1 flag on a `state` label. Its compatibility arm spells that label `robustness`, which does not exist, so the fallback `== 1` matches whichever state is currently true and counts it as healthy.

Anything OTLP-exported needs one more check: the OTLP→Prometheus translation appends unit suffixes to dimensionless instruments (`traefik_open_connections` arrives as `traefik_open_connections_ratio`) and **replaces histogram bucket boundaries with the OTel defaults**, so any query pinned to an `le` value copied from upstream silently returns nothing.

### Why Longhorn, Cilium, Hubble, Tempo and Loki are hand-built

Every published dashboard for these five failed one of the checks above, and patching them all would have meant vendoring five upstream JSONs that could then never be bumped. One hand-built dashboard covers them instead, cluster-scoped throughout, with a multi-select `cluster` variable whose All option is safe because every query aggregates `by (cluster, ...)`.

| Upstream candidate | Why not |
|---|---|
| Longhorn grafana.com 16888 | no `cluster` variable at all, and the robustness/state encoding above |
| Cilium `cilium-dashboard.json` | no `cluster` variable; its only scoping var is `pod` with `allValue: "cilium.*"`, which straddles all three clusters |
| Cilium operator dashboard | 9 of 11 metrics are AWS ENI/EC2 IPAM series that bare-metal Talos never emits |
| Hubble `hubble-*.json` | filter on `source_namespace` / `destination_namespace`, which do not exist here |
| `tempo-operational.json` | 4 hardcoded Grafana Labs datasource UIDs kill 22 of 71 panels; the rest is microservices-mode Tempo |
| `loki-operational.json` | 27 panels filter `job=~"…/(distributor\|ingester\|querier…)"`; this Loki is monolithic with `job="monitoring/single-binary"` |

### Conditions that are permanent, not incidents

Five panels read alarming and are reporting the truth about a deliberate (or at least known) configuration. Documented so nobody debugs them twice:

- **"Disk space allocated" sits near or above 100% on busy volumes, and that is not a full disk.** `longhorn_volume_actual_size_bytes` counts blocks allocated, not bytes in use. Longhorn thin-provisions and never releases a block once written unless a filesystem-trim job runs, and snapshots count toward it, so any write-churning volume ratchets up and stays there — it can exceed 100% because snapshot and metadata overhead sits outside the nominal capacity. Measured 2026-08-14: EMQX 100.2% allocated against **7.7% filesystem used**, Prometheus 94.7% against **27.0%**. The panel that answers "is this volume filling up" is **Filesystem used**, from `kubelet_volume_stats_*`. Note the two cannot share a legend — the kubelet labels are `namespace` / `persistentvolumeclaim`, Longhorn's are `pvc_namespace` / `pvc`.
- **Degraded volumes is non-zero on every cluster, and Healthy volumes reads 0.** The `longhorn` StorageClass requests `numberOfReplicas: "3"` while each cluster is a single node, so exactly one replica can ever be scheduled and every volume sits at `robustness: degraded` forever. `defaultSettings.defaultReplicaCount: 1` does **not** fix this — the StorageClass is rendered from the chart's `persistence.*` keys, and a parameter set there wins over the global default setting. [iac/clusters/helm-values/longhorn.yaml](../iac/clusters/helm-values/longhorn.yaml) now carries `persistence.defaultClassReplicaCount: 1`; it takes effect on `terraform apply` per cluster, and volumes that already exist additionally need `spec.numberOfReplicas` patched, since the StorageClass only governs new ones.
- **Volumes with no backup equals the volume count.** `backupTarget` is empty, so `longhorn_backup_*` does not exist at all. The panel starts telling the truth the moment a backup target is configured.
- **Hubble flow panels have no namespace dimension.** The counters are aggregate-only by design; adding `sourceContext=namespace;destinationContext=namespace` would cost roughly namespace × namespace series per handler per cluster.
- **The Telemetry row is blank for server1 and server2.** Loki and Tempo run on server3 only. The panels are still cluster-filtered so they stay correct if that ever changes.

The `longhorn_*_usage_millicpu` / `_memory_usage_bytes` families are absent for a different reason: Longhorn derives them from the Kubernetes metrics API, and no metrics-server is deployed on any cluster (`v1beta1.metrics.k8s.io` does not resolve). Container CPU and memory for those same pods are already available from cadvisor via the Kubernetes dashboards, so no panel here depends on them.

## Grafana access

Authentik is the only way in. `grafana.irha.cz` is in the Public tier of the exposure spec, so the password form is not something to leave reachable on it.

Two settings in [grafana.yaml](../gitops/helm-values/server3/grafana.yaml) do the work, and they close **different** doors — closing one alone closes neither:

| Setting | What it closes | If left open |
|---|---|---|
| `[auth] disable_login_form` | The username/password form in the browser | Anyone reaching the page gets a password prompt |
| `[auth.basic] enabled` | HTTP Basic on the whole API | `curl -u admin:… https://grafana.irha.cz/api/org` authenticates from anywhere the name resolves |

A third, `[auth.generic_oauth] auto_login`, skips the "Sign in with Authentik" click — with no local form there is nothing else on that page to choose.

How to tell the API door is actually shut, without needing the password: send a **deliberately wrong** basic credential and read the `messageId`.

```bash
curl -s -u nosuchuser:wrongpassword https://grafana.irha.cz/api/org
```

| Response | Means |
|---|---|
| `"messageId":"auth.unauthorized"` or `"api-key.invalid"` | Correct. No password client is registered — the request fell through to the bearer/API-key client, which cannot accept a username and password at all |
| `"messageId":"password-auth.failed"` | **Basic auth is still on.** Grafana routed it to the password client and merely rejected the value. A correct password would have worked |

Bearer tokens are a separate client and keep working throughout. The `claude` and `copilot` service accounts are both Admin, so the full API stays reachable with a token — reach for that before the break-glass below.

### Admin credentials

The admin account and its password both stay. The account still owns provisioned objects, and the password is what the break-glass uses once the form is temporarily back. What disappeared is the ability to use it without a deliberate re-enable.

Credentials are stored in OpenBao and synced to the `monitoring` namespace via ExternalSecret ([ExternalSecret.grafana.admin.yaml](../gitops/k8s-manifests/server3/grafana/ExternalSecret.grafana.admin.yaml)).

| OpenBao path | Key | Maps to |
|---|---|---|
| `secret/server3/grafana` | `admin-user` | `grafana-admin` Secret → `.admin-user` |
| `secret/server3/grafana` | `admin-password` | `grafana-admin` Secret → `.admin-password` |

Seed command (run before applying RootObservability):

```bash
bao kv put secret/server3/grafana admin-user=admin admin-password=<strong-password>
```

### Break-glass: getting in when Authentik is down

The real dependency chain is **OpenBao → Authentik → Grafana**. OpenBao reseals on a reboot and needs three key shares by hand; until it is unsealed Authentik has no secrets, and until Authentik answers, Grafana's login page is a redirect into a dead IdP. Losing Grafana's login is a *symptom* of that chain, so check it from the bottom up before touching anything here.

Try these in order. The first two cost nothing and need no privileges.

**1. Is it only the redirect?** `auto_login` sends `/login` straight to Authentik. Append the bypass parameter to stop that for one visit:

```
https://grafana.irha.cz/login?disableAutoLogin=true
```

Be clear about what this does and does not do: it stops the redirect and serves the login page. With the form disabled that page offers the same Authentik button and nothing else — **it is not a password path**. It is worth 5 seconds because it tells you whether Grafana itself is healthy.

**2. Do you need the UI at all?** Most emergencies are queries or a provisioning fix, and those are API work. A service-account token still authenticates as Admin with `Authorization: Bearer …` — no re-enable, no restart, no ArgoCD changes. Only carry on if you genuinely need the browser.

**3. Re-enable the password path.**

Read this before running it, because the obvious version does not work. `grafana-server3` is not a top-level Application: it is owned by `root-observability-server3`, which is owned by `bootstrap`, and **every level has `selfHeal: true`**. Taking `automated` off the child alone lasts about 90 seconds — measured 2026-09-21: the parent re-synced at 10:35:43 and restored `automated` from git, the child re-synced at 10:36:40, and the env override from step 2 went with it. In an emergency that looks like the password login working and then silently vanishing while you are still using it.

So the automation comes off all three, top down:

```bash
# 1. Stop ArgoCD reverting the change, at EVERY level of the app-of-apps chain.
#    Child-only is not enough — the parent puts it straight back.
for app in bootstrap root-observability-server3 grafana-server3; do
  kubectl --context admin@server3 -n argocd patch application "$app" \
    --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
done

# 2. Re-enable the form and basic auth on the running Deployment.
#    Env vars override ini keys as GF_<SECTION>_<KEY>, periods becoming underscores.
kubectl --context admin@server3 -n monitoring set env deploy/grafana \
  GF_AUTH_DISABLE_LOGIN_FORM=false GF_AUTH_BASIC_ENABLED=true GF_AUTH_GENERIC_OAUTH_AUTO_LOGIN=false
kubectl --context admin@server3 -n monitoring rollout status deploy/grafana

# 3. Log in as admin with the password from OpenBao (needs OpenBao unsealed — if it is not,
#    that is the actual outage, and `bao` is where to go first):
#      bao kv get -field=admin-password secret/server3/grafana

# --- do the emergency thing ---

# 4. Put it back. ALL of it. Leaving automation off anywhere in the chain is how a cluster
#    silently stops tracking git — and `bootstrap` being off stops the WHOLE cluster, not
#    just Grafana.
kubectl --context admin@server3 -n monitoring set env deploy/grafana \
  GF_AUTH_DISABLE_LOGIN_FORM- GF_AUTH_BASIC_ENABLED- GF_AUTH_GENERIC_OAUTH_AUTO_LOGIN-
for app in grafana-server3 root-observability-server3 bootstrap; do
  kubectl --context admin@server3 -n argocd patch application "$app" \
    --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
done
```

Afterwards, confirm you actually closed it again, and that nothing was left switched off:

```bash
# want: messageId auth.unauthorized
curl -s -u nosuchuser:wrongpassword https://grafana.irha.cz/api/org

# want: only the two network-policies apps, which are deliberately manual
kubectl --context admin@server3 -n argocd get applications \
  -o custom-columns='NAME:.metadata.name,AUTOMATED:.spec.syncPolicy.automated' --no-headers | grep '<none>'
```

`network-policies-server1-production` and `-sandbox` are **expected** in that output — they run manual on purpose ([NetworkPolicies.yaml](../gitops/argocd-manifests/apps/network-policies/NetworkPolicies.yaml)), for the same reason this runbook exists: `selfHeal` would undo the emergency rollback the next time ArgoCD reconciled. Anything *else* listed still has automation off and you left it that way.

#### What of this is tested

Measured against the live instance on 2026-09-21, not reasoned about:

- **All three env overrides work**, each confirmed by its own signal: `/login` answering 200 instead of a 307 (`auto_login` off), `"disableLoginForm":false` in the login page's bootstrap data (form back), and the wrong-credential probe flipping from `auth.unauthorized` to `password-auth.failed` (Basic back). The last is the one that matters — it is the password client being registered again, which is what makes the admin password usable.
- **The child-only automation patch does not hold**, with the timings above.
- **The restore is clean**: `spec.syncPolicy` came back byte-identical to its pre-test value.

Not tested: whether disabling all three levels holds for the length of a real emergency. The three-level form above follows from the ownership chain but has not been exercised end to end.

### Provisioning reloads are restarts now

Closing basic auth had one non-obvious consequence, because the k8s-sidecars are themselves API clients: all three authenticated to `/api/admin/provisioning/*/reload` as the admin **user** over HTTP Basic, and k8s-sidecar speaks Basic only. So the hot reload is gone and `skipReload` stops the calls from failing forever.

What replaces it, per kind:

| Kind | How a change now reaches Grafana |
|---|---|
| Dashboards | Unchanged. The sidecar still watches and writes files; the provider's `updateIntervalSeconds: 30` poll picks them up |
| Datasources | A pod restart. File provisioning for these runs at startup only |
| Alert rules | A pod restart. Same |

The restart is automatic. Stakater Reloader watches by name for `grafana-alerts-*`, `grafana-alerting-*` and `grafana-datasource-*` ConfigMaps in `monitoring` and rolls the Deployment when one changes — the entries are anchored regexes, so a **new** alert or datasource ConfigMap is matched without editing the list. Matched is not restarted, though: Reloader acts on **update**, not on create, so the commit that adds a ConfigMap needs a `kubectl rollout restart` (or any later edit) before Grafana loads it. Confirm by pod age. A one-shot initContainer repopulates the provisioning directory before Grafana boots, which is what makes the restart deterministic rather than a race.

Two things worth knowing:

- `grafana_dashboard` ConfigMaps are deliberately **not** matched. The 30s poll already applies them and a full restart per dashboard edit is pure cost.
- Every restart re-runs the `download-dashboards` initContainer, which fetches each third-party dashboard with `curl -skf` under `set -euf`. **If upstream is unreachable, Grafana does not start.** That trade-off is described in [grafana.yaml](../gitops/helm-values/grafana.yaml); it is the price of not vendoring the JSON.

To apply a provisioning change by hand (or if you suspect the restart did not happen):

```bash
kubectl --context admin@server3 -n monitoring rollout restart deploy/grafana
```

## Traefik integration

Traefik pushes **traces and metrics** via OTLP gRPC to `alloy-receiver`. Logs are no longer pushed over OTLP — Traefik writes them to stdout and Alloy collects them via `podLogsViaLoki`, so `logs.*.otlp` and `experimental.otlpLogs` were removed.

```yaml
# gitops/helm-values/traefik.yaml  (shared — all clusters)
logs:
  general:
    level: INFO
  access:
    enabled: true
    format: json          # CLF (the default) is unparseable by `| json`
    fields:
      headers:
        defaultmode: drop
        names:
          X-Real-Ip: keep
          Cf-Connecting-Ip: keep
          Cf-Ipcountry: keep

tracing:
  otlp:
    grpc:
      endpoint: "k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local:4317"
      insecure: true

metrics:
  otlp:
    addEntryPointsLabels: true
    addRoutersLabels: true
    addServicesLabels: true
    grpc:
      endpoint: "k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local:4317"
      insecure: true
```

- **Traces** appear in Tempo and are linked to application-level spans via the `traceparent` header.
- **Metrics** (per-entrypoint, per-router, per-service) appear in Prometheus under the `traefik_*` namespace.
- **Logs** (general + access) appear in Loki via Alloy pod-log collection — no Traefik-side OTLP config required.

### Why access logs are JSON

The chart default is `common` (CLF), a plain text line. The [Traefik dashboard](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.dashboard.traefik.opentelemetry.yaml) parses every log panel with `| json` and reads Traefik's field names (`OriginStatus`, `RequestMethod`, `RequestPath`, `ServiceAddr`), so under CLF all of them render empty while the metric panels look healthy. JSON also emits `"level":"info"`, which is what turns `detected_level` from `unknown` into a usable filter for the error-log panel.

Request headers are dropped wholesale by Traefik's default (`fields.headers.defaultmode: drop`); the three the dashboard reads are kept by name. Loki's `| json` rewrites `-` to `_`, so `request_X-Real-Ip` is queried as `request_X_Real_Ip`. The `Cf-*` pair only populates behind Cloudflare and is simply absent on the private network.

### Access log ↔ trace correlation

With tracing enabled Traefik writes the trace context into every access log record — but only in the structured formats, which is the second reason for `format: json`. It writes it **twice**, as `TraceId`/`SpanId` (its own stdio spelling) and as `trace_id`/`span_id`, so the lowercase extraction in `podLogsViaLoki.extraLogProcessingStages` that serves the Winston-instrumented APIs already covers Traefik unchanged. Access logs get the same Loki→Tempo derived field and `tracesToLogsV2` correlation with no Traefik-specific stage.

Verified on a live line (Traefik v3.6.12): `trace_id`, `span_id` and `level` all land in structured metadata, and `detected_level` reads `info` instead of `unknown`.

## Sending telemetry from an application

### From server1 / server2 (external)

Two external endpoints are exposed via Traefik on server3:

| Protocol | Endpoint | Traefik route |
|----------|----------|---------------|
| OTLP HTTP | `http://otel.server3.homelab.irha.cz` | HTTPRoute (Traefik port 80, plaintext — no 80 → 443 redirect exists) → backend port 4318 |
| OTLP gRPC | `otel.server3.homelab.irha.cz:4317` | IngressRouteTCP, **TLS** (`server3-tls`, real HostSNI) → backend port 4317 h2c. Encrypted but unauthenticated |

The gRPC endpoint uses raw TCP passthrough (`HostSNI(*)`), so no TLS is required from the client.

### From server3 (in-cluster)

Use the ClusterIP address directly — no Traefik hop needed:

```
OTLP HTTP:  http://k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local:4318
OTLP gRPC:  k8s-monitoring-alloy-receiver.monitoring.svc.cluster.local:4317
```

All three signal types (metrics, logs, traces) are accepted on both endpoints.

### Custom apps log to stdout; Alloy scrapes it

The Node.js APIs set `otel.logs.enabled: false` in their config templates — one `"logs"` block per app per environment, in `gitops/helm-values/server1/apps/<app>/{production,sandbox}.yaml`. Metrics and traces still go over OTLP; logs do not. Winston writes JSON to stdout and `podLogsViaLoki` collects it, the same path as every other workload in the cluster.

This was reconsidered twice, so the reasoning is worth recording.

`otel.logs.enabled` was `true` until `394db38` (the k8s-monitoring migration) turned it off. It was briefly turned back on, on the grounds that the scraped copy was much worse — an unreadable double-encoded line whose only structured metadata was a `detected_level` that read `unknown`. **That was true, but the cause was the destination, not scraping.** `otelcol.exporter.loki` was flattening every OTLP log into a JSON envelope. Once the destination moved to Loki's native OTLP endpoint, the scraped copy became good on its own and the comparison that justified SDK export no longer held.

What each path gives, after the destination fix:

| | scraped stdout | SDK OTLP |
|---|---|---|
| line | the Winston JSON, readable via `\| json \| line_format` | `message` directly |
| `level` | `detected_level` resolves correctly, plus an explicit `level` field | `severityText`/`severityNumber` |
| `trace_id`/`span_id` | structured metadata, via the `stage.json` below | native LogRecord fields |
| other Winston fields | query-time with `\| json` | structured metadata, automatically |
| `service.name`/`.version` | `resource.opentelemetry.io/*` pod annotations, injected by the chart | on the Resource |
| `process.*`, `host.*`, `telemetry.sdk.*` | **unavailable** | present |
| timestamp | kubelet's read time | the record's own |
| **pre-init boot output, OOMKills, unflushed batch buffer** | **captured** | **lost** |

That last row decided it. SDK export cannot cover anything emitted before the exporter initializes — that is structural, not a tuning problem. The kubelet writes pod logs to disk, so scraping survives boot failures, OOMKills and Alloy outages alike. The attributes scraping cannot recover (`process.*`, `host.arch`, `telemetry.sdk.*`) are ones the apps never set deliberately; the two they do set are recovered by pod annotation.

Running both was considered — the duplicate costs only ~2% of total ingest — but it means two copies of every line and two shapes to reason about, for a second copy of logs already captured well.

#### Resource attributes come from the chart

The `app` chart injects these onto every pod template, in `deployment.yaml` and `rollout.yaml`:

```yaml
resource.opentelemetry.io/service.name: <application name>
resource.opentelemetry.io/service.version: <image.tag>
```

The pod-logs pipeline labelmaps any `resource.opentelemetry.io/*` annotation into a Loki label, and its `service_name` detection chain prefers that annotation over the `app.kubernetes.io/name` label.

`service.name` was already correct without this — the annotation, the label and the app's own `serviceName` config all resolve to the same application name — so it is declared to stop depending on that coincidence. `service.version` is the real gain: it is the one attribute the apps push to the SDK that cannot reach stdout. Templating it from `image.tag` means it cannot drift from the deployed image and picks up the per-environment override automatically. A per-app `podAnnotations` entry still overrides either.

`service_version` lands as **structured metadata**, not an index label — `service.version` is absent from both Loki's default index-label list and the otlp destination's `logToResource` map. That is the same place SDK export put it.

#### Trace correlation needs two stages

Everything in a Winston JSON line is just characters, including the `trace_id`/`span_id` that `@opentelemetry/instrumentation-winston` injects. Grafana's Loki→Tempo derived field (`matcherType: label`) and Tempo's `tracesToLogsV2` customQuery both read structured metadata, so without parsing they find nothing. `podLogsViaLoki.extraLogProcessingStages` restores it:

```yaml
extraLogProcessingStages: |-
  stage.json {
    expressions = { level = "level", trace_id = "trace_id", span_id = "span_id" }
  }
  stage.structured_metadata {
    values = { level = "level", trace_id = "trace_id", span_id = "span_id" }
  }
```

> **Both stages must be in `extraLogProcessingStages`.** It is tempting to put the extraction here and the mapping in the chart's own `structuredMetadata:` key, but the chart renders that key's `stage.structured_metadata` *before* this block (`charts/feature-pod-logs-via-loki/templates/_processing.alloy.tpl:54` vs `:79`), so it would run before `stage.json` had extracted anything and silently map nothing.

Only three fields, all injected by the OTel instrumentation rather than by application code, so they do not drift as the apps change what they log. Everything else stays queryable at read time with `| json`; enumerating more here would couple the platform values to three apps' logging schemas in another repo.

Safe cluster-wide: `stage.json` extracts nothing and passes the line through untouched when it is not JSON, so Cilium, Longhorn and nginx logs are unaffected.

Trace context survives `otel.logs.enabled: false` — the injection comes from the winston *instrumentation*, not the exporter.

#### Reading these logs in Grafana

The stored line is the raw Winston JSON. To render it like the SDK did:

```logql
{service_name="qr-manager-api"} | json | line_format "{{.message}}"
{service_name="qr-manager-api"} | json | line_format "{{.level}}{{if .scope}} [{{.scope}}]{{end}} {{.message}}"
```

Query-time only — nothing changes at ingest and the raw JSON stays stored. `detected_level` already drives level colouring without any parsing.

`qr-manager-ui` and the other non-SDK workloads need nothing extra — they are plaintext, already collected, and now carry `service.name`/`service.version` from the same chart injection.

#### Open item (deferred)

**Re-evaluate `podLogsViaOpenTelemetry`.** It uses `otelcol.receiver.filelog`, which does JSON parsing, severity mapping, timestamp parsing and trace-context extraction as declarative operators and emits native OTLP LogRecords. That is the OTel-native version of what the `stage.json` block above does by hand — it would drop the Loki→OTLP bridge entirely and produce proper severity and record timestamps rather than kubelet read times.

It was skipped because the receiver was public-preview in Alloy and required lowering the collector's `stabilityLevel`. Worth rechecking on each chart bump; if it has gone stable, it is the better long-term shape for this pipeline.

## Helm values — two-layer structure

```
gitops/helm-values/k8s-monitoring.yaml           ← shared base: feature toggles, no destinations
gitops/helm-values/<cluster>/k8s-monitoring.yaml ← cluster name + destinations
```

Both files are applied on every cluster. The shared base carries only the feature toggles (`clusterMetrics`, `hostMetrics`, `podLogs`, `clusterEvents`, `applicationObservability`) and the four Alloy collector roles — never a `destinations` entry, since those are entirely cluster-specific. LGTM backend apps (Prometheus, Grafana, Loki, Tempo) run only on server3.

## ArgoCD deployment structure

```
gitops/argocd-manifests/
  roots/
    RootObservability.yaml                     ← sync-wave "3" — App-of-Apps for all clusters
    server3/
      RootObservability.yaml                   ← sync-wave "3" — App-of-Apps for server3 LGTM stack
  apps/observability/
    K8sMonitoring.yaml                         ← k8s-monitoring chart + k8s-manifests/<cluster>/k8s-monitoring (AppSet, all clusters)
  server3/apps/observability/
    Prometheus.yaml                            ← prometheus chart
    Loki.yaml                                  ← loki chart
    Tempo.yaml                                 ← tempo chart
    Grafana.yaml                               ← grafana chart + ExternalSecret + datasource ConfigMaps + HTTPRoute
```

Both Root Applications are discovered by the meta [`Bootstrap.yaml`](../gitops/argocd-manifests/Bootstrap.yaml) (`directory.recurse: true` over `roots/`). No manual `kubectl apply` of Root Applications — the single `Bootstrap.yaml` apply on server3 owns them.

Sync-waves inside each Application guarantee ordering:
- wave `-50`: ExternalSecret + datasource ConfigMaps (must exist before Grafana starts)
- wave `100`: HTTPRoutes + IngressRouteTCP (Traefik must be running before routes bind)

## Deploying / bootstrapping

Handled end-to-end by the server3 Bootstrap flow — no observability-specific manual steps beyond seeding secrets.

Prerequisites before the `RootObservability` waves sync:

1. Seed Grafana admin secret: `bao kv put secret/server3/grafana admin-user=admin admin-password=<…>` (see [secrets.md](secrets.md)).
2. Seed shared OTLP bearer token: `bao kv put secret/otel-gateway/auth-token token=$(openssl rand -base64 32 | tr -d '=+/')`. server1/server2 k8s-monitoring reads this path via ESO into the `otel-auth-token` secret; server3 does not need it. Their ESO policies must include a read grant for `secret/otel-gateway/*` (see [iac.md](iac.md) step 3.d).
3. Ensure `RootGateway` (wave 2) has finished — Traefik is up so HTTPRoutes bind.

After that, `RootObservability` and `server3/RootObservability` sync automatically in wave 3 via `Bootstrap.yaml`. No standalone applies.

## Alert routing — where a firing alert goes

Since 2026-09-21 a firing alert reaches Slack. One contact point, one policy tree, both in git:
[`ConfigMap.grafana.alerting.notifications.yaml`](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.alerting.notifications.yaml).

| Piece | Value |
|---|---|
| Contact point | `slack-irha-homelab`, uid `homelab-default` (uid is stable on purpose — renaming it orphans the receiver), type `slack` |
| Destination | Slack incoming webhook, `irha-homelab` workspace |
| Credential | OpenBao `secret/server3/grafana`, key `alert-webhook-url` |
| Path to the pod | ExternalSecret `grafana-alerting` → Secret → `/etc/secrets/grafana-alerting/webhook-url` → `$__file{}` |

**Adding a rule never means editing the routing file.** Attach `severity: warning` or
`severity: critical` to a rule and it routes itself — the policy tree matches labels, not rule
names. That is the whole reason the rules and the routing are separate files.

**`policies:` replaces the entire notification policy tree — it does not merge.** The tree in
that file is therefore the complete routing configuration for this Grafana, and the UI's copy
is not editable while provisioning is in place. There is no way to add a route "just for now"
in the UI; edit the file.

**The credential path has one rule: `bao kv patch`, never `bao kv put`.** That OpenBao path
also holds `admin-user` and `admin-password`, and `put` replaces the whole path — it would take
the break-glass credential with it.

```bash
export BAO_ADDR=https://vault.server3.homelab.irha.cz
read -rs U && bao kv patch secret/server3/grafana alert-webhook-url="$U"; unset U

# keys only — never dump the whole path, it prints admin-password too
bao kv get -format=json secret/server3/grafana | jq '.data.data | keys'
```

`$__file{}` is expanded at **provisioning time, which is startup only** (there is no reload
endpoint left — see [Provisioning reloads are restarts
now](#provisioning-reloads-are-restarts-now)). A rotated webhook therefore needs a pod restart.
It gets one automatically: the Secret is mounted by the Deployment, so `reloader.stakater.com/auto`
covers it.

### Timing, and why it is slow on purpose

| Setting | Root | `severity: critical` |
|---|---|---|
| `group_wait` | 30s | 10s |
| `group_interval` | 5m | 5m |
| `repeat_interval` | **12h** | 2h |

The 12h repeat is deliberate, against Grafana's 4h default. These are slow-burning
infrastructure alerts — a certificate has three weeks left when the first warning fires.
Hourly repeats would train the operator to swipe the channel away, which is the one failure
mode that makes the whole channel worthless.

Grouping is `alertname` + `cluster`, not the default `grafana_folder` + `alertname`: three
clusters' certificate warnings would otherwise collapse into one message that names one
cluster.

### Two things this does not do

- **A silence is runtime state, not git.** Grafana → Alerting → Silences. It lives in the
  Grafana DB on the Longhorn PVC and survives the restarts above — so a silence set to cover a
  maintenance window does not disappear when a ConfigMap changes, and equally will not
  disappear on its own if you forget it.
- **Every channel depends on the house's internet connection.** An alert *about* the internet
  connection will not arrive. Accepted deliberately: the alternative is a second delivery path
  nobody maintains, which fails silently and is discovered exactly when it is needed.

### Verifying it, and changing channel later

Password auth is gone from the API, so `curl -u admin:…` **401s**. Use a service-account token
(`claude` and `copilot` are both Admin) or the Grafana MCP:

```bash
GET /api/v1/provisioning/contact-points   # want the `slack-irha-homelab` receiver
GET /api/v1/provisioning/policies         # want the tree, with the critical route
```

A file on disk is not a provisioned contact point — and after a ConfigMap **create** (as
opposed to an update) Reloader does not roll the pod at all, so confirm by pod age, never by
the ArgoCD sync badge:

```bash
kubectl --context admin@server3 -n monitoring get pods -l app.kubernetes.io/name=grafana
```

Swapping Slack for ntfy.sh later is a two-line change: `type: slack` → `type: webhook` plus
`httpMethod: POST` in the receiver, and a new value under the same OpenBao key. The key is
named `webhook-url` rather than `slack-url` for exactly that reason.

## Failed logins against Authentik

[`ConfigMap.grafana.alerts.authentik.yaml`](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.alerts.authentik.yaml),
`Platform` folder, evaluated every minute. Certificate expiry is the alert the homelab needed
while it was private; these are the ones that matter now `auth.irha.cz` answers from the
internet. No new plumbing — Authentik's pod logs already reach Loki through Alloy.

**The reputation policy locks an account out at 5 failed attempts, and that ceiling is the
whole design.** It makes a naive "N failures in five minutes" rule wrong: above N=5 it is
unreachable for a single account, so a targeted attack on one username would never alert no
matter how long it ran. The lockout is therefore the primary signal, and a failure count is
only a backstop.

| Rule | Fires when | What it can name |
|------|-----------|------------------|
| Authentik account locked out by failed logins | any account reaches reputation score `-5` | the account **and** the source IP |
| Burst of failed logins against Authentik | more than 4 `Invalid credentials` in 5m | nothing — this signal has no username |

```logql
# primary — the lockout, one instance per account + source
sum by (for_user, for_ip) (count_over_time({k8s_namespace_name="authentik"}
  | json | logger="authentik.policies.reputation.signals" | amount="-5" [5m]))

# backstop — raw password-stage failures, independent of the reputation policy
sum(count_over_time({k8s_namespace_name="authentik"} | json | event="Invalid credentials" [5m]))
```

**Expect both to fire together** for anything past one lockout — 5 failures is simultaneously a
lockout and 5 failures. Separate alertnames means two Slack messages, not one. That is
deliberate: the backstop exists for the case that silences the first rule entirely, which is the
reputation policy being unbound from the authentication flow. **If the burst alert fires and the
lockout alert does not, that is the finding** — nothing is stopping the guesses.

### What was measured, 2026-09-21

Every number and field name below came from this Loki over a 7-day window. Each contradicts the
obvious guess, which is why they are written down:

- **`amount` is the cumulative reputation score, not a per-event delta.** A failure streak logs
  `-1, -2, -3, -4, -5`; successes log `0`…`+5`. Filtering `amount="-1"` counts only the *first*
  failure of each streak — 7 lines where there were really 22. `amount="-5"` is an exact lockout
  detector.
- **Only the reputation line carries identity.** It has `for_user` and `for_ip`. The password
  stage's own failure line (`event: "Invalid credentials"`, logger `authentik.flows.stage`)
  carries neither — only a `request_id`.
- **Match with `| json | field=`, never a bare `|=` substring.** `login_failed` as a substring
  also matches the admin UI's own request URLs
  (`/api/v3/events/events/volume/?actions=login_failed`), so browsing the events page in
  Authentik would fire the alert.
- **`cluster` is structured metadata here, not a label**, so it cannot reach an alert from the
  log stream. Both rules carry a static `cluster: server3` label — the policy tree groups by
  `alertname` + `cluster`, and without it the group key would carry an empty cluster.
- **Baseline:** 22 failures, 4 lockouts (`radoslav` ×3, `mfatest` ×1), worst 5-minute window 5 —
  all of it login-hardening testing by the operator.

Both rules use `noDataState: OK`, unlike the certificate rules: no data means nobody is failing
a login, which is the good case, whereas a missing certificate series means the scrape broke.

**When one fires**, check the source address first — a LAN address is almost certainly a
household member locked out of their own account rather than an attack. Full detail is in
Authentik's own event log (Admin → Events → Logs, `action=login_failed`); clearing a lock is the
Reputation snippet in [identity.md](identity.md) § Login surface.

## ArgoCD and workload alerting

[`ConfigMap.grafana.alerts.argocd.yaml`](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.alerts.argocd.yaml)
and [`ConfigMap.grafana.alerts.workloads.yaml`](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.alerts.workloads.yaml),
`Platform` folder, evaluated every minute. Before these, nothing said a release had not arrived:
a failed sync leaves the previous revision serving, and once its retries are spent (5 by default)
an automated sync is **not retried on the same commit**, so a failed migration hook or PostSync
provisioner simply stops the release with every badge still green. In August 2026 the controller stopped reconciling for hours and
everything read Synced/Healthy.

| Rule | Fires when | `for` | Severity |
|------|-----------|-------|----------|
| ArgoCD sync failed | a sync operation ended `Failed` or `Error` in the last 15m | — | warning |
| ArgoCD app Degraded | `health_status="Degraded"`, App-of-Apps parents excluded | 15m | critical in `production`, else warning |
| ArgoCD auto-synced app stuck OutOfSync | `OutOfSync` with `autosync_enabled="true"` | 30m | warning |
| ArgoCD reconciliation stalled | fewer than 1 reconcile per app in 30m, **or no ArgoCD metrics at all** | 5m | critical |
| Job failed | `kube_job_failed{condition="true"}` — the Job gave up, not a retry | — | warning |
| Deployment rollout stuck | `Progressing=false`, i.e. past `progressDeadlineSeconds` | 5m | warning |

**Expect overlap.** A failed hook Job also fails its sync, and a stuck rollout also turns its app
Degraded 15 minutes later. The workload rules are the ones that name the object, and they also
cover Jobs no sync owns.

### What was measured, 2026-10-17

- **Every `argocd_*` series carries `cluster="server3"`** — where the controller is scraped, not
  where the app runs. The per-app rules join `argocd_app_info` to `argocd_cluster_info` on
  `dest_server` and take `cluster` from the ArgoCD cluster name (`in-cluster` keeps `server3`).
  Without it a server1 app reads "on server3" and three clusters fold into one Slack message.
- **The App-of-Apps parents report their children's health.** The Lua health check that makes
  sync waves wait (in `gitops/helm-values/server3/argocd.yaml`) also makes `bootstrap` and the
  `root-*` apps go Degraded with any child. They are excluded from the Degraded rule, or one fault
  would send three alerts.
- **`increase()` misses a sync counter's first failure.** The `phase="Failed"` series for an app
  does not exist until that app first fails and appears already at 1. The rule adds an
  `unless … offset 15m` arm for that; backtested over 30 days, mealie-server1's first failure
  fired only through it.
- **`kube_job_failed` exists only for a Job that has failed.** kube-state-metrics emits nothing
  for healthy Jobs, so the series has never been seen here — no Job has failed in retention. It
  is collected already: the chart's default allow-list has `kube_job.*`. Successful PostSync
  provisioner Jobs have never been scraped at all; `HookSucceeded` deletes them within a scrape
  interval.
- **Baseline over 7 days:** Degraded at most 9 minutes (external-secrets during an upgrade),
  autosync OutOfSync at most 2 minutes, reconciles per app per 30m never below 8.9 (the default
  180 s timer gives ~10). Prometheus retention starts 2026-09-17, so the August stall itself is
  not in the data.

Only the reconcile rule uses `noDataState: Alerting` — its NoData means ArgoCD is not scraped,
which silences the other three ArgoCD rules too. For the rest, no series is the healthy case.

### What the fire test showed, 2026-10-18

The first run made each rule except OutOfSync and reconcile-stalled fire on sandbox: a non-existent
image tag on `qr-manager-ui`, and an always-failing PreSync hook Job on `qr-manager-api`. Four things
contradicted the design:

- **`$labels` does not survive file provisioning in a *label* value.** The Degraded rule's
  `severity: '{{ if eq $labels.dest_namespace "production" }}…'` was stored as
  `{{ if eq .dest_namespace … }}` — `$labels` stripped, as if expanded as an environment variable
  — and Grafana renders an invalid template as plain text, so the instance carried the literal
  template as its severity and matched neither route. Annotations keep `$labels` intact. In a
  label template write `.Labels.<name>`.
- **A failed hook Job is replaced on every retry.** ArgoCD v3.5 attached `retry: {limit: 5}` to
  the automated and API-patched syncs here even though `spec.syncPolicy` has none, and each
  retry's `BeforeHookCreation` deletes the failed Job before recreating it. When the retries run
  out the operation ends `Failed` (`retried 5 times`), and the last attempt's Job and pod stay
  until the next sync's `BeforeHookCreation`: on 2026-11-08 the final failed pod was still there
  12 minutes later, gone only when the next sync started. A sync started from the UI had no
  retries, left the failed Job in place, and "Job failed" fired. **For hooks, "ArgoCD sync failed"
  is the alert that counts**; "Job failed" is for Jobs no sync deletes. Read the last attempt's
  log in the cluster first. On server1 Loki has the earlier attempts' whole output
  (`onlyGatherNewLogLines: false`, on persistent positions). On server2 and server3 Alloy still
  seeks to the end of a new file, so the first seconds, or a fast Job's entire output, can be missing.
- **The counter counts operations, not attempts.** `argocd_app_sync_total` takes the operation's
  *final* phase. A failed attempt followed by a successful retry adds one `Succeeded` and no
  `Failed`, so it raises nothing.
- **A manual sync of a multi-source app must set `revisions`, not `revision`.** Patching
  `{"operation":{"sync":{"revision":"HEAD"}}}` runs the first attempt at HEAD, but the retries use
  `operation.sync.revisions`, which ArgoCD fills with the *last synced* commits. Twice here the
  hook failed at HEAD and the retry then "succeeded" at the old commit, without the hook. For a
  multi-source app (every custom app), name the commit once per source:

  ```bash
  R=$(git rev-parse origin/main)
  kubectl --context admin@server3 -n argocd patch application <name> --type merge \
    -p "{\"operation\":{\"sync\":{\"revisions\":[\"$R\",\"$R\",\"$R\"]}}}"
  ```

  A source that is a Helm chart repository takes its chart version in that slot, not a commit —
  the `authentik-blueprints` skill builds the list from `spec.sources`.

The second run (issue #19) fired the remaining two, and caught a correctly labelled Degraded
message. All six rules have now reached Slack (`#grafana-alerts`) and resolved.

- **Reconcile-stalled, NoData branch.** `argocd-application-controller` scaled to 0 on server3.
  The pod was gone in 2 s — too fast for the `argocd` Application's selfHeal to restore its own
  replica count — and the rule went Pending (NoData) **98 s** later, once Alloy marked the series
  stale, then Firing after `for: 5m` (6.5 min from the scale) and reached Slack 15 s after that as
  `critical`. A NoData instance keeps the rule's own alertname and labels (no `DatasourceNoData`), so
  it routes like any other. Scaled back to 1, it went Normal on the next evaluation (~2 min) — the
  30-minute `increase()` is still well above 1 from the samples before the stop. The "< 1 reconcile"
  branch has not fired; a half-stalled controller cannot be produced safely.
- **OutOfSync.** A ConfigMap with an invalid name (`alerttest_INVALID`) added to the qr-manager-api
  sandbox app. The API server rejected it, the sync ended `Failed` after 5 retries (~5.5 min), and
  automated sync did not try the same commit again, so the app sat `OutOfSync` with nothing else
  changed. Pending from the first evaluation, Firing 30 m later, in Slack as `warning` with the
  destination cluster (`server1`).
- **"ArgoCD sync failed" resolves while the app is still broken.** It is a 15-minute event window:
  it went RESOLVED in Slack 15 minutes after the failure with the app unchanged. When the failure
  leaves resources unapplied, **OutOfSync is the alert that holds the fault**. A failed PostSync
  hook runs after everything is applied and leaves the app `Synced`, so for that one the RESOLVED
  sync-failed message is the last word — read it as "stopped alerting", not "fixed".
- **Degraded renders `severity=warning` for sandbox**, through to Slack — the `.Labels` fix holds.

**When one fires**, the annotations carry the next command. The usual first step for any ArgoCD
alert:

```bash
kubectl --context admin@server3 -n argocd get application <name> \
  -o jsonpath='{.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
```

## Certificate alerting and the renewal path

Three wildcard certificates carry every HTTPS name in the homelab — `server1-tls`,
`server2-tls`, `server3-tls`, one per cluster, each in that cluster's `traefik` namespace.
One failed renewal takes out every HTTPS name on that cluster at once, so this is the single
highest-leverage thing in the stack to watch.

**How renewal works.** cert-manager requests a new certificate at **30 days before expiry**
(90-day Let's Encrypt lifetime, renewed at two thirds). It solves ACME DNS-01 by writing a
`_acme-challenge` TXT record to Cloudflare, waits for the self-check, then deletes it — about
90 seconds, entirely unattended. The service never has to be publicly reachable; only the
*name* is proven. Failures are retried quietly and logged to a pod nobody reads, which is
exactly why the alerts below exist.

**Alert rules** — [`ConfigMap.grafana.alerts.certificates.yaml`](../gitops/k8s-manifests/server3/grafana/ConfigMap.grafana.alerts.certificates.yaml),
provisioned through the same labelled-ConfigMap path as datasources and dashboards
(`grafana_alert: "1"`, collected by the `grafana-init-sc-alerts` **initContainer** — see
[Provisioning reloads are restarts now](#provisioning-reloads-are-restarts-now)). They live
in the `Platform` folder in Grafana.

| Rule | Fires when | Why that threshold |
|------|-----------|--------------------|
| TLS certificate expiring soon | under 21 days remaining, for 1h | renewal starts at 30 days, so this is over a week of failures — past anything transient, with three weeks left to fix by hand |
| TLS certificate not Ready | `certmanager_certificate_ready_status{condition="True"}` is 0, for 30m | catches what the expiry metric cannot see, such as a certificate never issued at all |
| ACME ClusterIssuer not Ready | `certmanager_clusterissuer_ready_status{condition="True"}` is 0, for 30m | a dead ACME account or revoked Cloudflare token surfaces here weeks before any certificate is near expiry |

All three use `noDataState: Alerting`. A missing series is the *more* dangerous case, not a
quieter one — it means the scrape broke or cert-manager is gone, and nothing is watching
expiry at all.

**These are routed** — since 2026-09-21 they reach Slack through the `slack-irha-homelab`
contact point.
`severity: critical` (a certificate that is not Ready) takes the faster route; `severity:
warning` takes the root. See [Alert routing](#alert-routing--where-a-firing-alert-goes).

**When one fires:**

```bash
# What does cert-manager think the state is?
kubectl --context admin@<cluster> -n traefik describe certificate <cluster>-tls

# The in-flight attempt, if any — CertificateRequest, then Order, then Challenge
kubectl --context admin@<cluster> -n traefik get certificaterequest,order,challenge

kubectl --context admin@<cluster> -n cert-manager logs deploy/cert-manager --tail=100
```

The two failure modes worth knowing:

- **Cloudflare token expired or revoked.** The Challenge stalls with a DNS-01 error.
  The token lives at `secret/<cluster>/cert-manager` in OpenBao and reaches the cluster via
  ExternalSecret — see [docs/secrets.md](secrets.md).
- **DNS-01 self-check cannot resolve.** cert-manager runs with
  `dns01RecursiveNameserversOnly` against public resolvers on purpose: the cluster's own
  resolver is UniFi, which answers with LAN addresses and knows nothing of the `_acme-challenge`
  record at Cloudflare. Pointing cert-manager at the LAN resolver would stall every issuance.

## Design decisions

### Why no kube-prometheus-stack?

kube-prometheus-stack bundles Prometheus Operator, Alertmanager, node-exporter, kube-state-metrics, and dozens of default alerting rules. For a homelab with no on-call requirements and a push-only pipeline, this is unnecessary complexity. The standalone `prometheus-community/prometheus` chart gives a bare TSDB without the operator machinery.

### Why Prometheus never scrapes directly

Prometheus itself has no scrape configs and no network path to remote clusters. Scraping is done **locally on each cluster by Alloy** (kube-state-metrics, node-exporter, ServiceMonitor/PodMonitor discovery), which then remote-writes into Prometheus on server3. Apps still push OTLP to `alloy-receiver`. Everything reaches Prometheus over a single outbound path per cluster — no firewall rules for Prometheus to reach back into server1/server2.

### Why k8s-monitoring instead of a standalone OTel Collector?

The `grafana/k8s-monitoring` chart deploys Grafana Alloy with pre-built configurations for cluster metrics, host metrics, pod logs, cluster events, and OTLP reception. This replaces both the otel-gateway (central OTLP ingestion) and the per-namespace Apps OTel Collector forwarders with a single chart deployment per cluster. Infrastructure telemetry (node/pod metrics, logs, events) comes for free without additional configuration.

### Why server3 only (not multi-cluster)?

The LGTM stack is intentionally centralised. All clusters push telemetry to server3 over the LAN. Running Prometheus/Loki/Tempo replicas on every cluster would fragment data and multiply storage requirements. Future multi-cluster support (e.g. Thanos, Grafana Alloy agents) can be added incrementally without restructuring the current single-hub design.
