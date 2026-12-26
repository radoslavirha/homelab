---
type: reference
description: How Authentik models applications, roles and tokens for the homelab, and how to add apps, roles and users.
tags: [auth, authentik, openbao, kubernetes]
---

# Identity and authorization

Authentik is the homelab identity provider, serving `auth.irha.cz` from the server3 cluster. Every
human login to a homelab application goes through it, and every API that authorizes a caller reads a
token it minted.

The version is pinned in
[`gitops/argocd-manifests/server3/apps/identity/Authentik.yaml`](../gitops/argocd-manifests/server3/apps/identity/Authentik.yaml)
— chart version and app version are 1:1 upstream, so `targetRevision` pins both.

The design history behind this — the object model, the role ladder, what was rejected and why — lives
in the private knowledge base (skill `knowledge-base`).

---

## The object model

| Object | What it is | What it isolates |
|--------|-----------|------------------|
| **Application** | The thing a user is granted access to. Carries the policy bindings | **The access boundary.** No binding = everyone; any binding = only who is bound |
| **Provider** | The OAuth2 client attached to an Application — `client_id`, redirect URIs, token lifetimes | Sets `aud` (always its own `client_id`) and `iss` |
| **Group** | Named collection of users and service accounts | The unit of both access and role |
| **Policy binding** | Group → Application | What actually gates |

One Application + one Provider per deployable **per environment**, one Group per role, one binding per
role group. The same binding gates `client_credentials`, so machine identities use one mechanism with
humans.

Authentik's own roles (`authentik_rbac.Role`) are not used at all. They govern who may administer Authentik itself
and never reach an application's token.

## Naming

```
Application slug / client_id :  <app>-<cluster>-<stage>     qr-manager-server1-sandbox
                                <app>-local                  qr-manager-local
Group                        :  <slug>-<role>                qr-manager-server1-sandbox-admin
Claim                        :  <app>.<role>                 qr-manager.admin
```

Authentik group names are **globally unique**, so the environment has to be in the group name to keep
the objects apart. None of it reaches the token: the `roles` mapping strips the `client_id` prefix and
re-prefixes with the application's short name, so an API sees `qr-manager.admin` in every cluster and
stage. Environment is enforced by `aud` and `iss`, checked once per request before any route reads a
role.

`{ stage: local }` is the developer-machine environment — its own `client_id`, its own issuer, its own
role groups, loopback redirect URIs. It is a full application, not a bypass, and a token it mints
reaches only an API that explicitly trusts it.

## The configuration graph

Applications, providers, groups and bindings are **not clicked together in the UI**. They are rendered
from one values matrix:

```
gitops/helm-values/server3/authentik-blueprints.yaml   ← the file you edit
  └── gitops/helm-charts/authentik-blueprints/         ← renders the blueprint
        └── ConfigMap (sync-wave -1)                   ← mounted by the Authentik worker
              └── Authentik applies it itself
```

**Memberships are not in git.** The blueprint creates groups; who is in them is UI work, by design —
user data does not belong in the repo.

**A synced ConfigMap is not an applied blueprint.** The worker applies it on its own schedule, an hourly cron, and
only when the file's hash changed. **Never import by hand (`ak apply_blueprint`) while the scheduled import runs:** the two
contend on row locks, and the loser sets `BlueprintInstance.status` to `error` although the content is fine. Enqueue a
discovery instead. That command and how to tell that a change has landed: skill `authentik-blueprints`,
"Confirm it applied".

## Token shape

Scope string is `openid profile email roles`. Two hand-written scope mappings replace Authentik's
shipped `profile`, which emits an unfiltered `groups` claim listing every group the user is in across
every cluster and stage.

