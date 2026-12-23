---
type: repository
description: Personal Kubernetes homelab of three Talos Linux clusters, provisioned with Terraform and run by ArgoCD from git.
tags: [kubernetes, iac, gitops, talos, argocd]
---

# homelab

Personal Kubernetes homelab — three Talos Linux clusters managed as Infrastructure as Code.

## Clusters

| Cluster | Role | Machine |
|---------|------|----------|
| `server1` | Production workloads and every datastore | 32 GB RAM / 6 cores / 500 GB SSD |
| `server2` | LLM engine (Ollama, CPU-only); canary for upgrades | 32 GB RAM / 8 cores / 500 GB SSD |
| `server3` | Platform services: OpenBao, ArgoCD, Authentik, observability | 16 GB RAM / 4 cores / 500 GB SSD |

## Where to read on

| For | Go to |
|-----|-------|
| Building the clusters from zero, or adding one | [docs/quickstart.md](docs/quickstart.md), the runbook |
| What must be in OpenBao, and the commands that seed it | [docs/secrets.md](docs/secrets.md) |
| Why it is built this way; hostnames and TLS | [docs/architecture.md](docs/architecture.md) |
| Terraform (`iac/`): traps, upgrades, destroying a cluster | [docs/iac.md](docs/iac.md) |
| ArgoCD (`gitops/`): sync waves, Helm values, adding an app | [gitops/README.md](gitops/README.md) |
| Logins, roles and token claims in Authentik | [docs/identity.md](docs/identity.md) |
| Metrics, logs, traces and alerts | [docs/observability.md](docs/observability.md) |
| Credentials that Jobs create for the apps | [docs/provisioning.md](docs/provisioning.md) |
| What app pods may reach | [docs/network-egress.md](docs/network-egress.md) |
| Publishing a service to the internet | [docs/public-exposure.md](docs/public-exposure.md) |
| MQTT, devices and their data | [docs/iot-overview.md](docs/iot-overview.md) |
| Working here with an AI agent | [AGENTS.md](AGENTS.md) |

## Dependency updates

Renovate (Mend GitHub App) watches every pinned chart, provider, image and CLI version and lists
what has moved on a **Dependency Dashboard** issue. It opens no pull request until an update is
approved there, and never automerges.

A merged change under `gitops/` is deployed by ArgoCD's automatic sync, which can take up to about 10 minutes. A change
under `iac/` needs `terraform apply`. An upgrade is more than the merge: start it in Claude Code with
`/upgrade-components` ([skill](.apm/skills/upgrade-components/SKILL.md)).
