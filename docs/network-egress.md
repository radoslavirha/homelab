---
type: guide
description: What app pods may reach under default-deny network policy, in production, in sandbox and in every new namespace, and how to change it.
tags: [networking, kubernetes]
---

# Network egress — what app pods are allowed to reach

Three things on this page:

- `production` and `sandbox` on **server1** run under a default-deny NetworkPolicy with an allowlist.
  Most of this page is about them.
- **Every new namespace** on server1 and server3 starts isolated, by a clusterwide default:
  [Every other namespace](#every-other-namespace-the-default).
- **The Grafana pod** on server3 has an allowlist of its own: [Grafana](#grafana).

An app pod can only reach what is explicitly allowed below. Everything else is dropped
silently — there is no error, no refusal, no log line. The call just hangs until the client's
own timeout fires.

**If you are here because something "works locally but times out in the cluster", read the
next section. That is the symptom this page exists for.**

## The one that catches people: ports 80 and 443 only

App pods may reach **any** internet host, but **only on TCP 80 and 443**.

Adding an external API to an app is a change in `homelab-apps` (`externalApis` config).
Nothing there mentions network policy. So an HTTPS API works the moment you add it, and an API
on any other port — 8080, 8443, 9000, a database, an SMTP relay — fails with a timeout that
points at your HTTP client rather than at a firewall.

| You are calling | Works? |
| --- | --- |
| `https://api.example.com` (443) | yes |
| `http://api.example.com` (80) | yes |
| `https://api.example.com:8443` | **no — dropped** |
| anything on the LAN (`192.168.x.x`) | **no** unless a LAN rule below names it (the IdP, Ollama, miIO devices) |
| another pod or namespace | **no** unless listed in the table below |

To allow a new port, see [Changing what is allowed](#changing-what-is-allowed).

## Confirming it is the policy, in one command

Run this while reproducing the failing call. If the policy is the cause, the dropped packet
appears here; if nothing appears, the problem is elsewhere and this page is a dead end.

```bash
kubectl --context admin@server1 -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --namespace production --type drop --follow
```

A policy drop looks like this — note `DROPPED` and `Policy denied`:

```text
production/api-iot-my-api-xxxx:41234 -> 203.0.113.10:8443 (world) Policy denied DROPPED (TCP Flags: SYN)
```

Swap `production` for `sandbox` as needed. Both namespaces carry an identical policy set, except the
files of an app that runs in one of them only (`knowledge-base-api`, `knowledge-base`: production).

## What is allowed today

This section is about `production` and `sandbox`. Source of truth:
`gitops/k8s-manifests/server1/network-policies/<namespace>/`.

### Every pod in the namespace

| To | Port | File |
| --- | --- | --- |
| CoreDNS (`kube-system`) | UDP+TCP 53 | `NetworkPolicy.dns-egress.yaml` |
| the internet, excluding RFC1918 | TCP 80, 443 | `NetworkPolicy.egress-internet.yaml` |
| the Kubernetes apiserver | TCP 6443 | `CiliumNetworkPolicy.egress-apiserver.yaml` |
| `192.168.1.202` — server3's Traefik, i.e. `auth.irha.cz` (JWKS, tokens) | TCP 443 | `NetworkPolicy.egress-idp.yaml` |

Call the apiserver at `https://kubernetes.default.svc` (port 443) as usual. Cilium rewrites that
to the node's `:6443` before policy sees it, so 6443 is the only port the rule needs. Do not add
443: the rule's target is the whole node, and 443 on the node is Traefik.

Reaching the apiserver is not the same as being able to use it: the app
ServiceAccounts set `automountServiceAccountToken: false`, so pods hold no cluster credentials
and an unauthenticated request returns `401`. That setting also removes `ca.crt` — to verify the
apiserver's TLS, mount the **`kube-root-ca.crt`** ConfigMap, which Kubernetes publishes into
every namespace. Verified working in all four namespaces; a `curl --cacert /ca/ca.crt` against
`https://kubernetes.default.svc/openid/v1/jwks` completes the handshake and returns `401`.

### Per app

| App | To | Port | File |
| --- | --- | --- | --- |
| `miot-bridge-api` | MongoDB | TCP 27017 | `NetworkPolicy.egress-miot-bridge-api.yaml` |
| `miot-bridge-api` | EMQX (MQTT) | TCP 1883 | same |
| `miot-bridge-api` | Alloy (OTLP) | TCP 4318 | same |
| `miot-bridge-api` | `192.168.1.0/24` — miIO devices | **UDP 54321** | `NetworkPolicy.egress-lan-miio.yaml` |
| `qr-manager-api` | MongoDB | TCP 27017 | `NetworkPolicy.egress-qr-manager-api.yaml` |
| `qr-manager-api` | Alloy (OTLP) | TCP 4318 | same |
| `interactive-map-feeder-api` | Alloy (OTLP) | TCP 4318 | `NetworkPolicy.egress-interactive-map-feeder-api.yaml` |
| `knowledge-base-api` (production only) | Postgres (`postgres` namespace, CNPG) | TCP 5432 | `NetworkPolicy.egress-knowledge-base-api.yaml` |
| `knowledge-base-api` | Alloy (OTLP) | TCP 4318 | same |
| `knowledge-base-api` | `192.168.1.201` — server2's Traefik, i.e. Ollama | TCP 443 | `NetworkPolicy.egress-lan-ollama.yaml` |
| `knowledge-base-mcp` — the MCP server (production only) | `knowledge-base-api` pods, in-cluster | TCP 4000 | `NetworkPolicy.egress-knowledge-base-mcp.yaml` |
| `knowledge-base-mcp` | Alloy (OTLP) | TCP 4318 | same |
| `qr-manager-ui` | *(nothing)* | — | static SPA; DNS and internet only, from the namespace-wide rules |
| `knowledge-base-ui` (production only) | *(nothing)* | — | static SPA, as `qr-manager-ui`; the browser calls knowledge-base-api, not the pod |

### Ingress

Only the node reaches app pods — kubelet health probes and Traefik, which runs `hostNetwork`,
so both arrive with the same identity. **TCP 4000** (the APIs) and **TCP 80** (`qr-manager-ui`)
only, via `CiliumNetworkPolicy.host-ingress.yaml`.

There is one pod-to-pod ingress: `knowledge-base-api` admits the `knowledge-base` MCP server on
TCP 4000 (`NetworkPolicy.ingress-knowledge-base-api.yaml`, production only), its caller in the same
namespace. No other, and no metrics scraping — the apps push OTLP rather than being scraped. **A new inbound port needs a policy change**, including any UDP listener: the
miot-bridge UDP listener on 4000 was removed in part because the policy permits TCP only.

## Every other namespace: the default

`CiliumClusterwideNetworkPolicy.namespace-default.yaml`, in `network-policies/clusterwide/` of server1 and of
server3, selects every pod whose namespace is **not on the list in that file**. The list holds the namespaces
that are older than the policy, except `mealie`, so a namespace created today is isolated without anyone thinking of it.

| Direction | Allowed |
| --- | --- |
| In | from the node: Traefik and the kubelet, any port |
| Out | DNS; `auth.irha.cz` on 443; the internet on TCP 80 and 443, without the private ranges |

A new app can be opened, can log users in and can call an API on the internet. It reaches **no other pod,
not even its own database**, and nothing on the LAN.

- **An app that needs more** gets a `CiliumNetworkPolicy` in its own folder, `gitops/k8s-manifests/<cluster>/<app>/`. It
  sets `enableDefaultDeny` to `false` for both directions: it then only adds to the default, and it does not
  matter which of the two arrives first. Without that, the file switches on a deny of its own. Example:
  [Mealie's](../gitops/k8s-manifests/server1/mealie/CiliumNetworkPolicy.mealie.yaml).
- **Never add a new namespace to the list.** That removes the isolation instead of opening one path.
- **Isolating an older namespace** means taking its name off the list. First record for a day what its pods
  connect to, and write the policies it needs.
- **On the list does not mean open.** A chart can bring policies of its own: Longhorn's admit only its own pods, so
  Alloy's scrape has
  [a policy next to them](../gitops/k8s-manifests/server1/longhorn/NetworkPolicy.metrics.yaml), on all three clusters.
- **On server3 the identity provider is the node itself**, so its rule names the entity `host` where server1's names an
  address. An address rule for the own node matches nothing on these clusters.

## Grafana

Its namespace `monitoring` is on the list, so the default does not apply to it. Grafana is published to the internet
and holds the credentials of every datasource, so its pod has a policy of its own:
[CiliumNetworkPolicy.grafana.yaml](../gitops/k8s-manifests/server3/network-policies/grafana/CiliumNetworkPolicy.grafana.yaml).

- **A new datasource, or an existing one at a new address, needs a rule there,** else its queries hang until Grafana's
  timeout. So does an alert contact point that is not on the internet on 443.
- The port in a rule is the pod's, not the Service's: Prometheus is 80 in the datasource and 9090 in the rule.

## Changing what is allowed

This is for `production` and `sandbox`; the skill covers the other sets too. Use the **`network-egress`** skill (`.apm/skills/network-egress/`) — it carries the procedure
and, importantly, the verification step. Rough shape:

1. Edit the right file under `gitops/k8s-manifests/server1/network-policies/<ns>/`. If a second cluster
   ever runs these namespaces, its set must be a copy — tailoring each set to what a cluster happens to
   run is how the LAN rule ends up missing on the one that later needs it.
2. Update the table on this page in the same commit.
3. Sync `network-policies-<cluster>-<ns>` in ArgoCD — these Applications are **manual-sync** on
   purpose.
4. **Restart a pod and watch it come up clean.** Cilium tracks connections in conntrack, so
   established connections survive a policy change: a broken policy looks fine at apply time
   and breaks at the next reconnect or rollout, decoupled from the change that caused it.

## If you have broken something

Removing a policy takes effect immediately, with no pod restart:

```bash
kubectl --context admin@server1 -n production delete networkpolicy default-deny
```

That restores ingress. To fully un-restrict a namespace, delete `allow-dns-egress` too — it is
the file that actually arms egress enforcement, because `podSelector: {}` selects every pod and
a pod selected by any egress policy denies everything it does not match.

For a namespace under the clusterwide default, delete that policy. It frees every namespace that is not on
the list, on that cluster:

```bash
kubectl --context admin@server1 delete ciliumclusterwidenetworkpolicy namespace-default
```

The ArgoCD Applications are manual-sync precisely so `selfHeal` cannot undo this rollback.