| Claim | Value | Notes |
|-------|-------|-------|
| `aud` | `["<client_id>"]` | A one-element **array**, not the bare string Authentik defaults to. The shape must never change. A [client-only application](#client-only-applications--one-token-several-apis) carries several entries |
| `iss` | `https://auth.irha.cz/application/o/<client_id>/` | `issuer_mode: per_provider` — every provider signs with the same key, so `iss` is what makes a lazy verifier app-scoped rather than IdP-scoped |
| `roles` | `["qr-manager.admin", …]` | Filtered to the issuing application — or, for a client-only application, to the applications it may call. Sorted |
| `sub` | username | `sub_mode: user_username` |

Access tokens live 30 minutes. **Revocation latency is bounded by that** — a demotion is not visible
until the token renews.

## Roles form a ladder

Applications declare the same three rungs, unless the app itself knows fewer:

```yaml
roles:
  - name: admin
    inherits: editor
  - name: editor
    inherits: reader
  - name: reader
```

`inherits` becomes Authentik **group parentage**, and Authentik membership flows *upward*: a member of
a child group is an effective member of its parents. So the ladder is written most-privileged first,
and `admin` is the **child** of `editor`. A user in `qr-manager-server1-sandbox-admin` and nothing else
gets:

```json
"roles": ["qr-manager.admin", "qr-manager.editor", "qr-manager.reader"]
```

The `roles` scope mapping already calls `all_groups()`, which returns the user's direct groups **plus
their ancestors**, so the parent groups simply appear in the claim.

**Why it is done in the IdP and not the API.** If `@RequireRoles('reader')` silently accepted an admin
token, the token would stop describing what its holder can do — an auditor reading it would be wrong,
and every future consumer (a second API, EMQX, a script) would need to carry the same ordering table
and agree with it. Issuing the roles correctly keeps the claim the whole truth and leaves each
consumer a plain set-membership test.

**What it buys an API.** One role as a class-level floor, narrowed per route, instead of every role
repeated on every route. The block below is the *mechanism*; today only `miot-bridge-api` uses
`@RequireRoles`, with `admin` on every write route. Its reads need no role, and no controller carries
a class-level floor for reading:

```ts
@Controller('/qr-codes')
@Authenticate(AuthMethod.Idp)
@RequireRoles('qr-manager.reader')     // floor
export class QrCodeController {
    @Get('/')       list() {}           // reader
    @Delete('/:id')
    @RequireRoles('qr-manager.admin')   // reader AND admin
    remove() {}
}
```

Ladders are **per application**: `qr-manager.admin` implies nothing about `miot-bridge`, because the
groups are per `client_id` and the mapping filters to the issuing one.

Of our own applications, only the knowledge bases put anything behind `editor`: their write routes. Elsewhere the rung is
unused. It costs a group per environment and means the first write route on any application is a values change rather than a
re-issue of everyone's groups.

**Removing access got subtler.** Dropping someone from `-admin` leaves them whatever the parents
grant. "Remove their access" means removing the *lowest* membership they hold, not the highest.

**A claim that looks stale after a change of parentage** points at `authentik_core_groupancestry`, not at the mapping:
group parentage is a materialized view, which a Postgres trigger refreshes on every such change.

## Applications

The matrix lists them, with hosts, environments, callbacks and roles:
[`gitops/helm-values/server3/authentik-blueprints.yaml`](../gitops/helm-values/server3/authentik-blueprints.yaml). What
it does not show at a glance:

**Two rungs instead of three.** `mealie`, `open-webui` and `home-assistant` know only "may log in" and "is admin", so a
middle rung would be a claim nothing reads.

**One gate role instead of a ladder.** On a `client`, `user` says who may hold its token. On a `proxy`, `admin` is access
to the UI. Neither says anything about roles at an API.

**One application per knowledge base, for both ways in.** `knowledge-base-<id>` carries the roles, whether a person comes
through the MCP endpoint or through the REST API. What differs is the audience:

- At the **MCP endpoint** each knowledge base is a resource of its own, so the token carries `knowledge-base-<id>…` as
  `aud`.
- The **REST API** is one resource, and one request may span several knowledge bases. Its callers' tokens carry
  `knowledge-base-api…` as `aud`. The API authorizes on no `knowledge-base-api.*` role; the roles come from the
  `knowledge-base-<id>` applications, which a caller therefore lists in `accesses` too.

**Four callers of the knowledge bases, four clients:**

| Client | Why it is separate |
|---|---|
| `postman` | reaches every API in every environment, so its token must not sit in a browser page |
| `knowledge-base-ui` | a token held by a page: it reaches the knowledge bases only, and there is no refresh token |
| `knowledge-base-mcp-clients` | has refresh tokens, which must never live in a page's JavaScript. **One** registration for all MCP client apps, because each registration is an issuer of its own that the MCP server would have to trust. The cost: a client app cannot be revoked alone, a person can |
| `knowledge-base-mcp` | the MCP server calling the API as itself, `kind: device`: an MCP server may not pass its caller's token through |

A new knowledge base is therefore one more application and one more entry in the `accesses` of all four.

## `kind` — what sort of client an entry is

`kind` is **ours**, not Authentik's `client_type` (public/confidential), which is derived from it.

| | `api` (default) | `client` | `device` | `proxy` |
|---|---|---|---|---|
| Who drives it | a human's browser | a human; with `clientCredentials` also a service account | a machine | a human's browser |
| Authentik `client_type` | public — or confidential with `confidential: true` | public | **confidential** | confidential — **Authentik's choice, not ours** |
| Grants | code + refresh | code; opt-in: refresh, client_credentials | **client_credentials** | code + client_credentials + password, **all forced by Authentik** |
| Redirect URIs | derived from the host | `redirectUris` | **none** | **derived by Authentik** from `external_host` |
| Roles claim from | its own groups | the user's groups at the target | **the role named in `accesses`** | **nothing — no token ever reaches the app** |
| Environments | one Application each | **one client, spanning all** | **one client, spanning all** | one Application each |

The difference between `client` and `device` is *whose* groups fill the roles claim. A `client`
borrows the human's, so it names bare applications. A `device` has no human, so each access names the
role and the chart puts the device's service account in that group:

```yaml
accesses: [qr-manager]                          # client
accesses: [{ app: qr-manager, role: reader }]   # device
```

### Devices

A device is a machine identity: no browser, no redirect, no password prompt. It presents a `client_id`
and a `client_secret` to the token endpoint and gets a signed JWT, verified against the same JWKS as
every human token.

**Several environments means one client, not one per environment:** one secret to flash, one service account, placed in
the named role group of every environment listed, and an `aud` that names the target in each of them.

**The service account is declared, not left to Authentik.** The `client_credentials` grant does
`update_or_create()` on a username it derives — `ak-<provider name>-client_credentials` — and creates
it **in no groups**. Left alone, the first token request would produce an empty `roles` claim and then
be refused by the application's bindings, *after* creating the user. The chart emits that user ahead of
time, in the target's role group; `update_or_create` then finds it by username and overwrites only
name/path/type, so the membership survives. Get the username wrong by one character and Authentik
silently creates a second, group-less user beside it.

A non-empty `roles` claim in a real token is the proof that the declared account was used rather than a fresh group-less
one (checked with a real `client_credentials` request, 2026-09-09).

**Two fields are required even though they look inapplicable, and omitting either fails the WHOLE
blueprint** — no entry applies, `BlueprintInstance.status` reads `error`, and the task log still says
*"Task finished processing without errors"*. Look at the instance, not the task. A device provider
needs `redirect_uris: []` despite having no redirect, and its service account needs a `name`.

**No gate group.** A `client` needs one because many humans share one Postman client. A device has its
own service account, so removing *that user* from the target's role group revokes that device and
nothing else. The chart binds the target's role group to the device application directly: the
membership that produces the claim is the one that opens the door.

**Its secret is generated by Authentik and never enters git.** The blueprint deliberately does not set
`client_secret`; Authentik generates one when it creates the provider, and a blueprint leaves an
unmentioned field exactly as it found it, so the value survives every re-apply. Read it once from the
provider page in the UI and put it into that device's firmware.

> The rejected alternative was OpenBao → ExternalSecret → the worker's environment → `!Env` in the
> blueprint. It buys a secret recoverable without the database, and costs a KV path, an ExternalSecret
> entry and an env var per device. Not worth it here: this instance's recovery unit is already the
> Postgres backup plus `AUTHENTIK_SECRET_KEY`, and human group memberships are not in git either — a
> rebuild without the database already means re-granting access by hand. **The cost of this choice:
> rebuild Authentik without its database and every device needs a new secret and a reflash.**

**Token validity is `minutes=10`** by default (`deviceAccessTokenValidity`, overridable per device).
Nothing introspects, so that number *is* the revocation latency, and it can be short because a device
stores nothing durable: hold the token in an ESPHome `global` in RAM, and treat `client_credentials` as
its own refresh — present the secret, get a new token. A reboot costs one extra request.

**Do not fetch a token per API request.** Authentik runs `update_or_create()` on the service account on
every `client_credentials` call, so that is a database write per API call — at a ten-second poll, 8640
a day for one device. Fetch on expiry.

**Devices are emitted last** in the blueprint. Their bindings and service-account memberships are
`!KeyOf` references to the *target's* role groups, and `!KeyOf` only resolves against entries already
applied. This is also why devices are not split into a second ConfigMap key to shorten the apply:
`!KeyOf` does not cross blueprint files, and it would have to become `!Find` on group names — trading a
render-time error for a runtime one.

### Proxies — UIs with no login of their own

Longhorn, Hubble and the Traefik dashboard authenticate nobody: anyone who could resolve the hostname
had full control, and `curl` walks straight past whatever a frontend pretends to enforce. `kind: proxy`
puts Authentik in front of the host itself.

The mechanism is Authentik's **proxy provider** in `forward_single` mode plus an **outpost**. Traefik
asks the outpost about every request through a forwardAuth Middleware: a 2xx passes to the UI, and
anything else — the 302 to the login, a 403 for a non-member — goes back to the browser.

**One gate role, not a ladder.** These UIs have no RBAC of their own, so rungs would grant nothing they
could tell apart. Membership of `<slug>-admin` *is* access to the UI — and like every other membership,
it is UI work rather than git.

**Authentik owns the OAuth2 half.** Every save of a proxy provider calls `set_oauth_defaults()`, which rewrites
`client_type`, `grant_types`, `signing_key`, `redirect_uris` and the property mappings. The chart therefore sets only
`mode`, `external_host`, the two flows and `access_token_validity`; anything else would be overwritten by that same save,
and the two writers would fight forever. The grants it ends up with are upstream's, not a choice of ours. The local
`homelab profile` / `homelab roles` pair is **not** bound: nothing reads a token from a proxy provider, because the
outpost holds the session and the UI behind it never sees one.

**One outpost per cluster, deployed by hand.** Every cluster with a proxy entry gets
`homelab-proxy-<cluster>`, and the chart writes its `providers` list whole — so a provider assigned to
one of these outposts in the UI is dropped on the next apply. Assign in values, never there. The
embedded outpost on server3 is deliberately unused: a guarded request on another cluster would cross to
server3 through its Traefik, which trusts no forwarded headers, and the outpost picks its provider by
`X-Forwarded-Host`.

Which objects that takes per cluster and per UI, and why each is needed: skill `authentik-blueprints`, "Proxies".

**Why the Traefik dashboard is guarded too.** For the same reason `api.insecure` is false: `/api/http/routers` returns
every router, service and middleware in the cluster. Before the guard it answered without a login on every cluster, and
server3's routers are Authentik's and OpenBao's own.

**A session that expires under an open tab looks like an outage, not like a logout.** So does a tab that was open before
the guard. A single-page UI retries in the background with `fetch`, and a `fetch` cannot follow the cross-origin redirect
to `auth.irha.cz`: the browser shows a network error ("Failed to fetch", "data streams are reconnecting") and **no login
prompt ever appears**, because the page never navigates. A top-level navigation is what starts the login, so a reload is
the first thing to try.

**A reload is often not enough, and that is worth knowing before an hour goes into debugging the server.** The retry loop
does not stop while the tab is open, and each background `fetch` starts its own auth flow at Authentik — so a login that
*does* succeed has its session cookie overwritten by the next racing flow seconds later (measured on hubble.server2,
2026-09-16; a private window logged in first try).

So when a guarded UI will not log in: **close every tab for that host** — the loop has to stop before
anything else helps — then clear the site's cookies, or use a private window. Only after that is it
worth suspecting the server.

The same cookie race shows up in a gentler form on ordinary logins: parallel tabs or an impatient
reload can overwrite one another's state cookie, and the callback then fails with `oauth state does
not match the session`. Reload once and let it finish.

**Sessions last `proxyAccessTokenValidity` — eight hours.** Long on purpose, because the UIs behind a proxy are XHR-
and websocket-heavy and an expiry mid-page breaks them until a reload. It is also the revocation
latency: removing someone from the gate group bites within eight hours, not at once.

**Verifying a guarded host:**

```bash
# 302 to https://auth.irha.cz/application/o/authorize/?client_id=…
curl -sI https://longhorn.server2.homelab.irha.cz/ | head -1
# 204, answered by the outpost rather than the UI
curl -s -o /dev/null -w '%{http_code}\n' \
  https://longhorn.server2.homelab.irha.cz/outpost.goauthentik.io/ping
```

`ResolvedRefs=True` on the HTTPRoute is what says the cross-namespace callback was permitted. Without
the ReferenceGrant it reads `RefNotPermitted` and the callback fails instead.

## Client-only applications — one token, several APIs

Most applications serve an API and are addressed by their own client. `postman` is the other kind: it serves nothing and
*calls* the others. An application that declares `accesses` becomes **client-only**: with bare names a `client`, with a role
per name a `device`.

What the chart does with a `client`:

- **`aud` names every API it may call**, not just itself, so one token verifies at all of them. The
  audience list is baked into a per-client copy of the `profile` mapping at render time.
- **`roles` is collected from the TARGET applications' groups.** This is the half that is easy to miss:
  the shared `roles` mapping filters on the *issuing* `client_id`, which for a client-only app would
  collect its own gate group and nothing else — a token that verifies everywhere and is authorized
  nowhere. Widening `aud` alone turns a `401` into a `403`.
- **No `refresh_token`.** Nothing here introspects; every verifier checks the signature offline, so
  expiry is the only revocation there is, and a refresh token would make a credential worth N APIs
  effectively permanent. Log in again when it expires.
  The exception is `refreshToken: true` (kind `client` only), set on `knowledge-base-mcp-clients`:
  its tokens live in Anthropic's cloud or in Claude Code, not in a page's JavaScript, and a 30-minute
  login there meant a reconnect prompt every half hour. It adds the `refresh_token` grant, binds the
  `offline_access` scope mapping and sets `refresh_token_validity` (`refreshTokenValidity`, default
  `days=30`, rotated on use, so an idle limit). The client still has to ask for `offline_access`,
  which it does only if the MCP server advertises it in its scopes (homelab-apps).
  **Removing someone from the gate group does not end their access:** Authentik checks the group at
  login, not on a refresh, so it stops new logins only. To revoke:
  - everything: disable the user. Authentik deletes their refresh tokens.
  - the knowledge bases only: remove them from the role groups there too. A refresh collects the roles
    anew, so the next token carries none and is answered with a `403`.

  Either way the current access token works until it expires, up to 30 minutes.
- **No machine login, unless `clientCredentials: true`** (kind `client` only), set on
  `knowledge-base-mcp-clients` for [`claude-ci`](#the-ci-user-claude-ci). It adds the
  `client_credentials` grant: a user in the gate group sends their username and an **app password** to
  the token endpoint and gets the token they would get by logging in. No login flow runs, so MFA is not
  asked. That goes for everyone in the gate group, because any user may create an app password.
- **No `meta_launch_url`, no logout URI, no host.** The callback belongs to the tool, via `redirectUris`.

**One client, every environment.** A `client` or `device` entry renders exactly one Application whose
`aud` names every API in every environment it lists. One login, one token,
every API. `api` entries are unchanged: still one Application per environment.

What that costs, stated once: the `roles` claim is `app.role` and carries no environment, so a token
naming several environments carries the union of the holder's roles across them. `qr-manager.admin`
from a sandbox group is indistinguishable from one earned in production. **With identical roles in
every environment this changes nothing** — the claim is the same either way. It starts to matter the
day someone holds a higher role in sandbox than in production.

The roles mapping enumerates **exact** group→claim pairs rather than stripping a prefix. That is not
tidiness either: a client named `interactive-map` matched `interactive-map-feeder-…-reader` on a prefix
rule and emitted `interactive-map.feeder-server1-production-reader` as a role. Any client whose name
prefixes another application's name hits it, and the chart now refuses that collision among `api`
entries, which still use the prefix rule.

**The API side needs one row.** `issuer_mode` is `per_provider`, so `iss` stays `postman` however wide
`aud` is: every API needs a trusted-issuer row for `https://auth.irha.cz/application/o/postman/` — the
same value in every deployment, one row, not one per environment. The row is **this** repo's config, not `homelab-apps`:
`auth.IDP.trustedIssuers` in `gitops/helm-values/server1/apps/<api>/values-<env>.yaml`. Every API loads it at boot and
refuses anonymous callers with `401`.

### Setting it up in Postman, step by step

One config on the **collection**, and one Postman environment per homelab environment. Do this once.

1. **Ask an Authentik admin to add you to `postman-user`.** One group, once. Without it Authentik
   completes the login and then shows *Permission denied* — no token is issued. This is the one step
   that is not in git, deliberately.

2. **Create a Postman environment per homelab environment** you will call, each with one variable `baseUrl`, the API host:
   `https://api.sandbox.server1.homelab.irha.cz` for server1's sandbox. The client id does **not** vary: there is one
   `postman` client for every environment.

3. **On the collection** (not on individual requests), open *Authorization* and choose **OAuth 2.0**,
   then set:

   | Field | Value |
   |---|---|
   | Add auth data to | Request Headers |
   | Grant type | Authorization Code (With PKCE) |
   | Callback URL | `https://oauth.pstmn.io/v1/callback` |
   | Authorize using browser | off (leave the callback above) |
   | Auth URL | `https://auth.irha.cz/application/o/authorize/` |
   | Access Token URL | `https://auth.irha.cz/application/o/token/` |
   | Client ID | `postman` |
   | Client Secret | *(leave empty)* |
   | Code Challenge Method | SHA-256 |
   | Scope | `openid profile email roles` |
   | Client Authentication | Send client credentials in body |

   Two of those are load-bearing. **Client Secret must stay empty** — these are public clients, and
   Postman sending an empty secret as Basic auth is what "Send client credentials in body" avoids.
   **`roles` must be in the scope string**: it is a separate scope mapping, not part of `profile`, and
   without it the token carries no roles and every API answers `403`.

4. **Set each request's URL from the environment** — `{{baseUrl}}/iot/qr-manager/...` — and leave its
   own Authorization on *Inherit auth from parent*.

5. **Get a token once**: *Get New Access Token* → a browser window → log in to Authentik → *Use
   Token*. That single token is valid at every API in every environment, so switching Postman
   environment needs no new token — only the `baseUrl` changes.

6. **Check what you got** before blaming an API. Paste the token into any JWT decoder and confirm:
   - `aud` contains the API you are calling
   - `iss` is `https://auth.irha.cz/application/o/postman/`
   - `roles` names the target applications (`qr-manager.admin`), not `postman.user` alone
   - `exp` — 30 minutes out

**In Bruno** the same client works with the same values; only the callback differs:
`https://oauth.usebruno.com/callback`.

**When it expires, log in again.** These clients have no refresh token on purpose, so Postman cannot
renew silently; *Get New Access Token* is the whole recovery. If a request starts returning `401`
after half an hour, that is expiry, not a broken config.

**`401` vs `403`.** A `401` means the API did not accept the token at all — usually that API has no
trusted-issuer row for `postman` yet. A `403` means the token was accepted and
the `roles` claim did not carry what the route wanted — check the claim, then your group memberships in
the *target* application, not in `postman`.

The gate group `postman-user` is the only membership Postman itself needs. It grants no API
access: what the token can *do* still comes from the target applications' own role groups. It is the
switch that revokes someone's Postman without touching their application roles. A token already issued stays valid until it
expires.

## OpenBao

The OpenBao UI logs in through Authentik via OpenBao's own `oidc` auth method. The Authentik side is the
`openbao` entry in the matrix; the OpenBao side is Terraform: the `vault-config` stage
([`iac/clusters/server3/vault-config/`](../iac/clusters/server3/vault-config/main.tf), module
[`iac/modules/vault-config/`](../iac/modules/vault-config/oidc.tf)). Setting it up is the last step of a server3 build
([quickstart.md](quickstart.md)); the client secret and its rotation are in [secrets.md](secrets.md#server3openbao).

**Why confidential.** OpenBao's jwt/oidc method refuses an `oidc_client_id` without an
`oidc_client_secret` and has no PKCE-only mode. Authentik generates the secret. It is copied once into KV, and Terraform
reads it ephemerally and passes it as a write-only argument, so it is **never in Terraform state**. No
ExternalSecret: OpenBao is its only consumer.

**The fallback stays.** Authentik's own secrets come from OpenBao, so OpenBao must never *need* Authentik
to be administered. Keep `userpass` and the root token working; this adds a login, it replaces none.

| Claim | OpenBao external group | Policy | Grants |
|-------|------------------------|--------|--------|
| `openbao.admin` | `openbao.admin` | `oidc-admin` | everything — `sys/`, `auth/`, policies, KV |
| `openbao.editor` | `openbao.editor` | `oidc-editor` | KV v2 read/write/delete under `secret/` |
| `openbao.reader` | `openbao.reader` | `oidc-reader` | KV v2 read under `secret/` |

The ladder does the rest: an `openbao-server3-production-admin` member's token carries all three claims,
so OpenBao attaches all three policies. The policy documents live in
[`iac/clusters/server3/vault-config/policies/`](../iac/clusters/server3/vault-config/policies/).

**Only the UI callback is registered.** The CLI's `http://localhost:8250/oidc/callback` is not — a
loopback URI on a production client is what `local` environments exist to avoid. For the CLI, log in on
the UI, *Copy token* from the user menu, then `bao login <token>`.

**Verify:** open `https://vault.server3.homelab.irha.cz/ui/`, method *OIDC*, role empty, *Sign in with
OIDC Provider*. Then *Copy token* and run `bao token lookup` with it: `identity_policies` must list
`oidc-admin`, `oidc-editor`, `oidc-reader`. Only `default` means the `roles` claim did not arrive — check
`oidc_scopes` first (`roles` is not implied by `profile`), then group membership.

**After rotating the secret, bump `oidc_client_secret_version`** in `iac/clusters/server3/vault-config/main.tf`. The bump
is not optional: a write-only value is never read back, so without it the plan is empty and OpenBao keeps the old secret.

**An `oidc` mount created by hand first** makes the apply fail with "path is already in
use". Import it (`terraform import module.vault_config.vault_jwt_auth_backend.oidc oidc`, and likewise the
role, policies, groups and aliases) or disable it first. Never disable ESO's `kubernetes-*` mounts that
way: that breaks every ExternalSecret.

## Mealie

The recipe manager on server1 logs in through Authentik with its own built-in OIDC support. The
Authentik side is the `mealie` entry in the matrix; the Mealie side is env on its Deployment
([`gitops/k8s-manifests/server1/mealie/Deployment.yaml`](../gitops/k8s-manifests/server1/mealie/Deployment.yaml)). The
client secret is copied once by hand, with `patch` and never `put`: [secrets.md](secrets.md#clustermealie).

**Why confidential.** Mealie's `OIDC_FEATURE` property (`mealie/core/settings/settings.py`) requires `OIDC_CLIENT_ID`,
`OIDC_CLIENT_SECRET`, `OIDC_CONFIGURATION_URL` and `OIDC_USER_CLAIM` to all be non-`None`, and otherwise disables OIDC with
"Missing required values for […]". There is no PKCE-only mode. Unlike OpenBao, the secret has a Kubernetes consumer, so it
goes KV → ExternalSecret → env.

**Two rungs, not three.** Mealie has exactly two levels: `OIDC_USER_GROUP` gates who may log in and
`OIDC_ADMIN_GROUP` grants admin. A middle rung would be a claim nothing reads. `admin` inherits `user`,
so an admin's token carries both and passes the gate.

| Claim           | Mealie reads it as  | Effect                  |
|-----------------|---------------------|-------------------------|
| `mealie.user`   | `OIDC_USER_GROUP`   | may log in at all       |
| `mealie.admin`  | `OIDC_ADMIN_GROUP`  | becomes a Mealie admin  |

**`OIDC_SCOPES_OVERRIDE` is required, not optional.** Mealie asks for `openid profile email` by default,
which does **not** include this chart's `roles` scope — and without that scope the claim never arrives,
so `OIDC_USER_GROUP` refuses every login. The Deployment requests `openid profile email roles`.

**`email_verified` is turned OFF, and that is a decision.** Mealie refuses a login unless the claim is true, because an
identity provider where people assert their own address would let them match, and log into, someone else's account.
**Authentik does not verify emails**: its shipped `email` scope mapping returns a hardcoded `"email_verified": False`.
Every login failed with `[OIDC] email_verified claim is missing or false` — which the UI shows as **"Invalid
Credentials"**, a message that sends you hunting for a wrong client secret. So `OIDC_REQUIRES_EMAIL_VERIFICATION=false`.

**It may stay off only while users cannot edit their own `email`**, and only while Mealie matches accounts by
`OIDC_USER_CLAIM=preferred_username`. Both hold today. The first is a tenant default that no file here pins, so it is
checked after every Authentik upgrade ([below](#after-every-authentik-upgrade)).

The alternative — a local `email` scope mapping emitting `email_verified: true`, mirroring the local
`profile` mapping — was rejected: it asserts a verification that never happened, and it would do so for
every provider bound to it rather than for the one application whose trade-off this is.

**Local logins are off** (`ALLOW_PASSWORD_LOGIN=false`) and the seeded admin is deleted, so Authentik is the only way into
the UI. **There is no local break-glass**: if Authentik is unreachable — realistically OpenBao sealed after a reboot, which
takes Authentik's secrets with it — nobody reaches Mealie's UI until it is back, or until the flag is set to
`true` and a local user is created. An **API token** (Settings → API tokens) still authenticates
directly against Mealie, unaffected by OIDC; that is both the agent layer's connection and the way to
drive the instance while the IdP is down.

**Sessions outlive the browser** (`OIDC_REMEMBER_ME=true`, `TOKEN_TIME=720`). Without
remember-me an OIDC login gets a cookie with no `max-age`, and Authentik's own session is also
browser-scoped (`default-authentication-login`, `session_duration=seconds=0`). On iOS, closing a
home-screen web app closes that browser, so every cold start was a full password + MFA login.
`TOKEN_TIME` is an idle window — the token refreshes while Mealie is in use — so a member who opens
it within 30 days never sees Authentik. The cost: removing `mealie.user` in Authentik blocks the next
OIDC login, not a session already open. Authentik's session length was left alone; it is fleet-wide.

## Open WebUI

The household assistant at `assistant.irha.cz`. Authentik side is the `open-webui` entry in the matrix;
the Open WebUI side is env on its Deployment
([`gitops/k8s-manifests/server1/open-webui/Deployment.yaml`](../gitops/k8s-manifests/server1/open-webui/Deployment.yaml)).
The client secret is copied once by hand: [secrets.md](secrets.md#server1open-webui).

**Why confidential.** Open WebUI registers the OIDC provider only when `OAUTH_CLIENT_ID`, a client
secret and `OPENID_PROVIDER_URL` are all present. There is no
PKCE-only mode. A missing secret degrades to "no OAuth" rather than breaking the pod, which is why
`ExternalSecret.oidc.yaml` is consumed with `envFrom … optional: true`.

**The callback is `/oauth/oidc/login/callback`, not `/oauth/oidc/callback`.** Open WebUI routes both and
marks the second `# Legacy endpoint` in its own `main.py`. It is `matching_mode: strict`, so the matrix and
`OPENID_REDIRECT_URI` must stay character-identical.

**Two rungs, not three.**

| Claim | Open WebUI reads it as | Effect |
|---|---|---|
| `open-webui.user` | `OAUTH_ALLOWED_ROLES` | may log in at all |
| `open-webui.admin` | `OAUTH_ADMIN_ROLES` | becomes an Open WebUI admin |

`admin` inherits `user`, so an admin's token carries both — which matters, because `get_user_role()`
tests the allowed list first and the admin list second.

**`OAUTH_SCOPES` is required, not optional**, and it fails worse here than in Mealie. The default is
`openid email profile`, which omits the `roles` scope, so the claim never arrives. Mealie refuses the
login in that state; Open WebUI does **not** — `get_user_role()` denies only when the claim is *present
and matches nothing*. With the claim absent the gate never runs and the login falls through to
`DEFAULT_USER_ROLE`. That is why the Deployment pins `DEFAULT_USER_ROLE=pending` explicitly: it makes
the failure inert instead of silently admitting every Authentik account.

**`email_verified` is not read at all**, so Authentik's hardcoded `false` is irrelevant here — unlike Mealie, which had to
have the check disabled. `OAUTH_MERGE_ACCOUNTS_BY_EMAIL` stays at its default `false` for the separate
reason that `User.email` is `unique=False` on this IdP while `User.username` is `unique=True`.

**The first account bypasses the role gate, by design upstream.** `get_user_role()` returns before the
role-management block when no user exists yet — upstream's comment: *"First user bootstrap: skip role
management gating so the instance can be initialized"* — and the account is promoted to `admin`
post-insert. So whoever logs in first becomes admin **even without `open-webui.user`**. The window
closes once one account exists; claim it deliberately on a fresh install.

**Local logins are off** (`ENABLE_LOGIN_FORM=false`) and no local account was ever created,
so Authentik is the only way in. Unlike Mealie, recovery does **not** require Authentik: the flag is a
PersistentConfig key, so flipping the row in PostgreSQL and restarting brings the form back.

```sql
update config set value = 'true' where key = 'ui.enable_login_form';
```

**Stored settings win over the environment, for every key that does not start with `oauth.`** `ENABLE_PERSISTENT_CONFIG`
defaults to true, so a key written to the `config` table at first boot wins over the Deployment
forever, with ArgoCD green throughout (measured with `ui.enable_login_form`, 2026-09-20). Changing such a value takes a
`delete from config where key = '<key>'` plus a restart, which makes the next boot re-seed it from env. `oauth.*` keys are
exempt because `ENABLE_OAUTH_PERSISTENT_CONFIG=false`, which also renders the Admin Panel's OAuth section read-only —
the honest rendering of a GitOps-managed setting.

## Home Assistant

At `homeassistant.server1.homelab.irha.cz`. Home Assistant has no OIDC support of its own: the custom integration
[hass-oidc-auth](https://github.com/christiaangoossens/hass-oidc-auth) adds it. Authentik side is the `home-assistant`
entry in the matrix; the other side is the `auth_oidc` block in
[`ConfigMap.yaml`](../gitops/k8s-manifests/server1/home-assistant/ConfigMap.yaml). A public client with PKCE, so there is
no secret to copy.

| Claim | Effect |
|---|---|
| `home-assistant.user` | may log in at all |
| `home-assistant.admin` | becomes a Home Assistant administrator |

**`groups_scope: roles` is required, not optional.** The integration asks for a `groups` scope by default, the `roles`
claim never arrives, and every login is refused.

**The role counts once, when the first login creates the account.** Moving somebody between `user` and `admin` later
changes nothing in Home Assistant: change it there too. Removing both roles blocks the next login, not an open session.

**The local owner account stays,** and with it the local login form. It is the way in when Authentik is down or when an
update of Home Assistant breaks the integration. It is a separate account, not linked to anybody's Authentik login.

**After restoring a backup in Home Assistant, restart the pod.** The backup also brings back its own login configuration
and version of the integration, and only a new pod takes them from git again. ArgoCD shows `Synced` either way.

### First start

Once per volume. The login configuration and the air conditioner come from git and OpenBao by themselves; the steps below
are what only a person can do. Home Assistant accepts no login, Authentik's included, before a first local account
exists, and it answers every request through Traefik with 400 until Traefik is trusted. That 400 also keeps the rest of
the LAN from creating the owner account first.

1. Go around Traefik, and create the owner account at `http://localhost:8123`:

   ```bash
   kubectl --context admin@server1 -n home-assistant port-forward deploy/home-assistant 8123:8123
   ```

2. *Settings → System → Network → HTTP server → Reverse proxy*: turn on *Trust X-Forwarded-For*, add the trusted proxy
   `10.244.0.0/16` (the pod network, where Traefik's requests come from), then *Save and restart*. If the restart drops the
   port-forward, start it again.
3. Log in at the real address with the owner account, which proves that the setting is right, and press *Confirm* in the
   dialog *Confirm new HTTP server configuration*. **Not confirmed within 5 minutes, the setting is taken back.**
4. Add your user to the group `home-assistant-server1-production-admin` in Authentik, and only then log in through it.

**Never move this setting into `configuration.yaml`.** An `http:` block there is taken over only once, as the same
5-minute trial, and is ignored for good when nobody confirms it.

## Headlamp

Headlamp authorizes **nothing** itself. It forwards the id_token to kube-apiserver, and the API server
accepts or rejects it. So "Headlamp OIDC" is three pieces, one per layer, and all three must agree:

| Layer | Where | What |
|-------|-------|------|
| Authentik | `headlamp` entry in the matrix | one **public** client per cluster, callback `/oidc-callback` |
| kube-apiserver | `apiserver_oidc` in `iac/clusters/<cluster>/bootstrap/main.tf` | trusts **that cluster's** issuer only |
| Kubernetes RBAC | `gitops/k8s-manifests/<cluster>/headlamp/ClusterRoleBinding.headlamp-oidc.yaml` | `headlamp.admin/editor/reader` → `cluster-admin` / `edit` / `view` |

plus `config.oidc` in `gitops/helm-values/<cluster>/headlamp.yaml` for Headlamp itself.

The identity kube-apiserver builds: username `oidc:<authentik username>` (claim `sub`, prefixed so it can
never collide with a ServiceAccount), groups from the `roles` claim with **no** prefix. The bindings name
those claim values literally, so renaming a rung in the matrix renames a Kubernetes group.

**Public + PKCE, not confidential.** The chart omits `-oidc-client-secret` entirely when
`clientSecret` is empty, so there is no secret to wire from OpenBao to server1 or server2.

**extraArgs, not structured authentication.** Talos 1.13's schema rejects
`cluster.apiServer.authenticationConfig` as an unknown key (checked with a pinned v1.13.10 `talosctl`,
not the local 1.14 client). `--oidc-*` flags allow one issuer per apiserver, which is exactly the
topology. Revisit after the Talos 1.14 upgrade.

**Order matters, per cluster:** blueprint → apiserver → Headlamp values. Headlamp values landing before
the apiserver trusts the issuer means a 401 on every login.

### Traps

- **The issuer's trailing slash is load-bearing.** kube-apiserver compares `--oidc-issuer-url` to `iss`
  exactly. Check against the live document:
  `curl -s https://auth.irha.cz/application/o/headlamp-<cluster>-production/.well-known/openid-configuration`.
- **Set `callbackURL` explicitly.** Behind a proxy Headlamp derives it from `X-Forwarded-Proto`, and a
  derived `http://` fails Authentik's strict match.
- **Ask for `roles`.** It is not implied by `profile`; without it every login lands in no group and RBAC
  grants nothing.
- **"Modifications complete after 0s" does not mean staged.** The apply is async; kube-apiserver restarts
  after Terraform returns. And a genuinely staged change would also return instantly. Check the node.
- **The kube-apiserver mirror pod lies.** On Talos, `kubectl get pod kube-apiserver-… -o yaml` kept its
  old UID, a start time days old and no `--oidc` flags long after the restart. It cannot verify flags.

### Verifying

```bash
TC=iac/clusters/<cluster>/credentials/talosconfig; IP=<node ip>
# the flags the running apiserver was started with -- NOT the mirror pod
talosctl --talosconfig $TC -n $IP -e $IP get staticpods kube-apiserver -o yaml | grep -- --oidc
# the authenticator initialising
talosctl --talosconfig $TC -n $IP -e $IP logs -k kube-system/<apiserver pod>:kube-apiserver | grep 'OIDC:'
# RBAC, without any token
kubectl auth can-i delete pods -A --as=oidc:probe --as-group=headlamp.reader   # no
# after a real login: the API server's own record of who it was
talosctl --talosconfig $TC -n $IP -e $IP read /var/log/audit/kube/kube-apiserver.log | grep '"username":"oidc:'
```

In zsh, spell the `talosctl` flags out. Packing them into one variable (`T="--talosconfig … -n …"`)
passes a single argument, and every call fails silently with empty output.

## Adding an application

The skill `authentik-blueprints` has the procedure: add an entry to
[the matrix](../gitops/helm-values/server3/authentik-blueprints.yaml), push, wait until ArgoCD has synced and the worker has
applied the blueprint, then add users to the new groups in the UI. Two rules decide whether the result is safe:

**An application needs a role.** An Application with no policy binding is readable by **every** user, because Authentik
fails open there. The chart refuses to render one.

**No application may match accounts by email.** Many apps default to it. Two reasons it is the wrong key here:
`User.email` is `unique=False` in Authentik's schema, so two accounts may hold one address; and
the ban on users editing their own email is an Authentik *tenant default*, not something this
repo pins (the blueprint schema has no `authentik_tenants.tenant`, only
`authentik_tenants.domain`). Match on `preferred_username`, which is unique and is
already what `sub` carries.

The email and username fields still *render* on the account page. Presence is not editability: the
`default-user-settings` prompt stage carries a `validation_policies` entry that refuses the change
("Not allowed to change username."). Do not try to remove those fields — Authentik's own blueprint
manages that stage's field list and will restore them.

## Adding or changing a role

Add a rung to that application's `roles` list and point the rung above it at the new one. The chart:

- accepts a bare string (`- reader`) as a role with **no** parent
- emits `parents` on every role, `parents: []` included — otherwise deleting an `inherits:` line would
  leave the parentage on the instance forever
- renders parents **before** children, because `!KeyOf` resolves only against blueprint entries that
  have already been applied
- `fail`s the render on a dangling `inherits`, a self-inheriting role, a cycle (Authentik itself does
  not reject one), a duplicate role name, or a role entry with no `name`

Renaming a role is a **create plus an orphan**: the new group appears, the old one keeps its members
and its binding. Delete the old group in the UI and re-add its members.

## Removing an application

**Blueprints do not prune.** Removing an entry from the matrix stops *managing* its objects; it does not delete them. A
removed or renamed group keeps its members, its bindings and the access they grant until someone deletes it. On 2026-09-13, removing the IoT estate
from server2 left OAuth2 providers **with live credentials** behind, invisible to git.

**So a removal is two commits:** first `state: absent` on the entry and nothing else, then, once that has been applied, the
entry itself. The checklist is in the skill `authentik-blueprints`.

Keep `roles` and `environments` on the way out — they are how the chart knows which group names
and slugs to delete. The chart refuses an absent entry with no `roles` for exactly that reason,
and refuses a present client or device still naming an absent application in `accesses`.

The second commit is safe to delay: once the objects are gone, a deletion entry is a no-op on every later apply.

## Onboarding a household member

Invitation only. There is no registration link anywhere, and the operator never creates or sees
anyone's password.

1. **Create the invitation.** Authentik UI → Directory → Invitations → Create:

   | Field | Value |
   |---|---|
   | Flow | `homelab-enrollment` |
   | Single use | on |
   | Expires | ~7 days |
   | Custom attributes | *(leave empty)* |

   Nothing is required in custom attributes. The invitee chooses their own username at the form,
   and authentik rejects a taken one on the spot with "Username is already taken." — the field is
   typed `username`, which is what attaches that validator.

   You *may* prefill it with `{"username": "jana"}`: `fixed_data` is merged into the flow's
   `prompt_data`, and `Prompt.get_initial_value` prefers a matching key over the field's own
   initial value. That is a suggestion the invitee can edit, not a constraint.

2. **Send them the link**, over whatever chat you already use:

   ```
   https://auth.irha.cz/if/flow/homelab-enrollment/?itoken=<uuid>
   ```

   They choose a username, fill in their name, their own email and a password, and land signed in.

   Their username becomes `sub` in every token, the key Mealie matches accounts on, and the
   `oidc:<name>` string in Kubernetes audit logs. It is unique, and immutable afterwards — the
   tenant defaults refuse self-service changes — so a bad choice is an admin fix, not a user one.

   Two validators sit on that field, and both answer at the prompt rather than after it:

   | Rule | Message | Where it comes from |
   |---|---|---|
   | Not already taken | *Username is already taken.* | authentik's own, attached by `type: username` |
   | `[a-z][a-z0-9._-]{2,31}` — lowercase start, 3–32 chars, no spaces, capitals, `@` or `:` | *Username must be 3-32 characters: start with a lowercase letter…* | `homelab-enrollment-username-format`, an expression policy from the chart |
   | Not `ak-…` (authentik service accounts) or `system:…` (reserved by Kubernetes) | *…are reserved…* | the same policy |

   The shape rule is deliberately narrow because the string leaves Authentik and lands in systems
   with their own opinions. Change it in the `onboarding.usernamePattern` / `usernameMessage` values
   if it ever proves too tight.

3. **Grant access.** Add them to the application role groups they need — the same UI work every
   membership is. Landing in `household` grants nothing on its own: no application is bound to it.

**The invitation burns at the gate, not at the finish.** A single-use invitation is deleted the
moment the flow reaches its invitation stage, before the password prompt. If they abandon the form
halfway, the token is gone — issue another.

**The flow's URL is safe to be reachable.** Its first stage is the invitation stage with
`continue_flow_without_invitation: false`, so without a valid token it dead-ends: no account, no
disclosure. That is what makes this publishable along with the rest of `auth.irha.cz`.

### Recovery, when someone is locked out

There is deliberately **no "Forgot password?"** on the login page: the identification stage carries
no `recovery_flow`, so there is no public reset form to enumerate usernames with, and no SMTP to
run. The operator mints the link instead.

1. Authentik UI → Directory → Users → the user → **Create recovery link**.
2. Send it over the same channel as the invitation. It drops them straight into
   `homelab-recovery`, which asks for a new password twice and writes it.

Break-glass, when nobody can mint a link — an admin locked out of Authentik itself:

```bash
kubectl --context admin@server3 -n authentik exec -it deploy/authentik-worker -- ak changepassword <username>
```

**SMTP would replace step 1 with self-service** and is the documented upgrade, not a redesign.

Both flows are rendered by the blueprint chart from the `onboarding` block in
[`gitops/helm-values/server3/authentik-blueprints.yaml`](../gitops/helm-values/server3/authentik-blueprints.yaml),
into their own ConfigMap key — a separate `BlueprintInstance` from the applications graph, so a
failure in one cannot take the other down.

## The CI user `claude-ci`

The service account for agents that run in CI and read the knowledge bases through the MCP server.
It uses what people use: the client `knowledge-base-mcp-clients` and the endpoints
`mcp.irha.cz/kb/<id>`. Only the way to the token differs.

| | |
|---|---|
| Type | service account, created in the UI |
| Groups | `knowledge-base-mcp-clients-user` (the gate), `knowledge-base-development-server1-production-reader`, `knowledge-base-loxone-server1-production-reader` |
| Token | `client_credentials` with username and app password, 30 minutes, no refresh token: a longer run asks again |
| MFA | none, because no login flow runs |

**Why no MFA here, and MFA for the test users.** A user that tests a login page must go through it as a
person does, so `claude` and its siblings keep password and MFA. `claude-ci` only calls an API. A TOTP
code works once per 30 seconds and a rejected one counts toward the lockout, so parallel CI runs could
lock it out.

**Reader only.** These agents read text that strangers can post, and the app password is the whole
credential. What a tricked agent or a leak can do has to stay at reading. An agent that writes gets a
user of its own, used only where no public text is read.

### Setting it up

```
- [ ] Authentik → Directory → Users → New User → Service Account: username `claude-ci`, no group of
      its own. Note the expiry date: the default is 360 days, and CI stops working on that day.
- [ ] Copy the generated app password from the confirmation screen. Never into a file or a chat.
- [ ] Add it to the three groups above, nothing else.
```

To rotate: create a second app password for the user, **with an expiry date you set yourself**, hand it to
CI, then delete the old one. The 360 days come from the service account form only; a token made elsewhere
gets Authentik's default token duration, which is one day unless changed. To revoke: delete the app password or disable the user. A token already issued stays valid until it
expires.

### Verifying

```bash
# zsh. Prompts for the app password; prints the claims, never the token
read -rs "P?app password: " && curl -s https://auth.irha.cz/application/o/token/ \
  -d grant_type=client_credentials -d client_id=knowledge-base-mcp-clients -d username=claude-ci \
  --data-urlencode password@<(printf %s "$P") --data-urlencode "scope=openid profile email roles" |
  jq -r '.access_token // error(.error) | split(".")[1] | gsub("-";"+") | gsub("_";"/") | @base64d | fromjson | {iss, aud, roles}'; unset P
```

Want `iss` of `knowledge-base-mcp-clients`, both `knowledge-base-<id>-server1-production` in `aud`, and
exactly three roles: the two `.reader` roles and the client's gate role, `knowledge-base-mcp-clients.user`,
which opens nothing.

## The E2E test user

Three permanent users, kept apart by where they sign in and what they may open:

| User | Signs in from | Access |
|---|---|---|
| `claude` | the operator's machine | local, sandbox, and production where a test needs it |
| `claude-cloud` | Claude Code cloud sessions | `-local` applications only |
| `claude-norole` | both | no role anywhere, for negative tests |

`claude` is an ordinary Authentik user that coding agents log in as for end-to-end tests: a real
browser driven by Playwright, or curl against an API with a token from the flow executor. The login
recipe lives in the `verifying-auth-in-browser` skill in homelab-apps. Nothing on the login surface is
relaxed for it. Password, mandatory MFA and the reputation throttle apply exactly as to anyone else.

**Nobody types its credentials.** The password and the TOTP secret live in a local secret store on the
operator's machine. A helper there, outside this repo, reads them per run and hands username, password
and TOTP secret to the one Playwright or curl process doing the login. The agent's own shell never sees
them. The helper's header comment says how to seed or rotate them.

**Why a local store, not OpenBao.** OpenBao seals on every server3 reboot, and E2E should not stop with
it. The trade: the credentials exist on one machine, with no audit trail of reads.

**How the TOTP works.** Authentik generated the secret at enrolment and keeps one copy; the local store
holds the other. A code is `HMAC(secret, now / 30 s)`, computed independently on both sides, so no authenticator
app is involved unless the operator wants to log in as `claude` too (scan the same QR). Authentik
accepts each 30-second time step **once**:

- **Log in once per run** and reuse the result: Playwright's `storageState`, or the access token.
- A second login inside the same window is rejected, and the rejection counts toward the `-5`
  reputation lockout: 24 hours for `claude`. Unlock: § Unlocking someone who tripped it.

**Groups are per use case, assigned in the UI** like every human's. Sandbox and local role groups for
everyday tests. Production groups only for the applications a test must reach in production, at the
lowest role that test needs. **Never** `openbao-server3-production-*` (its reader rung reads every
secret), the proxy gates (`longhorn-*`, `hubble-*`, `traefik-*`), or Grafana and Headlamp admin.

### Setting it up

Once.

```
- [ ] Authentik → Directory → Users → Create: username `claude`, a fresh random password. Not
      `claude`: that one sits in old agent transcripts.
- [ ] Add it to the groups the tests need (above).
- [ ] Log in as `claude` in a private window. MFA enrolment starts: pick the authenticator app.
- [ ] Read the `otpauth://` link out of the QR code (`zbarimg -q --raw <screenshot>`, from
      `brew install zbar`) and keep its `secret=` value.
- [ ] Seed the local store: the helper's header comment.
- [ ] Finish enrolment with the code from `claude-e2e totp`, NOT from a phone app. Want `claude`
      in your app too? Scan the same QR afterwards.
- [ ] Verify below.
```

**Why the helper's code and not the phone's.** Only a code computed from the stored copy proves the
store holds *this* device's secret. On 2026-10-18 the QR changed between the screenshot and the phone
scan, so enrolment succeeded with the phone's secret while the stored copy was another. Every agent
login then passed the password and failed at MFA. Each failure costs reputation, so stop after one and compare
`claude-e2e totp` with the app: different codes mean re-enrol.

### Verifying

One real login as `claude` through the skill's Playwright recipe. That is the only check that covers
the password, the TOTP secret and the helper that delivers them.

### The cloud user `claude-cloud`

A cloud session runs on a machine of Anthropic's, off the home network. The agent starts the app there on
`localhost` and logs in through the app's `-local` client. Password, mandatory MFA and the reputation
throttle apply as for `claude`, and so does the same helper, which picks this user by itself there.

**Why not `claude`:** every command in a cloud session can read the credentials that session holds, also
while the agent works on text from a stranger. `claude` holds production groups. A leak of `claude-cloud`
opens nothing deployed. The two also share no lockout and no TOTP window.

**Group rule: role groups of `-local` applications only** (`qr-manager-local-reader`), at the lowest role
the test needs. Never a `-sandbox-` or `-production-` group, and none of those `claude` may not hold.

**Setting it up** is the checklist above with this username and two differences. The credentials are
entered for cloud sessions, not in the local store. The code that finishes the enrolment comes from
`claude-e2e totp` in a cloud session started **after** that. Keep the page with the QR code open
meanwhile: a reload can show another secret.

**Verifying:** one login from a cloud session to an app started there, through the skill's Playwright
recipe.

### The no-roles user `claude-norole`

`claude-norole` is for **negative tests**: proof that someone who can log in but holds no application
role is refused. `claude` cannot do this job, because its groups are assigned per use case and drift.
Everything else matches `claude`: password, mandatory MFA, the reputation throttle and the helper, which
selects it with a leading flag, also in a cloud session: `claude-e2e --user noroles run -- <cmd>`.

**Where the refusal happens** depends on the client the login goes through:

| Login through | Result for `claude-norole` |
|---|---|
| The application's own client | Authentik's *Permission denied*, from the application's role-group bindings. No token is issued and the app never sees the user |
| A shared `kind: client` application, as a member of its gate group | A token with no roles for the target API, which answers `403` |

**Group rule: client gate groups only.** A gate group decides who may hold a token and grants nothing at
any API: `knowledge-base-mcp-clients-user`, `knowledge-base-ui-user`, `postman-user`. Never a role group (`<slug>-reader`,
`-editor`, `-admin`, which become the `<app>.reader`, `.editor`, `.admin` claims), and never a proxy gate
(`longhorn-*`, `hubble-*`, `traefik-*`), which grants the UI itself. One role group and the negative
tests for that application prove nothing. Without the gate group the opposite happens: login stops at
Authentik and the app's `403` is never reached. A new shared client therefore needs `claude-norole`
added to its gate group, in the UI like every membership.

**Its own lockout counter.** The reputation score is keyed on the username, so `claude-norole` and
`claude` fail independently: five failures lock out only the user that failed, for 24 hours. Unlock it
with identifier `claude-norole` in § Unlocking someone who tripped it. Log in once per run, as for
`claude`.

#### Setting it up

Once.

```
- [ ] Authentik → Directory → Users → Create: username `claude-norole`, a fresh random password, not
      the username and not the password of `claude`.
- [ ] Add it to the client gate groups the tests need (above), and to no other group.
- [ ] Log in as `claude-norole` in a private window. MFA enrolment starts: pick the authenticator app.
- [ ] Read the `otpauth://` link out of the QR code (`zbarimg -q --raw <screenshot>`, from
      `brew install zbar`) and keep its `secret=` value.
- [ ] Seed the local store: the helper's header comment. Enter the same values for cloud sessions, here
      and at every rotation.
- [ ] Finish enrolment with the code from `claude-e2e --user noroles totp`, NOT from a phone app. Want
      `claude-norole` in your app too? Scan the same QR afterwards.
- [ ] Verify below.
```

The helper's code is the only proof that the store holds *this* device's secret, for the reason under
§ Setting it up above. If a login passes the password and fails at MFA, stop after one failure and
compare `claude-e2e --user noroles totp` with the app: different codes mean re-enrol.

#### Verifying

Wait for the next 30-second window after enrolment, then log in once through the skill's recipe with
`claude-e2e --user noroles run -- <cmd>` and assert the refusal from the table above.

## The login surface

Three protections on the authentication flow. They exist because
`auth.irha.cz` is meant to be published: on a LAN-only host none of them matter much, and the day
the name resolves from outside, all three do.

Configured from the `hardening` block in
[`gitops/helm-values/server3/authentik-blueprints.yaml`](../gitops/helm-values/server3/authentik-blueprints.yaml),
rendered into its own ConfigMap key — a separate `BlueprintInstance` from the applications graph and
from onboarding, so a failure in one cannot take the others down.

The flow:

```
order  10  default-authentication-identification
order  15  homelab-reputation-deny          <- added
order  20  default-authentication-password
order  30  default-authentication-mfa-validation
order 100  default-authentication-login
```

### No username enumeration

`show_matched_user` is **off**. It does *not* remove the avatar from the password screen — a common
misreading, because the screen looks unchanged at a glance. What it does
is set the pending-user identifier to **the literal string that was typed**, so the page echoes your input rather than
resolving it to the account's real username and display name. Type someone's email and you see the email back, not
who it belongs to.

**The other half of the oracle is `pretend_user_exists`, not `show_matched_user`.** With it `False`,
a username that does not exist raises "Failed to authenticate." at the identification stage while a
real one advances to the password prompt — enumeration in a single request, regardless of anything
else here. **Nothing in git pins it.** It is a model default (`True`) that no blueprint writes, upstream's included, so an
upgrade will not move it. The realistic way it flips is somebody toggling it in the admin UI.

The test that actually discriminates, and the one to re-run after an upgrade: submit a real username
and a made-up one in a private window. **The two screens must be indistinguishable.** A test account
whose username, email and display name are all the same string cannot show the difference — use one
where they differ, or type an email.

### Brute-force throttling

A reputation policy bound to a deny stage at order 15 — after identification, so the username is in
the flow context, and before the password is ever checked.

| Setting | Value | Why |
|---|---|---|
| `threshold` | `-5` | Five failed attempts for that username. Stops spraying; a household member fumbling twice notices nothing |
| `check_username` | `true` | Correct regardless of what the network path does to the source address |
| `check_ip` | **`false`** | Traefik sets no `forwardedHeaders.trustedIPs`. The moment traffic arrives through a reverse proxy every request carries *that proxy's* address, so IP-keyed scoring would have one bucket for the whole internet and the whole household — five bad guesses from anywhere would lock out everyone |

**Do not set `check_ip: true` before Traefik forwards a real client address**, and verify with an
access log line showing a genuine remote address rather than assuming.

**The cost of username-only keying, which is real and accepted:** a score keyed on the username is a
score an attacker can drive deliberately. Anyone who knows a username — `akadmin` needs no guessing —
fails five logins and denies that account until the score expires. `reputation.expiry` is **86400**,
so **24 hours**. Turning `show_matched_user` off hides usernames nobody already knows; it does not
protect the ones they do. The trade is worth it while spraying is the bigger risk, and it should be
revisited when a real client address makes `check_ip` usable.

#### Unlocking someone who tripped it

Symptom: *"Too many failed attempts. Try again later."* instead of a password prompt, and the person
insists they only got it wrong once or twice. Without this, they wait 24 hours.

```bash
# who is throttled, and how far under
kubectl --context admin@server3 -n authentik exec deploy/authentik-worker -- ak shell -c "
from authentik.policies.reputation.models import Reputation
print(list(Reputation.objects.values('identifier','ip','score')))
"

# clear ONE person (preferred -- leaves everyone else's score intact)
kubectl --context admin@server3 -n authentik exec deploy/authentik-worker -- ak shell -c "
from authentik.policies.reputation.models import Reputation
print(Reputation.objects.filter(identifier='<username>').delete())
"
```

A score at or below `-5` is denied; anything above it is fine. Scores also rise again on a
successful login, so clearing is only needed when someone is locked out now.

### MFA is mandatory

`not_configured_action: configure` on the shipped validation stage: **every account** is pushed into
enrolment at its next login and cannot skip. The operator is included — there is no SMTP here, so
the operator is also the only recovery path.

| | |
|---|---|
| Accepted at login | `webauthn`, `totp`, `static` |
| Offered at enrolment | passkey **or** authenticator app — the user chooses |
| Static recovery codes | **not** offered at enrolment, on purpose |

Static codes are deliberately out of the chooser: they are in `device_classes` so an enrolled code
satisfies a login, but a user forced into MFA must not be able to satisfy it with a printed sheet
and nothing else. Enrol them from **user settings → MFA Devices → Static tokens**, as break-glass,
once a real factor exists. That is the only path that creates them.

No authenticator stages are created by this chart. Authentik ships
`default-authenticator-{webauthn,totp,static}-setup`, each with a `configure_flow` — which is what
makes a stage reachable from user settings. A copy made locally would have none, so enrolment
outside the login flow would silently have nothing to offer while every check still passed.

> **The chooser must never be empty.** `AuthenticatorValidateStage.prepare_stages()` raises
> `CONFIGURATION_ERROR` and fails the stage when `configuration_stages` is empty, which under
> `configure` is **every login broken**, not one user inconvenienced. With exactly one entry it
> auto-selects and shows no choice. Two entries is the chooser.

#### Enrolling a passkey

User settings → **MFA Devices** → Add → WebAuthn. On a Mac the system sheet appears and Touch ID
completes it; the credential lands in iCloud Keychain and syncs to iPhone and iPad, so it is enrolled
once per person rather than once per device. The RP ID is the hostname the browser is on, so a
passkey enrolled against `auth.irha.cz` keeps working once that name resolves from outside.

**A passkey here is a second factor, not a replacement for the password** — password first, then
Touch ID. Passwordless login is a different change to the flow and is not configured.

#### Enrolling an authenticator app

Choose the authenticator-app option and a QR code appears. On iPhone: **Passwords** app → **+** →
*Set Up Verification Code* → *Scan QR Code*. On a Mac, the same via the setup key shown under the
QR. No third-party app is needed — this is built into iOS 18 / macOS 15 and later.

### After every Authentik upgrade

All three protections update objects **upstream also manages**, so an upgrade can revert a field
with nothing failing. This is the check:

```bash
kubectl --context admin@server3 -n authentik exec deploy/authentik-worker -- ak shell -c "
from authentik.stages.identification.models import IdentificationStage
from authentik.policies.reputation.models import ReputationPolicy
from authentik.stages.authenticator_validate.models import AuthenticatorValidateStage
from authentik.flows.models import Flow, FlowStageBinding
from authentik.policies.models import PolicyBinding
s = IdentificationStage.objects.get(name='default-authentication-identification')
print('show_matched_user  ', s.show_matched_user, '(want False)')
print('pretend_user_exists', s.pretend_user_exists, '(want True -- model default, not pinned)')
print('recovery_flow      ', s.recovery_flow, '(want None)')
p = ReputationPolicy.objects.get(name='homelab-reputation-login')
print('reputation         ', p.threshold, 'ip', p.check_ip, 'username', p.check_username)
b = FlowStageBinding.objects.get(target=Flow.objects.get(slug='default-authentication-flow'), order=15)
print('deny gate policies ', PolicyBinding.objects.filter(target=b).count(), '(MUST be >= 1)')
v = AuthenticatorValidateStage.objects.get(name='default-authentication-mfa-validation')
print('mfa enforce        ', v.not_configured_action, '(want configure)')
print('mfa chooser        ', [c.name for c in v.configuration_stages.all()], '(MUST NOT be empty)')
"
```

Two lines decide whether anyone can log in at all:

- **`deny gate policies` must be `>= 1`.** A deny stage with no policy bound to it runs
  unconditionally — that is every login refused at order 15.
- **`mfa chooser` must not be empty.** See the `CONFIGURATION_ERROR` note above.

The rule against [matching accounts by email](#adding-an-application) and Mealie's switched-off check rest on two tenant
defaults. Check them in the same go:

```bash
kubectl --context admin@server3 -n authentik exec deploy/authentik-worker -- ak shell -c "
from authentik.tenants.models import Tenant
from authentik.core.models import Group
t = Tenant.objects.first()
print('username', t.default_user_change_username, '| email', t.default_user_change_email)
print('group overrides:', [g.name for g in Group.objects.exclude(attributes={})
                           if any('can-change' in str(k) for k in g.attributes)])"
```

Expected: `username False | email False` and an empty override list. A group carrying
`goauthentik.io/user/can-change-username` or `…/can-change-email` set true re-opens self-service
editing for its members, which is what makes an identifier stop being one.

### Before changing the hardening or onboarding blueprint

Dry-run it through Authentik's own importer, which
catches what `helm unittest` cannot — a model path that does not exist, a field a serializer
rejects, and an `!Find` that does not resolve. It runs inside a transaction and rolls back:

```bash
export KEY=homelab-hardening.yaml   # or homelab-onboarding.yaml: the one you changed
helm template ab gitops/helm-charts/authentik-blueprints \
  -f gitops/helm-values/server3/authentik-blueprints.yaml \
  | yq -r '.data[strenv(KEY)]' > /tmp/h.yaml

kubectl --context admin@server3 -n authentik exec -i deploy/authentik-worker -- sh -c \
  'cat > /tmp/h.yaml && ak shell -c "
from authentik.blueprints.v1.importer import Importer
i = Importer.from_string(open(\"/tmp/h.yaml\").read())
valid, logs = i.validate()
print(\"VALID:\", valid)
for l in logs:
    if l.log_level in (\"warning\",\"error\"): print(\"  \", l.event)
"; rm -f /tmp/h.yaml' < /tmp/h.yaml
```

Expect `VALID: True` with no warnings. Anything less is a blueprint that would have failed silently
after the push, in a worker log nobody is watching.

**A blueprint entry must satisfy the serializer's cross-field validation, not only name the fields
it changes.** The importer updates with `partial=True`, so unmentioned fields keep their stored
values on save — but `IdentificationStageSerializer.validate()` reads `attrs.get("user_fields", [])`,
and a partial update's `attrs` holds only what the entry supplied. An entry naming `show_matched_user`
alone is rejected as *"When no user fields are selected, at least one source must be selected"*. That
is why `user_fields` is repeated in an entry that does not change it.

## Adding a social source

None is configured today (`Source.objects.all()` returns only `authentik-built-in`). When one is
added — Google, GitHub, anything — three settings decide whether it stays safe, and **the
new-source form defaults the other way on the first two**:

| Setting | Required value | Why |
|---|---|---|
| `enrollment_flow` | **unset** | With one set, anybody holding an account at that provider creates an account here. The role groups still gate every application, but an unbounded account directory is not worth having |
| `user_matching_mode` | **`identifier`** | `email_link` and `username_link` link a social identity to an existing user by an asserted attribute — the back door around every rule above |
| Linking | only from a signed-in user's settings page | A deliberate act by the account's owner, not a side effect of a login attempt |

Authentik ships `default-source-enrollment` and `default-source-authentication` wired to nothing,
and they are exactly what the form offers by default. Leaving enrollment blank is the whole point.

**What this buys:** password, Google, GitHub and anything later all resolve to **one** Authentik
user — one `User` row with N `UserSourceConnection` rows. Applications never learn which provider
was used; they see the same `sub`, the same `roles`, the same account.

**Social cannot be the first credential.** Gating social *enrollment* on an invitation would need
the flow's context to survive the OAuth round-trip, and the only thing that carries it is the
enterprise Source Stage (`/authentik/enterprise/stages/source/stage.py`); this instance is
unlicensed. So people enroll with a password and link social accounts afterwards.

## Where things live

| Thing | Path |
|-------|------|
| ArgoCD Application | [`gitops/argocd-manifests/server3/apps/identity/Authentik.yaml`](../gitops/argocd-manifests/server3/apps/identity/Authentik.yaml) |
| Chart values (Authentik itself) | [`gitops/helm-values/server3/authentik.yaml`](../gitops/helm-values/server3/authentik.yaml) |
| **Application / role matrix** | [`gitops/helm-values/server3/authentik-blueprints.yaml`](../gitops/helm-values/server3/authentik-blueprints.yaml) |
| Blueprint chart | [`gitops/helm-charts/authentik-blueprints/`](../gitops/helm-charts/authentik-blueprints/) |
| Secrets + HTTPRoute | [`gitops/k8s-manifests/server3/authentik/`](../gitops/k8s-manifests/server3/authentik/) |
| OpenBao KV path | `secret/server3/authentik` — see [secrets.md](secrets.md#server3authentik) |
| OpenBao side of OpenBao's OIDC login | [`iac/clusters/server3/vault-config/`](../iac/clusters/server3/vault-config/main.tf) — [quickstart.md](quickstart.md) |
