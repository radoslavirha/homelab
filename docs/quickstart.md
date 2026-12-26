---
type: guide
description: The one runbook for provisioning the homelab clusters from zero and for adding a cluster, every command in order.
tags: [iac, kubernetes, secrets, gitops, talos, openbao, argocd, authentik]
---

# Quick Start

All commands to provision the homelab from zero, and to add a cluster to it. Fill in values marked `<like-this>`.
Run them from the root of the main checkout: the credentials and the Terraform state are written there and are not in
git.

What the secrets contain and the commands that seed them are in [secrets.md](secrets.md). Reasons, traps and upgrades of
the Terraform side are in [iac.md](iac.md).

## Before you start

```bash
brew install terraform kubectl helm siderolabs/tap/talosctl argocd openbao jq
```

Each `bootstrap` stage writes a kubeconfig with one context, `admin@<cluster>`. Merge the three once per shell and name
the cluster in every command:

```bash
C="$PWD/iac/clusters"
export KUBECONFIG="$C/server1/credentials/kubeconfig:$C/server2/credentials/kubeconfig:$C/server3/credentials/kubeconfig"
```

## Server3

Server3 hosts OpenBao, ArgoCD, Authentik and the observability stack. Provision it first.

### Step 1 — Talos cluster

Boot the node from the Talos image of its schematic ([iac.md](iac.md#talos-schematic-ids)), then look up its disks:

```bash
talosctl get disks -n <server3-ip> --insecure
```

In `iac/clusters/server3/bootstrap/main.tf` set `install_disk_selector` (the OS disk) and `longhorn_disks` (the data
disk). Then:

```bash
(cd iac/clusters/server3/bootstrap && terraform init && terraform apply -auto-approve)

# The name of the network interface:
talosctl --talosconfig "$C/server3/credentials/talosconfig" get links -n <server3-ip>
```

Put that name into `devices:` in `iac/clusters/server3/helm-values/cilium.yaml`.

### Step 2 — Platform (Cilium + Longhorn + Gateway API)

```bash
(cd iac/clusters/server3/platform && terraform init && terraform apply -auto-approve)
```

### Step 3 — OpenBao

```bash
(cd iac/clusters/server3/vault && terraform init && terraform apply -auto-approve)

# Init, once. Save all 5 unseal keys and the root token: they cannot be recovered.
kubectl --context admin@server3 exec -n openbao openbao-0 -- bao operator init

# Unseal, with 3 different keys from the init output:
kubectl --context admin@server3 exec -n openbao openbao-0 -- bao operator unseal <key-1>
kubectl --context admin@server3 exec -n openbao openbao-0 -- bao operator unseal <key-2>
kubectl --context admin@server3 exec -n openbao openbao-0 -- bao operator unseal <key-3>

# Connect. The port-forward stays open through step 6.
kubectl --context admin@server3 port-forward -n openbao svc/openbao 8200:8200 &
export BAO_ADDR=http://127.0.0.1:8200
bao login <root-token>

bao secrets enable -path=secret kv-v2

# Kubernetes auth and the read-only role that ESO logs in with:
bao auth enable -path=kubernetes-server3 kubernetes
bao write auth/kubernetes-server3/config \
  kubernetes_host="https://kubernetes.default.svc:443"

bao policy write read-secrets - <<'POLICY'
path "secret/data/*" { capabilities = ["read"] }
POLICY

bao write auth/kubernetes-server3/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=read-secrets \
  ttl=24h

# Admin login, so that later sessions do not need the root token:
bao auth enable userpass
bao policy write admin - <<'POLICY'
path "*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
POLICY
bao write auth/userpass/users/<username> password=<password> policies=admin
```

Keep the userpass login even with OIDC (step 7): Authentik's secrets come from OpenBao, so OpenBao must stay
administrable without Authentik.

### Step 4 — Seed the server3 secrets

In the same session. These paths must exist before ArgoCD syncs; the commands are in [secrets.md](secrets.md):

- `secret/server3/argocd`
- `secret/server3/cert-manager`
- `secret/server3/external-dns`
- `secret/server3/cloudflared`
- `secret/server3/authentik`
- `secret/server3/grafana`, with `alert-webhook-url`
- `secret/server3/homelab-dashboard-ui-unifi`
- `secret/otel-gateway/auth-token`, once for all clusters
- `secret/server3/grafana-image-renderer`, optional

```bash
bao kv list secret/server3
bao kv list secret/otel-gateway
```

### Step 5 — ArgoCD

Terraform reads the hash of the admin password from OpenBao, so the port-forward from step 3 must still be running.

```bash
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN=$(cat ~/.vault-token)   # written by `bao login`

(cd iac/clusters/server3/apps && terraform init && terraform apply -auto-approve)
```

### Step 6 — GitOps

Two applies by hand. `Bootstrap.yaml` finds every Root App and starts them in sync waves; which wave holds what, and
why, is in [gitops/README.md](../gitops/README.md#sync-waves).

```bash
# 1. ArgoCD manages itself
kubectl --context admin@server3 apply -f gitops/argocd-manifests/ArgoCD.yaml

# 2. Everything else
kubectl --context admin@server3 apply -f gitops/argocd-manifests/Bootstrap.yaml

# Watch progress:
kubectl --context admin@server3 get applications -n argocd -w
```

**On a build from zero** the waves stop in three places. Read from the manifests and ArgoCD's health checks, never tried:

- **Wave 1 needs server1 and server2 registered.** An ApplicationSet that names a cluster ArgoCD does not know is
  Degraded, and the next wave does not start. Run steps 1–5 of [both clusters](#server1-server2-or-a-new-cluster) before
  `Bootstrap.yaml`. The hostnames of server3 do not work yet, so go through port-forwards: for OpenBao the one from
  step 3, with `BAO_ADDR=http://127.0.0.1:8200`; for ArgoCD these flags on each `argocd` command, without a hostname:

  ```bash
  argocd login --username admin \
    --port-forward --port-forward-namespace argocd --kube-context admin@server3 --plaintext
  ```

- **Wave 2 needs `secret/server3/authentik-outpost`.** The outpost is part of Traefik's Application and its
  `ExternalSecret` comes first, so without it Traefik is not applied, and the OpenBao route of the same wave needs
  Traefik. Authentik creates the token, but starts in wave 3. Start it by hand, then seed the token of every cluster
  ([secrets.md](secrets.md)):

  ```bash
  kubectl --context admin@server3 apply -f gitops/argocd-manifests/roots/server3/RootIdentity.yaml
  # The UI, until auth.irha.cz works: http://127.0.0.1:9000
  kubectl --context admin@server3 port-forward -n authentik svc/authentik-server 9000:80
  ```

- **Wave 3 needs step 7.** Grafana mounts the InfluxDB token that a Job on server1 writes to OpenBao, and the role of that
  Job comes from step 7. Waves 4 and 5 come after Grafana is Healthy.

A sync that misses something fails, and after 5 retries, about 5 minutes, ArgoCD does not try the same commit again. So
after seeding the outpost tokens, and again after step 7, sync each failed Application once, `bootstrap` last:

```bash
kubectl --context admin@server3 get applications -n argocd -o json \
  | jq -r '.items[] | select(.status.operationState.phase | IN("Failed", "Error")) | .metadata.name'
argocd app sync <name>   # with the port-forward flags above, until argocd.server3.homelab.irha.cz works
```

The `network-policies-*` Applications never sync by themselves, so a new cluster has no isolation until you sync
each of them once, after the apps run ([network-egress.md](network-egress.md)).

### Step 7 — OpenBao configuration (after Authentik is up)

The `vault-config` stage adds the OIDC login through Authentik and the roles of the provisioner Jobs. **It cannot run
earlier**: Authentik generates the client secret, so `authentik-server3` must be Healthy and its blueprint must have
created the provider `openbao-server3-production`.

```bash
# Provider exists? 404 until the blueprint has landed:
curl -s -o /dev/null -w '%{http_code}\n' \
  https://auth.irha.cz/application/o/openbao-server3-production/.well-known/openid-configuration

# Admin session: userpass or root, never oidc, which this step creates
export BAO_ADDR=https://vault.server3.homelab.irha.cz VAULT_ADDR=https://vault.server3.homelab.irha.cz
bao login -method=userpass username=<username>
export VAULT_TOKEN=$(cat ~/.vault-token)
```

Seed what exists only now, with the commands in [secrets.md](secrets.md): `secret/server3/openbao`, and
`secret/server3/authentik-outpost` if step 6 did not. Then:

```bash
(cd iac/clusters/server3/vault-config && terraform init && terraform plan && terraform apply)
```

The stage also creates the role of server1's provisioner Jobs, on the mount `kubernetes-server1`. Until step 3 of server1
has created that mount, the apply ends in an error on this role.

Add yourself to `openbao-server3-production-admin` in Authentik and log in on
`https://vault.server3.homelab.irha.cz/ui/` with the method **OIDC**. More: [identity.md](identity.md#openbao).

---

## Server1, server2 or a new cluster

Run all steps for each cluster. Server3 must be fully operational first, except on a build from zero: there step 6 of
server3 says when.

### A new cluster only — its files

Copy server2's files, which are those of a cluster with the platform and no datastore, and change every value that names
server2 or its address:

- `iac/clusters/server2/` (stages `bootstrap` and `platform`, `helm-values/`): `cluster_name`, `controlplane_ips`,
  `install_disk_selector`, `longhorn_disks`, `talos_schematic_id`, `apiserver_oidc`, and `devices:` in
  `helm-values/cilium.yaml`. Leave out `credentials/`, the state files and `.terraform/`.
- `gitops/helm-values/server2/` and `gitops/k8s-manifests/server2/`, without `ollama/`.
- The Authentik entries of the UIs, per cluster: skill `authentik-blueprints`.

### Step 1 — Talos cluster

As on server3, with `<cluster>`:

```bash
talosctl get disks -n <cluster-ip> --insecure
# → install_disk_selector and longhorn_disks in iac/clusters/<cluster>/bootstrap/main.tf

(cd iac/clusters/<cluster>/bootstrap && terraform init && terraform apply -auto-approve)

talosctl --talosconfig "$C/<cluster>/credentials/talosconfig" get links -n <cluster-ip>
# → devices: in iac/clusters/<cluster>/helm-values/cilium.yaml
```

### Step 2 — Platform

```bash
(cd iac/clusters/<cluster>/platform && terraform init && terraform apply -auto-approve)
```

### Step 3 — Configure OpenBao

Steps 3 and 4 are one session, and both come before the cluster is added to any ApplicationSet: ESO reads the secrets on
its first sync.

OpenBao checks each login from the new cluster with that cluster's API server (TokenReview), and needs a token of its own
for that. Without it every ESO login ends in `403`.

```bash
kubectl --context admin@<cluster> create serviceaccount openbao-token-reviewer -n kube-system
kubectl --context admin@<cluster> create clusterrolebinding openbao-token-reviewer \
  --clusterrole=system:auth-delegator \
  --serviceaccount=kube-system:openbao-token-reviewer
kubectl --context admin@<cluster> apply -f - <<'MANIFEST'
apiVersion: v1
kind: Secret
metadata:
  name: openbao-token-reviewer
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: openbao-token-reviewer
type: kubernetes.io/service-account-token
MANIFEST

REVIEWER_JWT=$(kubectl --context admin@<cluster> get secret openbao-token-reviewer -n kube-system \
  -o jsonpath='{.data.token}' | base64 -d)
CLUSTER_CA=$(kubectl --context admin@<cluster> get configmap kube-root-ca.crt -n kube-system \
  -o jsonpath='{.data.ca\.crt}')

export BAO_ADDR=https://vault.server3.homelab.irha.cz
bao login -method=userpass username=<username>

# One mount per cluster, never shared:
bao auth enable -path=kubernetes-<cluster> kubernetes
bao write auth/kubernetes-<cluster>/config \
  kubernetes_host="https://<controlplane-ip>:6443" \
  kubernetes_ca_cert="$CLUSTER_CA" \
  token_reviewer_jwt="$REVIEWER_JWT"

# ESO, read-only. otel-gateway holds the OTLP token that every cluster shares:
bao policy write <cluster>-external-secrets - <<'POLICY'
path "secret/data/<cluster>/*"        { capabilities = ["read"] }
path "secret/metadata/<cluster>/*"    { capabilities = ["read", "list"] }
path "secret/data/otel-gateway/*"     { capabilities = ["read"] }
path "secret/metadata/otel-gateway/*" { capabilities = ["read", "list"] }
POLICY
bao write auth/kubernetes-<cluster>/role/external-secrets \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=<cluster>-external-secrets \
  ttl=1h
```

**Only on a cluster with datastores, today server1.** Provisioner Jobs write the credentials they create back to OpenBao.
`read`, `patch` and the metadata `list` let a Job see whether a credential exists before it creates or rotates one:

```bash
bao policy write <cluster>-provisioner - <<'POLICY'
path "secret/data/<cluster>/*"     { capabilities = ["create", "read", "update", "patch"] }
path "secret/metadata/<cluster>/*" { capabilities = ["read", "list"] }
POLICY

# ESO PushSecrets write each PostgreSQL role's generated password once. A push also writes
# KV metadata, which the policy above does not grant:
bao policy write server1-postgres-push - <<'POLICY'
path "secret/data/server1/postgres/*"     { capabilities = ["create", "read", "update"] }
path "secret/metadata/server1/postgres/*" { capabilities = ["create", "read", "update"] }
POLICY
```

There is no provisioner token to mint: the Jobs log in with Kubernetes auth, like ESO. Their role is Terraform,
`kubernetes_provisioner_roles` in `iac/clusters/server3/vault-config/main.tf`. It sits on the mount created above, so
apply that stage again now, as in step 7 of server3. On a build from zero step 7 is still to come and does it. A cluster
without provisioner Jobs needs no role.

### Step 4 — Seed the cluster's secrets

Only the paths whose workload runs on this cluster; the commands are in [secrets.md](secrets.md).

Every cluster:

- `secret/<cluster>/cert-manager`
- `secret/<cluster>/external-dns`
- `secret/<cluster>/authentik-outpost`, once Authentik is up: it creates the token

server1 only:

- `secret/server1/cloudflared`
- `secret/server1/influxdb2`
- `secret/server1/emqx`
- `secret/server1/mongodb`
- `secret/server1/mealie`
- `secret/server1/open-webui`
- `secret/server1/home-assistant`
- `secret/server1/production/knowledge-base-api-github`
- `secret/server1/production/knowledge-base-mcp-authentik`

```bash
bao kv list secret/<cluster>
```

### Step 5 — Register in ArgoCD

```bash
# Asks for the admin password whose hash is in secret/server3/argocd:
argocd login argocd.server3.homelab.irha.cz --username admin --grpc-web

argocd cluster add admin@<cluster> --name <cluster>
argocd cluster list   # the SERVER URL is needed in step 6
```

### Step 6 — Activate GitOps

server1 and server2 are in the ApplicationSets already. For a new cluster add an element under
`spec.generators[0].list.elements` of each ApplicationSet it should get:

```yaml
- cluster: <cluster>
  clusterServer: <server-url>   # from: argocd cluster list
```

A cluster with the platform and nothing else is in all of `infra/`, `observability/` and `dashboards/` under
`gitops/argocd-manifests/apps/`, and in `gateway/ExternalDNS.yaml` and `gateway/Traefik.yaml`. Add it to
`gateway/Cloudflared.yaml` only if it publishes a name to the internet: that needs a tunnel and
`secret/<cluster>/cloudflared` ([public-exposure.md](public-exposure.md)). Every other ApplicationSet is for a workload
that runs on one cluster.

Commit and push. ArgoCD creates one Application per ApplicationSet; no Root App is applied again.

```bash
kubectl --context admin@server3 get applications -n argocd | grep <cluster>
kubectl --context admin@<cluster> wait --for=condition=Ready clusterSecretStore/openbao --timeout=120s
```

A new cluster with a tunnel also gets the [isolation of new
namespaces](network-egress.md#every-other-namespace-the-default), as a second commit once the platform runs:

1. Copy server1's file in `network-policies/clusterwide/`, change the cluster in its comment, and replace its list with
   the output of `kubectl --context admin@<cluster> get ns`. **A platform namespace that is missing there is cut off from the Kubernetes API.**
2. Add an element with `set: clusterwide` and `namespace: kube-system` to `network-policies/NetworkPolicies.yaml`.
3. Sync `network-policies-<cluster>-clusterwide` by hand. Until then nothing is isolated.

server1 only: Home Assistant answers with 400 until somebody does its [first start](identity.md#first-start) by hand.
