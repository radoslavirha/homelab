# GitOps

ArgoCD manifests, Helm values and raw Kubernetes manifests for all clusters. ArgoCD runs on **server3** only and manages
the workloads of every cluster through `destination.server`.

What runs on which cluster: [AGENTS.md](../AGENTS.md#clusters). Building or adding a cluster:
[quickstart.md](../docs/quickstart.md).

## App-of-Apps

`Bootstrap.yaml` is a meta App-of-Apps that recursively discovers every Root Application under
`argocd-manifests/roots/`. Each Root App discovers the ApplicationSets of its stage in `argocd-manifests/apps/<stage>/`,
or in `argocd-manifests/server3/apps/<stage>/` for what exists on server3 alone. An ApplicationSet has a list generator
with one `{cluster, clusterServer}` element per cluster it targets, so committing a file or an element is the whole
installation step.

Nothing reconciles `ArgoCD.yaml` and `Bootstrap.yaml` themselves: a change to one of them is applied by hand.

## Sync waves

Each Root App carries an `argocd.argoproj.io/sync-wave` annotation, and ArgoCD waits for every Root App of a wave to be
**Healthy** before it starts the next one. What that waits for depends on what the Root App holds:

- **Applications** (the Root Apps under `roots/server3/`): their workloads. That needs the Lua health check for the
  Application CRD in [argocd.yaml](helm-values/server3/argocd.yaml)
  ([ArgoCD upgrade notes](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/1.7-1.8)).
- **ApplicationSets** (all the others): only that each has generated its Applications, not that those run. An
  ApplicationSet that names a cluster ArgoCD does not know is Degraded and stops the waves.

So the table gives the order of *creation*. An app that still misses something fails its sync and is retried 5 times, for
about 5 minutes ([measured](../docs/observability.md#what-the-fire-test-showed-2026-10-18)). After that it stays failed
until a new commit or one manual sync.

| Wave | Root App | Why this wave |
|------|----------|---------------|
| 1 | `RootInfra` | ESO and its CRDs: an `ExternalSecret` of any other app fails to apply until they exist |
| 2 | `RootGateway` | Traefik brings the Gateway that every route in later waves references. ExternalDNS needs ESO for its UniFi key |
| 2 | `server3/RootDashboards` | The OpenBao route at `vault.server3.homelab.irha.cz`, which ESO on server1 and server2 reads secrets through |
| 3 | `RootObservability` | k8s-monitoring needs Traefik and the OTLP token from ESO |
| 3 | `server3/RootObservability` | Grafana needs its admin secret from ESO; Prometheus, Loki and Tempo come with it |
| 3 | `server3/RootIdentity` | Authentik needs ESO for its secrets and Traefik for its route. It is a consumer of the platform, not part of it |
| 3 | `RootIoT` | InfluxDB2, EMQX and Telegraf need ESO and Traefik |
| 3 | `RootDatabases` | MongoDB and PostgreSQL need ESO, MongoDB also Traefik's TCP entrypoint |
| 3 | `RootDashboards` | Headlamp, Hubble and Longhorn UI need Traefik for their routes |
| 4 | `RootApps` | Our own apps need the databases and EMQX |
| 4 | `RootHousehold` | Third-party apps need ESO and Traefik. They bring their own PostgreSQL, so not wave 3's databases |
| 5 | `RootNetworkPolicies` | The policies select workloads by label in namespaces they do not create; a default-deny before the things it allows is how a bootstrap deadlocks |

### Inside a stage and inside an app

- Inside a stage only `iot-infra` comes first, because its ApplicationSet carries the annotation. On the `template` of an
  ApplicationSet it orders nothing: the controller creates those Applications, no Root App syncs them. cert-manager, the
  PostgreSQL cluster and Telegraf have it there, so only the retries make up for ESO, the operator or the provisioner
  Jobs coming later.
- In raw manifests, what a pod mounts comes first (`ExternalSecret`, `ConfigMap`: negative or `0`), and what needs CRDs or
  a running app comes last (`HTTPRoute`, `ClusterSecretStore`, `ClusterIssuer`: `100`). `200` comes after
  even those: the OpenBao and Authentik routes, and the OIDC secrets of Mealie and Open WebUI, whose key is copied from
  Authentik later and must not hold back the app.
- The bands of the `app` chart are in its [Readme](helm-charts/app/Readme.md#sync-waves).

## Helm values

Two layers, both listed in `valueFiles`; the cluster's file comes last and wins:

```
gitops/helm-values/<app>.yaml               shared across all clusters
gitops/helm-values/<cluster>/<app>.yaml     overrides of one cluster
```

Our own apps have more layers, see the [Readme of the `app` chart](helm-charts/app/Readme.md).

## Adding a third-party app

One of our own apps is onboarded from the homelab-apps repository, with its skill `onboarding-to-homelab`.

- [ ] `argocd-manifests/apps/<stage>/<Name>.yaml`: copy an existing ApplicationSet and set its clusters. With a chart, the
      version is `targetRevision`; with raw manifests it is the image tag
- [ ] `helm-values/<name>.yaml`, and `helm-values/<cluster>/<name>.yaml` for overrides
- [ ] `k8s-manifests/<cluster>/<name>/` for raw manifests, if any
- [ ] Its secrets seeded in OpenBao **before** the first sync, with a section in [secrets.md](../docs/secrets.md)
- [ ] A row in the technology table of [architecture.md](../docs/architecture.md#technology-stack), if its use here has a
      reason, a limit or a trap
- [ ] On server1 and server3: the skill `network-egress`. A new namespace reaches DNS, the identity provider and the
      internet, but no other pod, its own database included, and nothing on the LAN
