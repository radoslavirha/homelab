---
type: agent-guide
description: Rules, commands, checks, cluster access and task index for agents working in the homelab repository.
tags: [agent-guidance, gitops, iac, kubernetes, argocd]
---

# Agent Guidelines — homelab

Kubernetes homelab: three Talos Linux clusters, provisioned with Terraform (`iac/`) and run by ArgoCD
from git (`gitops/`). Cluster overview: [README.md](README.md). Decisions and their reasons:
[docs/architecture.md](docs/architecture.md).

## Agentic tooling

`.apm/` is the source of all skills (`skills/<name>/SKILL.md`) and path-scoped rules
(`instructions/<name>.instructions.md`, loaded when a file matching `applyTo` is read). `apm install`
deploys them to `.claude/`; running it is the operator's call, and until then an edit is not live. Never
edit the deployed copies: the next install overwrites them. Do not modify `apm.yml`. `apm audit` reports drift.

## Clusters

| Cluster | Runs |
|---------|------|
| server1 | Every datastore (InfluxDB2, EMQX, MongoDB, the shared CloudNativePG Postgres). Every IoT custom app, in `production` and `sandbox` namespaces under a default-deny NetworkPolicy; knowledge-base-api in `production` only. Mealie, Open WebUI, Home Assistant |
| server2 | Ollama — the LLM engine since 2026-09-20. No datastores, no custom apps |
| server3 | ArgoCD (manages all three clusters), OpenBao, Authentik, the LGTM stack (Prometheus, Grafana, Loki, Tempo), homelab-dashboard-ui |

## Operating rules

1. **Change the clusters through git, not through commands.** ArgoCD syncs every app with `selfHeal`
   and `prune`, so an imperative change is reverted within minutes. Edit the manifest, commit, sync. An
   agent that fixes something with `kubectl` has not fixed it. The one exception is the
   `network-policies-*` Applications, manual-sync on purpose — see the `network-egress` skill.
2. **Reading is unrestricted.** `kubectl get/describe/logs`, the Application CRs, and Prometheus,
   Loki or Tempo through the Grafana MCP.
3. **Restarts and a single sync are routine.** `kubectl rollout restart`, `delete pod`, one ArgoCD sync:
   a controller recreates the pod and ArgoCD converges on committed state. **Sync once, then wait.**
   Re-triggering tears down in-flight PostSync provisioner Jobs and can wedge the Application.
4. **Anything holding data: ask first, every time.** PersistentVolumeClaims, PersistentVolumes,
   Longhorn volumes, namespaces, StatefulSets and CRDs are not covered by "git will put it back".
   Prometheus, Loki, Tempo, MongoDB and InfluxDB2 data lives in Longhorn and exists nowhere else.
5. **A denial is a decision.** Permission enforcement lives in the Claude Code harness, configured
   locally by the operator. Do not route around a denial, and never edit the permission configuration.
6. **Green does not mean working.** `Synced`/`Healthy` with Running pods proves the manifests applied,
   not that telemetry, traffic or data flows. Two k8s-monitoring bugs once sat green for hours while
   collecting nothing. Verify by querying the data — `count by (cluster) (kube_pod_status_phase)`, the
   Loki label `k8s_cluster_name` — or run the `probe-traffic` skill.
7. **`Synced` does not say which commit.** ArgoCD deploys a push by itself, a values-only change
   included: wait for it, up to about 10 minutes. Only when it must be faster: one hard refresh, then one
   sync, never within about 3 minutes of the push: such a sync was reverted to the previous commit twice.
   What was deployed is in `status.operationState.syncResult.revisions` (`revision` for a single-source
   app); it keeps an older commit when later ones do not change the app. `status.sync.revisions` can lag
   right after a manual sync. A change that reaches only a PostSync hook Job never shows `OutOfSync`: sync it.
8. **One hard refresh is not contained.** It invalidates the repo cache for the whole `repoURL`, so
   every app tracking `HEAD` with unsynced commits behind it reconciles at once — on 2026-09-06 a
   refresh meant for one app synced nine. Before refreshing, `git log` from the revision the apps report.

## Commands

**Run freely** (read-only):

```bash
terraform plan | validate | output
kubectl get | describe | logs
talosctl health | logs <service> | get disks
kubectl --context admin@server3 -n argocd get applications   # ArgoCD state lives in the Application CRs
git status | diff | log
```

**Intended writes** — no need to ask:

```bash
terraform apply -auto-approve                 # version bumps and config changes
kubectl --context admin@<cluster> -n <ns> rollout restart deploy/<name>
kubectl --context admin@server3 -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
kubectl --context admin@server3 -n argocd patch application <name> --type merge \
  -p '{"operation":{"sync":{"revision":"HEAD"}}}'            # sync — once (single-source app)
kubectl --context admin@server3 -n argocd patch application <name> --type merge \
  -p '{"operation": null}'                                      # clear a stuck sync
```

A **multi-source** app (every custom app, most Helm apps) needs `"revisions":["<sha>","<sha>",…]`, one
per source, instead of `"revision":"HEAD"`. With the singular form only the first attempt runs at HEAD;
the retries ArgoCD adds to a patched sync (5) fall back to the last-synced commits and can "succeed" at
the old revision.
Measured 2026-10-18 — see docs/observability.md § What the fire test showed.

