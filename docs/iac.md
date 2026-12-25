---
type: guide
description: Reasons, traps, upgrades and teardown of the Terraform side of the clusters; the build steps are in quickstart.md.
tags: [iac, kubernetes, secrets, talos, openbao, argocd, longhorn]
---

# IaC Guide

Terraform builds each cluster up to the point where ArgoCD takes over: `bootstrap` and `platform` on every cluster, and
on server3 also `vault`, `apps` and `vault-config`. Shared logic is in `iac/modules/`, the values of a cluster are in
`iac/clusters/<cluster>/<stage>/main.tf`. What a module takes is described in its `variables.tf`.

- The steps that build a cluster, or add one: [quickstart.md](quickstart.md)
- Why these components are not ArgoCD's: [architecture.md](architecture.md#multi-cluster-design-decisions)

## State

State is a local file per stage, ignored by git, so it exists only in the main checkout. Never apply from a worktree: it
has no state and would plan everything as new.

A remote backend is still wanted and nothing is built for it: the commented `backend "s3"` blocks show its shape, and
MinIO, which they name, was never deployed.

## Provider lock files

The `.terraform.lock.hcl` of every stage is committed: it names the exact provider versions and their hashes, so another
machine gets the providers that were checked here. It holds the hashes for macOS on ARM and Linux on x86. A plain `init` adds
only those of the machine it runs on, so the next `init` on the other platform would change the committed file. After a
provider bump, in every stage that uses the provider:

```bash
terraform init -backend=false -input=false -upgrade
terraform providers lock -platform=darwin_arm64 -platform=linux_amd64
```

`-upgrade` raises every provider of the stage as far as its constraint allows, so read the diff of the lock file.

## Variables with a trap

- **`talos_secrets_contract` is never bumped.** It is the version contract the machine secrets were generated with, frozen
  at the value of the first bootstrap. To upgrade Talos, change `talos_version`.
- **`install_wipe` wipes the install disk on install *and on upgrade*.** It is `false`; set it to `true` only for a
  deliberate clean reprovision. On a node whose Longhorn data is on the OS disk it deletes that data.
- **`oidc_client_secret_version` is bumped after rotating the OpenBao client secret in KV.** The value is write-only and
  never read back, so a plan cannot see the change.
- The client secret itself **never enters the state**: it is read with an ephemeral resource and passed as a write-only
  argument.

## ArgoCD admin credential in OpenBao

The ArgoCD admin password is stored as a pre-computed bcrypt hash in OpenBao. This avoids plaintext in Terraform state
and prevents re-hashing (new salt) on every `terraform apply`. Bcrypt is an ArgoCD requirement: `argocd-secret` must
contain a bcrypt hash. The commands are in [secrets.md](secrets.md#server3argocd).

## Helm values for Terraform-managed components

Cilium and Longhorn values have two layers and only Terraform reads them:

- **Shared base:** `iac/clusters/helm-values/`, for all clusters
- **Cluster overrides:** `iac/clusters/<cluster>/helm-values/`, merged last, wins

ArgoCD's values are in `gitops/helm-values/server3/argocd.yaml`. Terraform reads that file for the first install;
afterwards ArgoCD upgrades itself from the same file through its self-management Application.

## Upgrading a Terraform-managed component

The user starts an upgrade with `/upgrade-components`; the
[skill](../.apm/skills/upgrade-components/SKILL.md) holds the procedure. What it rests on:

- **`terraform plan` first.** A version bump should touch only the resource you changed. If the plan wants to replace,
  recreate or taint anything else, stop and investigate: a provider-driven replacement of a Talos machine config or a
  `helm_release` is a cluster outage. After the apply the plan must come back clean, or state and reality disagree.
- **server2 → server1 → server3**, verifying between each. server2 goes first because it is the canary: it runs platform
  components and Ollama, so a bad bump there costs little. For the same reason it cannot surface a break in EMQX,
  InfluxDB2, MongoDB or the custom apps: treat a clean server2 as evidence about the platform layer and nothing more.
  server3 goes last because it runs ArgoCD and the whole observability stack: breaking it blinds you for every other step.

### Version variables are Renovate-annotated

Each version variable carries a `# renovate:` comment directly above it so Renovate's custom manager can find it. **A
variable without its annotation is invisible**, which is indistinguishable from being up to date. Add one whenever you
add a version variable; copy the form from `iac/clusters/server3/platform/main.tf`.

### Terraform state can silently stop describing reality

A version variable is only a string until someone applies it, and nothing re-checks it. It has happened: the pinned
Gateway API version was older than the CRDs on all three clusters, which had been installed underneath Terraform. The CRD
install is a `null_resource` keyed on the variable, so a taint or a lost state file would have applied the old bundle over
the live CRDs and stripped fields from Gateways and HTTPRoutes.

Treat a clean `terraform plan` as necessary, not as proof: compare the pinned version with what the cluster runs. The
Gateway API bundle now also installs a `safe-upgrades` ValidatingAdmissionPolicy that refuses to apply CRDs that are too
old; a deliberate downgrade requires deleting that policy first.

## Talos schematic IDs

`talos_schematic_id` selects the system extensions baked into the Talos image. A cluster with other hardware may need its
own; generate it at https://factory.talos.dev. These extensions are always needed, for Longhorn's iSCSI and its disk
utilities:

- `siderolabs/iscsi-tools`
- `siderolabs/util-linux-tools`

## Destroying a cluster

This deletes data that exists nowhere else. Dump what must survive first:
[architecture.md](architecture.md#why-longhorn-on-the-server3-cluster).

> ⚠️ Reset the node **before** destroying the bootstrap state — you need its credentials to reach the node.

```bash
C="$PWD/iac/clusters/<cluster>"

# 1. Helm releases. The apps stage exists on server3 only.
(cd "$C/apps"     && terraform destroy)
(cd "$C/platform" && terraform destroy)

# 2. Reset Talos while its credentials are still valid. Wipes only STATE (config) and EPHEMERAL
#    (Kubernetes data). Talos itself stays on the disk and boots into maintenance mode, no USB/ISO needed.
talosctl --talosconfig "$C/credentials/talosconfig" reset \
  --system-labels-to-wipe STATE \
  --system-labels-to-wipe EPHEMERAL \
  --graceful=false \
  --reboot

# 3. Bootstrap state; removes the local credentials too
(cd "$C/bootstrap" && terraform destroy)
```
