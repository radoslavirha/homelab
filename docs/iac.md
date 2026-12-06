---
type: guide
description: How the Terraform stages bootstrap each cluster, in order, with the module variables they take.
tags: [iac, kubernetes, secrets, talos, openbao, argocd, longhorn]
---

# IaC Guide

Terraform manages five stages for the **server3** cluster (bootstrap, platform, vault, apps, vault-config) and two stages for **server1** and **server2**.
Shared logic lives in `iac/modules/`; cluster-specific values are inlined in `iac/clusters/<cluster>/<stage>/main.tf`.

Everything above the platform layer belongs to ArgoCD, and what ArgoCD deploys differs per cluster —
see [architecture.md](architecture.md#technology-stack) for which cluster runs what.

## Contents

- Prerequisites
- Directory structure
- Bootstrap sequence
- Module variable reference
- ArgoCD admin credential in OpenBao
- Helm values for Terraform-managed components
- Upgrading a Terraform-managed component
- Adding a new cluster
- State backend migration to MinIO
- Talos schematic IDs
- Destroying the cluster

## Prerequisites

```bash
brew install terraform
brew install kubectl
brew install siderolabs/tap/talosctl
brew install argoproj/tap/argocd
brew install openbao        # bao CLI — for OpenBao (server3 secrets backend)
brew install helm
```

## Directory structure

```
iac/
  modules/
    bootstrap/          Talos machine secrets, config generation, cluster bootstrap, kubeconfig write
      patches/
        cilium.yaml     Universal: disable Flannel + kube-proxy (required for Cilium)
        scheduling.yaml Universal: allow scheduling on control-plane (single-node clusters)
    platform/           Gateway API CRDs, Cilium, Longhorn
    vault/              OpenBao Helm install
    apps/               ArgoCD namespace + secret + Helm install + self-management Application
    vault-config/       OpenBao's own configuration via the vault provider (auth methods, policies,
                        identity groups). Today: OIDC login via Authentik, and the Kubernetes
                        auth roles provisioner Jobs and coding agents log in with
  clusters/
    helm-values/        Shared Cilium + Longhorn values (all clusters)
    server1/            bootstrap/ platform/ helm-values/
    server2/            bootstrap/ platform/ helm-values/
    server3/            bootstrap/ platform/ vault/ apps/ vault-config/ helm-values/
```

> ArgoCD manifests, Helm values, and raw K8s manifests live in `gitops/` — see [gitops/README.md](../gitops/README.md).

Each `iac/clusters/<name>/<stage>/main.tf` contains:
- `terraform {}` block with required providers + S3 backend config (commented until MinIO is live)
- Provider configuration blocks
- A single `module {}` call with cluster-specific values inline

## Bootstrap sequence

### Server3 cluster (ArgoCD is installed here)

```bash
# 1. Talos cluster + kubeconfig/talosconfig
cd iac/clusters/server3/bootstrap && terraform init && terraform apply -auto-approve

# 1.a Cilium device (update cilium helm values)
talosctl get links -n 192.168.1.20X

# 1.b Disks (update disks in terraform values)
talosctl get disks -n 192.168.1.20X

# 2. Gateway API CRDs + Cilium + Longhorn
cd iac/clusters/server3/platform && terraform init && terraform apply -auto-approve

# 3. OpenBao
cd iac/clusters/server3/vault && terraform init && terraform apply -auto-approve

# 3.a Init (run once — save the unseal keys and root token somewhere safe)
kubectl exec -n openbao openbao-0 -- bao operator init

# 3.b Unseal (repeat with 3 different unseal keys from the init output)
kubectl exec -n openbao openbao-0 -- bao operator unseal <unseal-key-1>
kubectl exec -n openbao openbao-0 -- bao operator unseal <unseal-key-2>
kubectl exec -n openbao openbao-0 -- bao operator unseal <unseal-key-3>

# 3.c Login and configure KV engine (port-forward required for local bao CLI)
kubectl port-forward -n openbao svc/openbao 8200:8200
export BAO_ADDR=http://127.0.0.1:8200
bao login <root-token>
bao secrets enable -path=secret kv-v2

# 3.d Configure Kubernetes auth (required by ESO ClusterSecretStore)
#     Continue in the same port-forward session — bao login already persisted the token.
bao auth enable -path=kubernetes-server3 kubernetes
bao write auth/kubernetes-server3/config kubernetes_host="https://kubernetes.default.svc:443"

# Policy: read-only access to all KV v2 secrets
bao policy write read-secrets - <<'EOF'
path "secret/data/*" { capabilities = ["read"] }
EOF

# Role: bind the ESO ServiceAccount to the policy
bao write auth/kubernetes-server3/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=read-secrets \
  ttl=24h

# 4. ArgoCD install
# ⚠️  All server3 KV secrets must be seeded before ArgoCD syncs.
#    Continue in the same port-forward session from step 3 (bao login token still active).

# Generate ArgoCD admin password hash (bcrypt):
htpasswd -bnBC 10 "" YOUR_PASSWORD | tr -d ':\n'   # copy the output as HASH

bao kv put secret/server3/argocd adminPasswordHash='<bcrypt-hash>'
bao kv put secret/server3/grafana \
  admin-user=admin \
  admin-password=<strong-password>
bao kv put secret/server3/external-dns api-key=<unifi-api-key>
# Authentik — identity provider. secret-key encrypts stored tokens and is a FIRST-CLASS BACKUP
# ARTEFACT: a Postgres restore without the identical key yields credentials that do not decrypt.
# Never rotate it. The three bootstrap values create `akadmin` on first startup ONLY.
bao kv put secret/server3/authentik \
  secret-key=$(openssl rand -base64 60 | tr -d '\n') \
  postgres-password=<strong-password> \
  bootstrap-password=<strong-password> \
  bootstrap-token=$(openssl rand -base64 32 | tr -d '=+/') \
  bootstrap-email=<admin-email>


# cert-manager — Cloudflare API token for ACME DNS-01 challenges on the irha.cz zone.
# Scope: Zone:DNS:Edit + Zone:Zone:Read, specific zone irha.cz. One token per cluster.
# Created by hand in the Cloudflare dashboard — see docs/secrets.md.
bao kv put secret/server3/cert-manager api-token=<cloudflare-token>

# Shared OTLP bearer token — authenticates cross-cluster OTLP from server2 → server3.
# Stored at a non-cluster path because multiple clusters (server2, server3) read the same token.
# server2 ESO policy (step 3.d) includes an explicit read grant for secret/otel-gateway/*.
bao kv put secret/otel-gateway/auth-token token=$(openssl rand -base64 32 | tr -d '=+/')

# Verify all paths exist:
bao kv list secret/server3
bao kv list secret/otel-gateway

# 3.g Optional — userpass admin login (convenience, so later sessions don't need the root token)
# Skip if you want strict root-token-only access.
bao auth enable userpass
bao policy write admin - <<'EOF'
path "*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
EOF
bao write auth/userpass/users/<username> password=<password> policies=admin
# Later: bao login -method=userpass username=<username>
# Keep this even with OIDC: Authentik's secrets come from OpenBao, so OpenBao must stay
# administrable without Authentik. OIDC login via Authentik is added later, in step 6.

# Apply ArgoCD (Terraform reads admin hash from OpenBao via vault provider):
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN=$(cat ~/.vault-token)   # written by: bao login <root-token>
cd iac/clusters/server3/apps && terraform init && terraform apply -auto-approve

# 5. Bootstrap GitOps stages (ArgoCD root Applications)
#    See gitops/README.md → "Bootstrap sequence".

# 6. OpenBao configuration — Terraform `vault-config` stage (today: OIDC login via Authentik)
#    ⚠️  Only AFTER step 5: authentik-server3 must be Healthy and its blueprint must have created
#    the openbao-server3-production provider (~15 min after sync, see docs/identity.md →
#    "Operational notes"). The OIDC client secret is GENERATED by Authentik — this step cannot
#    move earlier, and nothing that must exist before ArgoCD belongs in this stage.
#    Admin session: userpass (3.g) or root, never oidc, which is what this step creates.
export VAULT_ADDR=https://vault.server3.homelab.irha.cz
bao login -method=userpass username=<username>
export VAULT_TOKEN=$(cat ~/.vault-token)

# Provider exists? 404 until the blueprint has landed:
curl -s -o /dev/null -w '%{http_code}\n' \
  https://auth.irha.cz/application/o/openbao-server3-production/.well-known/openid-configuration

# Client secret: Authentik → Applications → Providers → openbao-server3-production → Edit
read -rs S && bao kv put secret/server3/openbao oidc-client-secret="$S"; unset S

cd iac/clusters/server3/vault-config && terraform init && terraform plan && terraform apply

# Then add yourself to openbao-server3-production-admin in Authentik and verify the login:
# docs/identity.md → "OpenBao".
```

### Server1 / Server2 cluster (managed by server3 ArgoCD)

```bash
# 1. Talos cluster + kubeconfig/talosconfig
cd iac/clusters/<cluster>/bootstrap && terraform init && terraform apply -auto-approve

# 1.a Cilium device (update cilium helm values)
talosctl get links -n 192.168.1.20X

# 1.b Disks (update disks in terraform values)
talosctl get disks -n 192.168.1.20X

# 2. Gateway API CRDs + Cilium + Longhorn
cd iac/clusters/<cluster>/platform && terraform init && terraform apply -auto-approve

# Switch kubectl context to the new cluster for all steps below:
kubectl config use-context <cluster>

# 3. Configure OpenBao — all vault work in a single session
#
#    OpenBao runs on server3 and is a REMOTE cluster from the perspective of the new cluster.
#    Perform ALL of the following sub-steps before moving to step 4, so that ESO, ExternalDNS,
#    and every datastore can pull their secrets on first sync without any follow-up vault sessions.
#
#    ── 3.a  Collect the token reviewer JWT from the NEW cluster ───────────────────────────────
#
#    ESO uses Kubernetes auth to log in to OpenBao. OpenBao needs a token reviewer JWT from the
#    new cluster's API server to validate those logins (TokenReview API). Without it, every ESO
#    login returns 403.

kubectl create serviceaccount openbao-token-reviewer -n kube-system
kubectl create clusterrolebinding openbao-token-reviewer \
  --clusterrole=system:auth-delegator \
  --serviceaccount=kube-system:openbao-token-reviewer
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: openbao-token-reviewer
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: openbao-token-reviewer
type: kubernetes.io/service-account-token
EOF
REVIEWER_JWT=$(kubectl get secret openbao-token-reviewer -n kube-system \
  -o jsonpath='{.data.token}' | base64 -d)
CLUSTER_CA=$(kubectl get configmap kube-root-ca.crt -n kube-system -o jsonpath='{.data.ca\.crt}')

#    ── 3.b  Open a single OpenBao session (server3 must be reachable) ────────────────────────
#
#    If vault.server3.homelab.irha.cz DNS is not yet resolving, use a port-forward instead:
#      kubectl port-forward -n openbao svc/openbao 8200:8200 --context server3 &
#      export BAO_ADDR=http://127.0.0.1:8200

export BAO_ADDR=https://vault.server3.homelab.irha.cz
bao login <root-token>

#    ── 3.c  Register Kubernetes auth mount for this cluster ───────────────────────────────────
#    One dedicated mount per cluster — never share mounts across clusters.

bao auth enable -path=kubernetes-<cluster> kubernetes
bao write auth/kubernetes-<cluster>/config \
  kubernetes_host="https://<controlplane-ip>:6443" \
  kubernetes_ca_cert="$CLUSTER_CA" \
  token_reviewer_jwt="$REVIEWER_JWT"

#    ── 3.d  ESO read-only policy + role ──────────────────────────────────────────────────────
#    Cross-cluster read: secret/otel-gateway/* holds the shared OTLP bearer token that
#    server2 uses to authenticate outbound OTLP to server3 — must be readable here too.

bao policy write <cluster>-external-secrets - <<'EOF'
path "secret/data/<cluster>/*"        { capabilities = ["read"] }
path "secret/metadata/<cluster>/*"    { capabilities = ["read", "list"] }
path "secret/data/otel-gateway/*"     { capabilities = ["read"] }
path "secret/metadata/otel-gateway/*" { capabilities = ["read", "list"] }
EOF

bao write auth/kubernetes-<cluster>/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=<cluster>-external-secrets \
  ttl=1h

#    ── 3.e  Provisioner write policy ──────────────────────────────────────────────────────────
#    Provisioner Jobs (PostSync hooks) write scoped app credentials back to OpenBao after calling
#    each datastore's management API. See docs/provisioning.md.
#
#    Only the POLICY is created here. There is no token to mint: the Jobs log in with Kubernetes
#    auth using their own ServiceAccount, the same way ESO does. The matching role is Terraform --
#    kubernetes_provisioner_roles in iac/clusters/server3/vault-config/main.tf, applied in the
#    vault-config stage (step 6). A cluster with no provisioner Jobs declares no role.

bao policy write <cluster>-provisioner - <<'EOF'
path "secret/data/<cluster>/*"     { capabilities = ["create", "read", "update", "patch"] }
path "secret/metadata/<cluster>/*" { capabilities = ["read", "list"] }
EOF

#    server1 only: ESO PushSecrets in the `postgres` namespace write each CloudNativePG role's
#    generated password once (docs/secrets.md § server1/postgres). A push also writes KV
#    metadata, which the policy above does not grant. Attached to the same provisioner role,
#    whose namespaces include `postgres` (kubernetes_provisioner_roles in vault-config).

bao policy write server1-postgres-push - <<'EOF'
path "secret/data/server1/postgres/*"     { capabilities = ["create", "read", "update"] }
path "secret/metadata/server1/postgres/*" { capabilities = ["create", "read", "update"] }
EOF

#    ── 3.f  Seed initial KV secrets ──────────────────────────────────────────────────────────
#    ⚠️  PREREQUISITE: all secrets below MUST exist in OpenBao before any ArgoCD stage
#    is committed for this cluster. ESO syncs immediately on first Application sync —
#    missing paths cause ExternalSecrets to fail and pods to crashloop.
#    See docs/secrets.md for full details and verification commands.
#    These secrets must exist before ESO syncs for the first time (steps 5 onwards).
#    Add all secrets for every app you plan to deploy on this cluster — and ONLY those.
#    external-dns and cert-manager are needed by every cluster. influxdb2, emqx, mongodb,
#    mealie, open-webui and the provisioner token are needed only where those workloads
#    actually run, which is server1 alone. server2 runs platform components plus Ollama,
#    and Ollama needs NO secret at all — it has no authentication, and the "API key" its
#    callers send is a placeholder their SDKs demand, not a credential.

#    ExternalDNS — UniFi API key (gateway stage):
bao kv put secret/<cluster>/external-dns api-key=<unifi-api-key>

#    cert-manager — Cloudflare API token for ACME DNS-01 (infra stage):
#      Scope: Zone:DNS:Edit + Zone:Zone:Read, specific zone irha.cz. Nothing else.
#      One token per cluster, created by hand in the Cloudflare dashboard.
#      See docs/secrets.md for the creation walkthrough and verification commands.
bao kv put secret/<cluster>/cert-manager api-token=<cloudflare-token>

#    InfluxDB2 admin credentials (iot stage; ESO syncs before pod starts):
#      admin-token: any 20+ char string — InfluxDB2 accepts arbitrary values.
#      Generate: openssl rand -base64 24 | tr -d '=+/'
#      See docs/provisioning.md for per-app token provisioning after first start.
bao kv put secret/<cluster>/influxdb2 \
  admin-password=<password> \
  admin-token=<token>

#    EMQX dashboard credentials (iot stage):
#      dashboard-username: admin username for EMQX dashboard (e.g. admin).
#      dashboard-password: strong password (20+ chars).
#      See docs/provisioning.md for per-app credential provisioning after first start.
bao kv put secret/<cluster>/emqx \
  dashboard-username=<username> \
  dashboard-password=<password>

#    MongoDB root password (databases stage; ESO syncs before pod starts):
#      root-password: strong password (20+ chars).
#      See docs/provisioning.md for per-app user provisioning after first start.
bao kv put secret/<cluster>/mongodb \
  root-password=<password>

#    Mealie's PostgreSQL password (household stage; ESO syncs before both pods start):
#      Read by BOTH the postgres StatefulSet (which sets it) and Mealie (which presents
#      it). There is deliberately no default-password key here: Mealie's first-admin
#      password is not settable by environment any more — see docs/secrets.md.
#      server1 only today.
bao kv put secret/<cluster>/mealie \
  postgres-password=$(openssl rand -base64 24)

#    Open WebUI (household stage; ESO syncs before both pods start). server1 only.
#      postgres-password: read by BOTH the postgres StatefulSet (which sets it) and
#        Open WebUI (which interpolates it into DATABASE_URL).
#      webui-secret-key: signs session JWTs, and is the default for
#        OAUTH_SESSION_TOKEN_ENCRYPTION_KEY — rotating it does not merely log everyone
#        out, it makes stored OAuth session tokens undecryptable.
#
#      HEX, not base64, and that is not a style preference: Open WebUI takes a single
#      DATABASE_URL rather than a host/user/password triple, so the password lands in the
#      userinfo field of a URL. A base64 value containing @ : / + would be parsed as URL
#      structure and the error names a host nobody configured.
bao kv put secret/<cluster>/open-webui \
  postgres-password=$(openssl rand -hex 32) \
  webui-secret-key=$(openssl rand -hex 32)

#    Open WebUI's Authentik client secret is NOT seeded here — it does not exist yet.
#      Authentik generates it when the blueprint creates the provider, so it is patched in
#      afterwards, once, by hand. `patch`, never `put`: `put` replaces the whole path and
#      would drop the two keys above.
#        bao kv patch secret/<cluster>/open-webui oauth-client-secret=<paste>
#      Same pattern as mealie's oidc-client-secret. See docs/identity.md.

#    knowledge-base-api's GitHub App credentials (apps stage; server1 production only).
#      Only that app's pod waits on it — nothing else fails without it. Both values come
#      from the App's settings page; generate a NEW private key there. `repository` is the
#      development knowledge base's owner/name, `repository-loxone` the loxone one's.
#      See docs/secrets.md.
#      Its database password is NOT seeded: ESO generates it (server1/postgres).
bao kv put secret/server1/production/knowledge-base-api-github \
  github-client-id=<client-id> \
  github-private-key=@<downloaded-key.pem> \
  repository=<owner>/<name> \
  repository-loxone=<owner>/<name>

#    Verify all secrets are present before continuing:
bao kv list secret/<cluster>

# 4. Register the cluster in server3 ArgoCD
#    Context must still be set to <cluster> (set above)
argocd cluster add <context-name> --name <cluster>
argocd cluster list   # note the SERVER URL; matches clusterServer in ApplicationSet elements

# 5. Bootstrap GitOps stages for this cluster
#    See gitops/README.md → "Bootstrap sequence".
```

## Module variable reference

### modules/bootstrap

| Variable | Type | Description |
|----------|------|-------------|
| `cluster_name` | string | Talos/Kubernetes cluster name |
| `controlplane_ips` | list(string) | Control-plane node IPs |
| `worker_ips` | list(string) | Worker node IPs (empty = single-node) |
| `cluster_vip` | string | Virtual IP for HA clusters (optional) |
| `talos_secrets_contract` | string | Version contract used to **generate machine secrets**. Frozen at the bootstrap value; never bump it to upgrade Talos. Guarded by `ignore_changes` |
| `talos_version` | string | Talos Linux version for the **installer image** (e.g. `v1.13.10`). Safe to bump; Renovate manages it |
| `kubernetes_version` | string | Kubernetes version (e.g. `1.36.4`) |
| `talos_schematic_id` | string | Image Factory schematic ID — controls system extensions |
| `install_disk_selector` | map(string) | Talos `diskSelector` for OS disk (e.g. `{ wwid = "..." }`) |
| `install_wipe` | bool | Wipe the install disk during install **and upgrade**. Default `false`; set `true` only for a deliberate clean reprovision |
| `longhorn_disks` | map(object) | Per-node dedicated Longhorn disk: `{ device, mountpoint }`. `mountpoint` defaults to `/var/lib/longhorn` — override it on a node that already stores replicas there (optional) |
| `credentials_dir` | string | Where to write kubeconfig + talosconfig (pass `"${path.root}/../credentials"`) |

Outputs: `kubeconfig_path`, `talosconfig_path`, `cluster_endpoint`, `controlplane_nodes`, `worker_nodes`

### modules/platform

| Variable | Type | Default | Description |
|----------|------|---------|-------------|
| `kubeconfig_path` | string | — | Absolute path to kubeconfig |
| `cilium_version` | string | — | Cilium chart version |
| `longhorn_version` | string | — | Longhorn chart version |
| `gateway_api_version` | string | — | Gateway API CRD tag (without `v`) |
| `cilium_values` | string | — | Cilium Helm values content (`file(...)`) |
| `longhorn_values` | string | `""` | Longhorn Helm values content (`file(...)`) |
| `enable_longhorn` | bool | `true` | Set false if using another CSI driver |

Outputs: `cilium_version`, `longhorn_version`

### modules/vault

| Variable | Type | Description |
|----------|------|-------------|
| `kubeconfig_path` | string | Absolute path to kubeconfig |
| `openbao_version` | string | OpenBao Helm chart version |
| `openbao_values` | string | OpenBao Helm values content (`file(...)`) |

Outputs: `openbao_version`

### modules/apps

| Variable | Type | Default | Description |
|----------|------|---------|-------------|
| `kubeconfig_path` | string | — | Absolute path to kubeconfig |
| `argocd_chart_version` | string | — | argo-cd chart version |
| `argocd_values` | string | — | ArgoCD Helm values content (`file(...)`) |
| `argocd_vault_secret_path` | string | `"argocd"` | OpenBao KV v2 path (mount `secret`) holding `adminPasswordHash`. Use cluster-scoped paths, e.g. `server3/argocd` |
| `argocd_self_manage_yaml` | string | `""` | ArgoCD.yaml manifest content; empty = skip |

Outputs: none

### modules/vault-config

Provider `hashicorp/vault` `5.x` and Terraform `>= 1.11`. The client secret is read with the ephemeral
`vault_kv_secret_v2` and passed as the write-only `oidc_client_secret_wo`, so it **never enters state**.

| Variable | Type | Default | Description |
|----------|------|---------|-------------|
| `oidc_mount_path` | string | `"oidc"` | Auth mount path. The UI callback embeds it: change `oidc_redirect_uris` and the blueprint with it |
| `oidc_discovery_url` | string | — | Authentik per-provider issuer, `https://auth.irha.cz/application/o/<client_id>/` |
| `oidc_client_id` | string | — | Authentik client_id; also the bound audience |
| `oidc_client_secret_path` | string | — | KV v2 path (mount `secret`) holding key `oidc-client-secret`, e.g. `server3/openbao` |
| `oidc_client_secret_version` | number | — | Version of the write-only secret. **Bump after rotating the value in KV**: it is never read back, so plan cannot see the change |
| `oidc_redirect_uris` | list(string) | — | Must match Authentik's registered URIs exactly |
| `oidc_role_name` | string | `"authentik"` | The single OIDC role; also the mount's `default_role` |
| `oidc_token_ttl` | number | `3600` | Token TTL, seconds |
| `oidc_token_max_ttl` | number | `28800` | Token max TTL, seconds |
| `oidc_groups` | map(object) | — | `roles` claim value → `{ policy_name, policy }`. One ACL policy, one external group and one group alias per entry |
| `kubernetes_provisioner_role_name` | string | `"provisioner"` | Role name created on every mount in `kubernetes_provisioner_roles` |
| `kubernetes_provisioner_roles` | map(object) | `{}` | CLI-created mount path → `{ service_account_name, namespaces, token_policies, token_ttl }`. Roles only; mounts and policies stay on the CLI |
| `kubernetes_agent_roles` | map(object) | `{}` | Role name → `{ mount, service_account_name, namespace, policy, token_ttl = 600 }`. One role and one ACL policy of the same name per entry. Unused today |

Outputs: `oidc_mount_accessor`

## ArgoCD admin credential in OpenBao

The ArgoCD admin password is stored as a pre-computed bcrypt hash in OpenBao. This avoids
plaintext in Terraform state and prevents re-hashing (new salt) on every `terraform apply`.

```bash
# 1. Generate bcrypt hash of your chosen password (htpasswd ships with macOS)
htpasswd -bnBC 10 "" YOUR_PASSWORD | tr -d ':\n'

# 2. Store in OpenBao (port-forward must be running)
export BAO_ADDR=http://127.0.0.1:8200
bao kv put secret/server3/argocd adminPasswordHash='$2a$10$...'
```

Note: bcrypt is an ArgoCD requirement — `argocd-secret` must contain a bcrypt hash.
All other app secrets in OpenBao are stored as plaintext.

## Helm values for Terraform-managed components

Cilium and Longhorn values are two-layered and only used by Terraform:
- **Shared base**: `iac/clusters/helm-values/cilium.yaml` / `longhorn.yaml` — common values across all clusters
- **Cluster overrides**: `iac/clusters/<cluster>/helm-values/cilium.yaml` / `longhorn.yaml` — cluster-specific values (merged last, wins)

ArgoCD values live in `gitops/helm-values/server3/` (server3 only):
- `gitops/helm-values/server3/argocd.yaml`

Terraform reads the ArgoCD values during initial bootstrap via a relative `file()` path. After bootstrap, ArgoCD manages its own upgrade from the same file via its self-management Application.

## Upgrading a Terraform-managed component

1. Update the version variable in `iac/clusters/<cluster>/<stage>/main.tf`
2. Review the diff between old and new upstream `values.yaml` against the local override file
3. `terraform plan` **first**. A version bump should touch only the resource you changed — if the
   plan wants to replace, recreate or taint anything else, stop and investigate. A provider-driven
   replacement of a Talos machine config or a `helm_release` is a cluster outage.
4. Apply: `cd iac/clusters/<cluster>/<stage> && terraform apply`
5. Re-run `terraform plan` afterwards; it must come back clean, or state and reality disagree.

When upgrading across all clusters, update each cluster's `main.tf` separately, in the order
**server2 → server1 → server3**, verifying between each.

server2 goes first because it is the canary: since 2026-09-13 it runs platform components only,
so a bad bump there costs nothing that matters. It used to run a full mirror of server1's IoT
estate, which is what made it a *representative* canary — it no longer is, and a platform-only
cluster cannot surface a break in EMQX, InfluxDB2, MongoDB or the custom apps. Treat a clean
server2 as evidence about the platform layer and nothing more.

server3 goes last because it runs ArgoCD and the whole observability stack — breaking it blinds
you for every other step.

### Version variables are Renovate-annotated

Each version variable carries a `# renovate:` comment directly above it so Renovate's custom manager
can find it. **A variable without its annotation is invisible**, which is indistinguishable from
being up to date. Add one whenever you add a version variable:

```hcl
# renovate: datasource=helm registryUrl=https://helm.cilium.io depName=cilium
cilium_version = "1.20.1"
```

### Terraform state can silently stop describing reality

A version variable is only a string until someone applies it, and nothing re-checks it. Found live
on 2026-09-05: `gateway_api_version` was pinned to `1.2.1` on all three clusters while every cluster
actually ran Gateway API `1.4.0`, installed underneath Terraform. Because the CRD install is a
`null_resource` keyed on the variable, a taint or a lost state file would have re-applied the old
`1.2.1` bundle over live `1.4.0` CRDs and stripped fields from Gateways and HTTPRoutes.

*(Those figures are the 2026-09-05 state, kept because the lesson is the point. Gateway API is on
**1.6.2** across the fleet as of 2026-09-13, and the pin matches. Note that 1.6.2 also installs a
`safe-upgrades` ValidatingAdmissionPolicy that refuses any Gateway API CRD apply below v1.5 — so the
re-apply-an-old-bundle failure described above is now blocked by admission as well, and a deliberate
downgrade requires deleting that policy first.)*

Treat a clean `terraform plan` as the only evidence that a pinned version is real. See
the [`upgrade-components` skill](../.apm/skills/upgrade-components/SKILL.md).

## Adding a new cluster

1. Copy `iac/clusters/server2/` as a template (bootstrap + platform only — no apps stage)
2. Update `cluster_name`, `controlplane_ips`, `install_disk_selector`, `talos_schematic_id`
3. Update `devices:` in `helm-values/cilium.yaml` to the correct network interface
4. Bootstrap: run `terraform apply -auto-approve` for bootstrap and platform stages
5. Register the cluster kubeconfig in server3 ArgoCD (`argocd cluster add`)
6. Bootstrap GitOps stages — see [gitops/README.md](../gitops/README.md) → "Bootstrap sequence"

## State backend migration to MinIO

**MinIO is not deployed** — there is no manifest and no ArgoCD Application for it, so nothing below has been
performed and all clusters still keep Terraform state as local files. The plan, once MinIO exists on the
server3 cluster: the server3 cluster's own state starts local and is migrated after MinIO is live.

### Server3 cluster migration (one-time, after MinIO is running)

```bash
# 1. Uncomment the backend "s3" {} block in each server3 stage main.tf
# 2. For each stage:
cd iac/clusters/server3/bootstrap
terraform init -migrate-state
# Accept the confirmation prompt — state is copied to MinIO

cd iac/clusters/server3/platform
terraform init -migrate-state

cd iac/clusters/server3/vault
terraform init -migrate-state

cd iac/clusters/server3/apps
terraform init -migrate-state

cd iac/clusters/server3/vault-config
terraform init -migrate-state
```

### New clusters (server1, future)

Uncomment the `backend "s3" {}` block before the first `terraform init`. No migration needed.

### S3 backend values to fill in

```hcl
backend "s3" {
  bucket                      = "terraform-state"
  key                         = "clusters/<cluster>/<stage>/terraform.tfstate"
  endpoint                    = "https://minio.server3.homelab.irha.cz"          # update to your MinIO URL
  region                      = "us-east-1"                        # MinIO ignores this
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
  force_path_style            = true
}
```

Credentials are read from `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` environment variables or `~/.aws/credentials`.

## Talos schematic IDs

Each cluster may have a different schematic (different hardware extensions). Generate at https://factory.talos.dev.

Current base extensions (required for Longhorn iSCSI + disk utilities):
- `siderolabs/iscsi-tools`
- `siderolabs/util-linux-tools`

## Destroying the cluster

> ⚠️ Reset the node **before** destroying Terraform state — you need credentials to reach it.

```bash
# 1. Destroy apps and platform Helm releases
cd iac/clusters/<cluster>/apps     && terraform destroy -auto-approve
cd iac/clusters/<cluster>/platform && terraform destroy -auto-approve

# 2. Reset Talos while bootstrap credentials are still valid.
#    Wipes only STATE (config) + EPHEMERAL (k8s data). The Talos OS remains on
#    the NVMe (A/B partitions untouched) — node reboots into maintenance mode,
#    no USB/ISO needed.
export TALOSCONFIG=$(pwd)/credentials/talosconfig
talosctl reset \
  --system-labels-to-wipe STATE \
  --system-labels-to-wipe EPHEMERAL \
  --graceful=false \
  --reboot

# 3. Destroy bootstrap state (removes local credentials/ files too)
cd iac/clusters/<cluster>/bootstrap && terraform destroy -auto-approve
```