**Ask before running** (destructive or irreversible):

```bash
terraform destroy
talosctl upgrade | reset | wipe disk
kubectl delete <resource>
rm -rf, or any deletion of credentials
```

## Checks

| For | Command |
|-----|---------|
| Docs | `bash scripts/check-docs.sh` |
| One chart | `helm lint gitops/helm-charts/app --values gitops/helm-charts/app/ci/lint-values.yaml` and `helm unittest gitops/helm-charts/app`; one test file: add `-f tests/migration_test.yaml`. CI's versions are in [helm-chart-ci.yaml](.github/workflows/helm-chart-ci.yaml) |
| Terraform, without applying or reading state | in the folder of the stage: `terraform init -backend=false -input=false`, then `terraform validate` |

## Access

Name the cluster in every command: `kubectl --context admin@<cluster>`. **Never switch the current context**
(`kubectl config use-context`, `ctx`): all sessions and the user's terminal share it.

`KUBECONFIG` already holds the three clusters with absolute paths, so this works in a worktree too. Do not
export a relative one: the bootstrap stage writes `iac/clusters/<cluster>/credentials/`, which git ignores,
so the files exist in the main checkout only. For `talosctl` on server3 pass
`--talosconfig <main checkout>/iac/clusters/server3/credentials/talosconfig`.

ArgoCD runs on server3. Drive it with `kubectl` against the Application CRs, or with the ArgoCD MCP tools.
The local `argocd` CLI is logged in to a retired hostname and fails; `argocd --core` fails from outside the
cluster. If the CLI is ever needed, log it in to `argocd.server3.homelab.irha.cz` first.

## Backups

**Nothing backs this up.** Longhorn has no backups: `backupTarget` is `""`, there are no RecurringJobs or Snapshots, and no CSI snapshotter, so
there is no volume-level restore. Longhorn and Kubernetes have no downgrade path.

**Take a dump by hand before anything that cannot be rolled back**, of whatever the change can touch:
`talosctl etcd snapshot` per cluster, `pg_dump` (Authentik, Mealie, Open WebUI), `mongodump`,
`influx backup`, a backup from Home Assistant's UI (download it: it is written to the same volume), `bao operator raft snapshot` (needs OpenBao unsealed, so before, not after).

- MinIO was dropped as a backup destination; do not re-propose it.
- Prometheus, Loki, Tempo, Grafana and EMQX need no dump: reconstructible telemetry, provisioned from
  git, and broker runtime state. Per-cluster table: [docs/architecture.md](docs/architecture.md).

## Task index

| Task | Go to |
|------|-------|
| Change what app pods may reach; a call times out in-cluster but works locally | skill `network-egress` |
| Prove that traffic, telemetry or reachability actually works | skill `probe-traffic` |
| Bump a chart, image, Terraform component or Talos; act on a Renovate PR | the user starts it with `/upgrade-components`. Propose that; never upgrade by hand |
| Add, change or remove an Authentik application, role, client, device or proxy | skill `authentik-blueprints` |
| Why something is the way it is: past decisions, specs, design history, cross-repo contracts | skill `knowledge-base` (private knowledge base). Check it before changing anything non-obvious or re-proposing a design |
| Add a third-party app | [gitops/README.md](gitops/README.md) |
| Build a cluster from zero, or add one | [docs/quickstart.md](docs/quickstart.md) |
| Onboard an app from `radoslavirha/homelab-apps` | the `onboarding-to-homelab` skill **in the homelab-apps repo**; it opens the PR here. Seed the OpenBao secrets listed in its TODO before the first sync |
| Secrets inventory and seeding | [docs/secrets.md](docs/secrets.md) |
| Terraform: traps, upgrades, destroying a cluster | [docs/iac.md](docs/iac.md) |
| Identity model, token claims, Headlamp OIDC | [docs/identity.md](docs/identity.md) |
| Log in to Authentik as an E2E test user, UI or API | [docs/identity.md](docs/identity.md) § The E2E test user. Never ask the operator for its credentials |
| Observability stack, Grafana break-glass | [docs/observability.md](docs/observability.md) |

Path-scoped rules load on their own when you read docs or files under `iac/`, `gitops/argocd-manifests/`,
`gitops/k8s-manifests/`, `gitops/helm-values/`, `gitops/helm-charts/app/` or
`gitops/helm-charts/authentik-blueprints/`. They carry the gotchas for those files.

## Terminology

Two words are overloaded here. Qualify them every time.

| Say | Means | Lives in |
|-----|-------|----------|
| Terraform stage | a root module per cluster: `bootstrap`, `platform`, `vault`, `apps`, `vault-config` | `iac/clusters/<cluster>/<stage>/` |
| ArgoCD stage | an App-of-Apps: `infra`, `gateway`, `observability`, `iot`, `databases`, `dashboards`, `apps`, `household`, `network-policies`, plus server3-only `dashboards`, `identity`, `observability` | `gitops/argocd-manifests/apps/<stage>/`, `.../server3/apps/<stage>/` |
| environment | `production` or `sandbox`, the custom-app namespaces on server1 | `values-<env>.yaml`, `network-policies/<env>/` |

`apps` is all three at once: the Terraform `apps` stage installs ArgoCD on server3, the ArgoCD `apps`
stage holds the custom apps on server1, and `homelab-apps` is the repo those apps come from.
