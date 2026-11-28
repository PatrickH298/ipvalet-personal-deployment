# ipvalet-personal-deployment

The [ip-valet](https://github.com/PatrickH298/ip-valet) stack for the ip-valet
VM: the API server, the SSO web client (sso-web), PostgreSQL, and an
[authentik](https://goauthentik.io/) proxy outpost, behind the Traefik +
CrowdSec ingress stack
([traefik-crowdsec](https://github.com/PatrickH298/traefik-crowdsec)).
authentik itself runs on its own VM
([authentik-server](https://github.com/PatrickH298/authentik-server)) at
<https://auth.holderhub.net>.

This repository is the deployed state. doco-cd on the VM polls `main` and
applies `compose.yml`; Renovate opens a pull request for every image update;
merging deploys it. The repository is **public**: it holds no secrets, and
must never hold one.

```
                       ┌──"edge-ipvalet-site"────► sso-web :8091 (site), :8092 (detection) ──"sso-egress"──► auth.holderhub.net
 internet ──► Traefik ─┤                             │
  + CrowdSec           │                          "sso-api"
  (ingress stack)      │                             ▼
                       ├──"edge-ipvalet-api"─────► API :8080  client API ◄── workers, clients (CA "ipvalet")
                       │   mTLS only                 │  :8081  admin API  ◄── dashboard, you (CA "ipvalet-admin")
                       │                             │
                       │                       Unix socket (no network)
                       │                             ▼
                       │                         PostgreSQL
                       │
                       └──"edge-ipvalet-outpost"─► authentik outpost :9000 ──"outpost-egress"──► auth.holderhub.net
```

## Endpoints

| URL | Serves | Who gets in |
| --- | --- | --- |
| <https://ip.holderhub.net> | sso-web, the registration site | People with an authentik session (forward auth through the outpost); the site then signs them in itself with OpenID Connect, without a second prompt |
| `https://ip.holderhub.net/outpost.goauthentik.io/` | The outpost's own sign-in callback and sign-out | Anyone: it is the way in |
| `https://ip4.holderhub.net`, `https://ip6.holderhub.net` | sso-web's address detection, one family each | Anyone, but it answers only with a token the signed-in site issued |
| `https://ip-api.holderhub.net` | The API: client and worker endpoints | Only clients presenting a certificate from ip-valet's client CA, `ipvalet` (Traefik refuses the TLS handshake otherwise), and then only with a client or worker key |
| `https://ip-admin.holderhub.net` | The admin API | Only clients presenting a certificate from the admin CA, `ipvalet-admin`, and then only with an admin key |

Each endpoint has its own CA, so a worker's certificate cannot even open a TLS
session to the admin API, nor an admin certificate to the client API
([Client certificates](#client-certificates)).

The five public names are one label under `holderhub.net`, so the ingress's
wildcard certificate covers them and they never appear one by one in
Certificate Transparency logs. To use other names, change them in
`compose.yml` (the routers' rules and sso-web's URLs), in authentik and in
DNS; the CI checks read them from `compose.yml`.

## Layout

| Path | What it is | Who changes it |
| --- | --- | --- |
| `compose.yml` | The file doco-cd deploys | Renovate (image digests and tags), you (everything else) |
| `ingress/compose.override.yaml` | The ingress stack's per-host override on this VM: the networks Traefik shares with each service | You; cloud-infra puts it in place ([below](#what-the-host-must-provide)) |
| `.doco-cd.yml` | doco-cd deployment settings: project name, compose file, timeout | You |
| `.github/workflows/ci.yml` | Lint, static checks, the outpost version check, and an end-to-end smoke test | You |
| `ci/` | The checks, the smoke test and its CI-only overrides, and the lint tools' pinned versions and hashes | You, Renovate |
| `renovate.json` | Renovate settings | You |

## Design

`compose.yml` starts from ip-valet's own example
(`deploy/compose.example.yaml` there). These differences are deliberate; keep
them when you port changes from it. `ci/check-compose.sh` fails on most of
them being undone.

| ip-valet's example | Here | Why |
| --- | --- | --- |
| `:main` image tags | Tag and digest, updated by Renovate | Reproducible, reviewable updates; merging is deploying |
| Named volumes | PostgreSQL's data bind-mounted at `/srv/ip-valet/postgres` on the data disk | Survives a VM rebuild. Nothing else holds state. |
| Secrets in the file or in `./secrets` | Files under `/srv/secrets/ip-valet/<service>/`, one directory per service, read through ip-valet's `*_FILE` variables and authentik's `file://` | Public repository; the only secret store is the host. Each container sees its own secrets and no others. No `.env`, no `${VAR}`. |
| A database password, twice | None to keep. PostgreSQL has no network at all (`network_mode: none`) and no TCP listener; the API connects over its Unix socket, in an in-memory volume only the two share, where the image allows a local connection without a password. The superuser password the image demands is random on every start and never stored. | Nothing can reach the database over a network, and there is no password to leak, rotate or lose |
| All ports published | None. Traefik reaches each service over a network it shares with that service alone | Nothing reaches ip-valet around TLS, CrowdSec and the WAF, and nobody can forge `X-Forwarded-For` |
| One default network | One network per pair of containers that talk, internal unless it is a service's own way out ([Networks](#networks)) | The API, the site and the outpost cannot reach one another except where they must; the API and PostgreSQL have no route out |
| Every peer's `X-Forwarded-For` believed | Only Traefik's fixed address on the service's own network | Otherwise any other container could claim any address, and sso-web registers the address it detects |
| Admin API on a published port | Through Traefik at `ip-admin.holderhub.net`, with a certificate from its own CA only; listening on the API's fixed address on `edge-ipvalet-api` only | Reachable from anywhere you hold the certificate, and from nothing on the VM but Traefik: not from sso-web |
| No dashboard, UniFi worker | Not here | The dashboard runs where you are, against the admin endpoint ([Administration](#administration)); the worker runs beside the firewall it manages and reaches the client endpoint, both over mTLS |
| Default privileges | Read-only root filesystems, every capability dropped (PostgreSQL keeps the five its entrypoint needs to drop to its own user), `no-new-privileges`, memory and process limits, rotated logs | Least privilege, as in the ingress stack |

ip-valet's images have no healthcheck command (they are distroless, with no
shell), so the API and sso-web have no healthcheck; PostgreSQL and the outpost
do. sso-web sets its own Content-Security-Policy, frame and referrer policies,
so it does not take the ingress's opt-in `secure-headers@file`, which would
overwrite them with weaker ones.

### Networks

| Network | Members | Internal | Carries |
| --- | --- | --- | --- |
| `edge-ipvalet-api` | Traefik (`172.30.250.2`), API (`172.30.250.3`) | yes | Requests to the API's client listener and its admin listener |
| `edge-ipvalet-site` | Traefik (`172.30.251.2`), sso-web | yes | Requests to the site and the detection hosts |
| `edge-ipvalet-outpost` | Traefik (`172.30.252.2`), outpost | yes | Forward-auth checks and the outpost's own pages |
| `ip-valet_sso-api` | sso-web, API | yes | sso-web's API calls, to `http://api:8080` |
| `ip-valet_sso-egress` | sso-web | no | sso-web to authentik (OpenID Connect) |
| `ip-valet_outpost-egress` | outpost | no | The outpost to authentik (API and websocket) |
| none | PostgreSQL | | Its socket, shared with the API through the `postgres-socket` volume |

The three `edge-ipvalet-*` networks belong to the ingress stack, which creates
them from `ingress/compose.override.yaml`. No ip-valet container is on the
shared `edge` network.

## What the host must provide

The host bootstrap (cloud-infra) owns these; nothing here can do them:

- **`/srv` mounted from the data disk** before Docker starts. PostgreSQL's
  data and the secrets live there, and the disk outlives VM rebuilds.
- **The ingress stack running first**, with:
  - `ingress/compose.override.yaml` from this repository as its
    `compose.override.yaml`, and listed last in its `COMPOSE_FILE`
    (`compose.yaml:overlays/acme-dns-cloudflare.yaml:compose.override.yaml`).
    The ingress's AWS guide passes such a file as `compose_override`; take it
    from this repository at a pinned commit rather than keeping a copy that can
    drift.
  - The wildcard overlay with `ACME_DNS_DOMAIN=holderhub.net`.
  - `MTLS_CLIENT_CAS=ipvalet ipvalet-admin` and the two CA certificates as
    `traefik/client-ca/ipvalet.pem` and `traefik/client-ca/ipvalet-admin.pem`
    (`mtls_client_cas = { ipvalet = ..., ipvalet-admin = ... }` in the
    ingress's AWS guide). [Client certificates](#client-certificates) explains
    the CAs.
- **doco-cd** polling this repository's `main`. It needs nothing mounted for
  this stack: `compose.yml` reads no env file, and Docker resolves the bind
  mounts on the host.
- **DNS** (Terraform in cloud-infra, Cloudflare, grey cloud):

  | Name | Records |
  | --- | --- |
  | `ip.holderhub.net` | A and AAAA |
  | `ip-api.holderhub.net` | A and AAAA |
  | `ip-admin.holderhub.net` | A and AAAA |
  | `ip4.holderhub.net` | **A only** |
  | `ip6.holderhub.net` | **AAAA only** |

  The detection hosts work only with exactly one family each: that is how the
  site finds the address of the family the browser did not use. The VM must
  answer on IPv6.
- **Docker 28+ and Compose 2.30+** (`start_interval`, `create_host_path`).

Docker publishes no port for this stack, so the Lightsail firewall needs
nothing beyond the ingress's 80 and 443.

## Secrets: `/srv/secrets/ip-valet`

The only secret store. On the data disk, never in this repository or in
Terraform `user_data`. One directory per service, mounted read-only into that
service alone, owned by the user that service runs as:

| File | Owner | What it is | Where it comes from |
| --- | --- | --- | --- |
| `sso-web/api-key` | 65532 | sso-web's ip-valet client key | ip-valet's admin API ([First deploy](#first-deploy), step 4) |
| `sso-web/oidc-client-secret` | 65532 | The client secret of authentik's OAuth2 provider for ip-valet | authentik (step 1) |
| `outpost/token` | 1000 | The outpost's token | authentik (step 1) |

There is no database password ([Design](#design)). Directories are mode 0500
and files 0400. Docker never creates them (`create_host_path: false`): until a
service's directory exists, Compose does not create that service, and doco-cd
retries on its next poll.

Each value can be issued again where it came from, so a lost file costs a few
clicks; keeping copies in your password manager saves them on a restore.
Values must end with at most one newline.

## First deploy

### 1. authentik

In authentik's admin interface at <https://auth.holderhub.net/if/admin/>. The
smoke test does the same through authentik's API, so these steps are tested.

1. **Groups** (Directory → Groups): those sso-web's rules name in
   `compose.yml`, `ip-valet-users` and `ip-valet-admins`, with their members.
   Names are compared exactly.
2. **The site's sign-in**: Applications → Applications → **Create with
   provider**:
   - Application: name `ip-valet`, slug **`ip-valet`** (it is part of the
     issuer URL in `compose.yml`).
   - Provider: **OAuth2/OpenID Provider**, authorization flow
     `default-provider-authorization-implicit-consent`, client type
     *Confidential*, client ID **`ip-valet`** (replace the generated one),
     grant type *Authorization code* (authentik refuses sign-in with
     `invalid_request` without it), redirect URI *Strict*
     `https://ip.holderhub.net/auth/callback`, signing
     key *authentik Self-signed Certificate* (required: sso-web refuses tokens
     signed with the client secret), no encryption key, the default `openid`,
     `email` and `profile` scope mappings.
   - Keep the **client secret**, for `sso-web/oidc-client-secret`.
   - ip-valet's guide explains each setting:
     [clients/sso-web/docs/authentik.md](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/docs/authentik.md).
3. **Forward auth**: Applications → Applications → **Create with provider**:
   - Application: name `ip-valet (forward auth)`, slug
     `ip-valet-forward-auth`, launch URL `blank://blank`, so only one ip-valet
     tile shows in people's library.
   - Provider: **Proxy Provider**, *Forward auth (single application)*,
     external host `https://ip.holderhub.net`, authorization flow
     `default-provider-authorization-implicit-consent`.
4. **Who may use it**: on each of the two applications' *Policy / Group / User
   Bindings*, bind `ip-valet-users` and `ip-valet-admins`. Without bindings
   every authentik user passes forward auth (sso-web would still turn away
   anyone its rules do not take).
5. **The outpost**: Applications → Outposts → Create: name `ip-valet`, type
   *Proxy*, integration *none* (deployed by hand: this repository), the
   application `ip-valet (forward auth)`. In its advanced settings, set
   `authentik_host: https://auth.holderhub.net/`. Save, then **View Deployment
   Info**: keep the token (`AUTHENTIK_TOKEN`), for `outpost/token`.

### 2. The outpost's secret

On the VM. `read -rs` keeps the value out of your shell history and off the
screen:

```bash
sudo install -d -m 0711 /srv/secrets/ip-valet
```

```bash
sudo install -d -m 0500 -o 1000 -g 1000 /srv/secrets/ip-valet/outpost
```

```bash
read -rsp 'Outpost token: ' v; echo; printf '%s\n' "$v" | sudo install -m 0400 -o 1000 -g 1000 /dev/stdin /srv/secrets/ip-valet/outpost/token; unset v
```

### 3. doco-cd's first deploy

doco-cd starts PostgreSQL, the API and the outpost. sso-web waits for its
secrets directory (step 5): until it exists, Compose cannot create sso-web,
the deployment fails for it, and doco-cd tries again on its next poll. Check:

```bash
docker ps --filter label=com.docker.compose.project=ip-valet --format 'table {{.Names}}\t{{.Status}}'
```

`ip-valet-postgres-1` and `ip-valet-authentik-outpost-1` healthy,
`ip-valet-api-1` up. The outpost shows as connected under Applications →
Outposts in authentik.

### 4. ip-valet: an admin key, a realm, a worker and sso-web's client

Create an admin key for yourself. It is printed once: keep it in your password
manager.

```bash
docker exec ip-valet-api-1 ipvalet-api create-admin-key --name bootstrap --expires 90d
```

Then, on your machine, with your admin client certificate
([Client certificates](#client-certificates)):

```bash
read -rsp 'Admin key: ' ADMIN_KEY; echo
```

```bash
api() { curl -sS --fail-with-body --cert admin.pem --key admin.key -H "Authorization: Bearer $ADMIN_KEY" -H 'Content-Type: application/json' "https://ip-admin.holderhub.net$@"; }
```

The realm sso-web's rules name (`home` in `compose.yml`), a worker subscribed
to it (an entry no worker would apply is refused), and a client for sso-web
bound to it:

```bash
api /v1/admin/realms -d '{"name": "home"}'
```

```bash
WORKER_ID=$(api /v1/admin/workers -d '{"name": "unifi-home", "label": "UniFi at home", "ipv4": true, "ipv6": true}' | jq -r .id)
```

```bash
api "/v1/admin/workers/$WORKER_ID/subscriptions" -d '{"realm": "home", "user": "*", "group": "*"}'
```

```bash
CLIENT_ID=$(api /v1/admin/clients -d '{"name": "sso-web", "realms": ["home"]}' | jq -r .id)
```

sso-web's key, printed once:

```bash
api /v1/admin/keys -d "{\"kind\": \"client\", \"client_id\": \"$CLIENT_ID\", \"name\": \"sso-web\"}" | jq -r .key
```

The dashboard does the same with forms, if you prefer
([Administration](#administration)). The worker's own key comes from its
page there, or `{"kind": "worker", "worker_id": ...}`.

### 5. sso-web's secrets

On the VM:

```bash
sudo install -d -m 0500 -o 65532 -g 65532 /srv/secrets/ip-valet/sso-web
```

```bash
read -rsp 'sso-web client key: ' v; echo; printf '%s\n' "$v" | sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/sso-web/api-key; unset v
```

```bash
read -rsp 'OIDC client secret: ' v; echo; printf '%s\n' "$v" | sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/sso-web/oidc-client-secret; unset v
```

doco-cd creates sso-web on its next poll. Then check it: the configuration,
authentik, the key and every realm the rules name.

```bash
docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

### 6. Try it

Open <https://ip.holderhub.net>: authentik asks you to sign in, then the site
shows your addresses. Point the UniFi worker at the API next
([Client certificates](#client-certificates)).

## Administration

The admin API is at `https://ip-admin.holderhub.net`, behind two locks: a
client certificate from the admin CA, checked by Traefik before any request
exists, and an admin key, checked by the API. Use it with `curl` (as in
[First deploy](#first-deploy)) or from the admin dashboard, running where you
are, with its own certificate and key. For example, with the dashboard's
certificate, key and admin key in `~/.ipvalet/dashboard/`:

```bash
docker run --rm -p 127.0.0.1:8090:8090 -e IPVALET_DASHBOARD_API_URL=https://ip-admin.holderhub.net -e IPVALET_DASHBOARD_API_CLIENT_CERT_FILE=/certs/client.crt -e IPVALET_DASHBOARD_API_CLIENT_KEY_FILE=/certs/client.key -e IPVALET_DASHBOARD_API_KEY_FILE=/certs/api-key -v "$HOME/.ipvalet/dashboard:/certs:ro" -v ipvalet-dashboard:/data ghcr.io/patrickh298/ip-valet-dashboard:main
```

The dashboard reloads a renewed certificate from the mounted directory without
a restart. Give it its own admin key, with an expiry, so its changes show as
its own in the audit log and it can be revoked alone.

**When the ingress is down:** on the VM itself, the admin listener answers at
`http://172.30.250.3:8081` without a certificate (the VM reaches its internal
networks; nothing outside it does). An SSH tunnel brings it to your machine:
`ssh -N -L 8081:172.30.250.3:8081 admin@<ip-valet VM>`, then
`http://localhost:8081`. Admin keys from
`create-admin-key` can expire (`--expires`); the dashboard's overview lists
keys about to.

## Client certificates

Two CAs, one per endpoint:

| CA (endpoint name) | Opens | Certificates for |
| --- | --- | --- |
| `ipvalet` | `https://ip-api.holderhub.net`, the client and worker API | Each worker and client elsewhere, such as the UniFi worker beside the firewall |
| `ipvalet-admin` | `https://ip-admin.holderhub.net`, the admin API | You (for `curl`) and each dashboard |

Each is a second lock in front of an API key: Traefik checks the certificate
before any request exists, the API checks the key. A certificate cannot be
revoked (Traefik checks no revocation lists), so keep them short-lived; a key
can be revoked on its own, in the dashboard. Separate CAs mean a certificate
copied off a worker never reaches the admin API, even with a stolen admin key.

The CAs and certificates are made exactly as in the ingress stack's
[operations guide](https://github.com/PatrickH298/traefik-crowdsec/blob/main/docs/operations.md#client-certificate-mtls-endpoints),
once with the endpoint name `ipvalet` and once with `ipvalet-admin`:

1. **Each CA**, on your own machine, never on a VM: `<name>-ca.key` (keep it
   offline) and `<name>.pem`, which goes to the ingress host
   (`mtls_client_cas` in cloud-infra). A certificate, not a key: public.
2. **Per worker, dashboard or person**: the client makes its key and a
   request; you sign it for 30 days with the right CA.
3. **The worker**: `IPVALET_UNIFI_API_URL=https://ip-api.holderhub.net`,
   `IPVALET_UNIFI_API_CLIENT_CERT_FILE` and `IPVALET_UNIFI_API_CLIENT_KEY_FILE`
   pointing at the certificate and key, in a mounted directory so renewals load
   without a restart. No CA setting: the server certificate is Let's
   Encrypt's. ip-valet's
   [deployment guide](https://github.com/PatrickH298/ip-valet/blob/main/deploy/README.md#mutual-tls-to-the-api)
   has the details.

Check from the worker's machine:

```bash
curl --cert client.pem --key client.key https://ip-api.holderhub.net/healthz
```

Without a certificate the handshake fails (`alert certificate required`), and
with the other endpoint's certificate too (`alert unknown ca`); the ingress
guide's table explains the other alerts. sso-web needs none: it calls the
client API directly over `sso-api`, inside the VM.

## State and backups

| Path on the VM | Holds | Backup |
| --- | --- | --- |
| `/srv/ip-valet/postgres` | Raw PostgreSQL data | Excluded: the database is backed up with `pg_dump` instead |
| `/srv/secrets/ip-valet` | Secrets | Password manager, or issue them again ([Secrets](#secrets-srvsecretsip-valet)) |

Nothing else holds state: the outpost's and sso-web's sessions are in memory
and end with the container (people pass through authentik again, without a
prompt while their authentik session lasts). Workers remove expired addresses
on their own, so an outage of this VM leaves no expired access in place.

For borgmatic on the host (in cloud-infra's configuration):

```yaml
postgresql_databases:
  - name: ipvalet
    username: ipvalet
    pg_dump_command: docker exec ip-valet-postgres-1 pg_dump
    pg_restore_command: docker exec -i ip-valet-postgres-1 pg_restore
    psql_command: docker exec -i ip-valet-postgres-1 psql
```

Over the socket inside the container: no password, no published port. The
smoke test runs the same `pg_dump`.

**Restoring onto an empty data disk:** stop doco-cd (`docker stop doco-cd`),
put the secrets back, start PostgreSQL alone, restore, then start the rest and
doco-cd:

```bash
curl -fsSLo /tmp/ip-valet-compose.yml https://raw.githubusercontent.com/PatrickH298/ipvalet-personal-deployment/main/compose.yml
```

```bash
docker compose -f /tmp/ip-valet-compose.yml up -d --wait postgres
```

```bash
borgmatic restore --archive latest
```

```bash
docker compose -f /tmp/ip-valet-compose.yml up -d --wait && docker start doco-cd
```

The same project name as doco-cd's (`ip-valet`), so doco-cd adopts the
containers. The API must not start on an empty database first: it would apply
its migrations, and the restore would then collide with them.

## Updates

Renovate opens a pull request for every image update. Nothing merges itself:
merging deploys, through doco-cd, within its polling interval.

| Pull request | What it is | Before merging |
| --- | --- | --- |
| **ip-valet images** | New digests of `ip-valet-api:main` and `ip-valet-sso-web:main`, together. ip-valet publishes no releases yet: its images follow its main branch, rebuilt on every change and weekly. | Read the ip-valet commits since the last update, especially API or configuration changes; check the smoke test |
| **authentik outpost** | `ghcr.io/goauthentik/proxy`, patches for the running line apart from the next line, as in authentik-server | Merge authentik-server's update first. The *authentik outpost version* check fails while the outpost would be newer than authentik on its VM: re-run it once authentik is updated. |
| **postgres** | New digests of `postgres:18-alpine` (minor versions and image fixes). Majors never come this way ([below](#postgresql-major-upgrades)). | Check the smoke test |
| **CI tooling** | Actions and lint tools | Nothing to deploy |

The smoke test runs every pull request end to end, against the ingress stack
and authentik as their main branches are now: a broken ip-valet image, an
outpost authentik refuses or a label Traefik misreads fails it.

After merging, for the API and sso-web:

```bash
docker logs --tail 50 ip-valet-api-1
```

```bash
docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

**When ip-valet publishes releases**, change the images from `:main` to the
release tags (`ghcr.io/patrickh298/ip-valet-api:<version>@sha256:...`), and
drop the grouping rule in `renovate.json` if the components are then
versioned apart.

### PostgreSQL major upgrades

Renovate never proposes them: a major upgrade needs a dump and restore, never a
plain image bump. Take a fresh `pg_dump`, stop the stack, move
`/srv/ip-valet/postgres` aside, change the image in a pull request, start
PostgreSQL alone on the empty directory, restore, then start the rest.

## Day to day

doco-cd owns the deployment: change things through pull requests. On the VM,
for looking:

```bash
docker logs --tail 100 ip-valet-api-1
```

```bash
docker logs --tail 100 ip-valet-sso-web-1
```

```bash
docker logs --tail 100 ip-valet-authentik-outpost-1
```

```bash
docker stats --no-stream $(docker ps -q --filter label=com.docker.compose.project=ip-valet)
```

**Replacing a secret:** write the new file as in [First deploy](#first-deploy)
(`install` replaces it), then restart the one service:

```bash
docker restart ip-valet-sso-web-1
```

**Who may register what** is sso-web's rules (`IPVALET_SSO_RULE_*` in
`compose.yml`): authentik groups to ip-valet realms, lifetimes and manual
entry. ip-valet's
[sso-web README](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/README.md#rules)
explains them. A realm a rule names needs a worker subscribed to it, and
sso-web's client must be bound to it.

## CI

`ci.yml` runs on every pull request and on `main`:

- **Lint**: yamllint, shellcheck, actionlint and zizmor.
- **Compose config** (`ci/check-compose.sh`): static checks of `compose.yml`
  and `ingress/compose.override.yaml` against [Design](#design), in seconds
  and without starting anything: images pinned by digest; no interpolation; no
  published ports; state and secrets only under `/srv`, secrets read-only, per
  service, never created by Docker; read-only, no capabilities and
  `no-new-privileges` everywhere; PostgreSQL without a network; no network
  shared by more than two services, all internal but each service's own way
  out, none for the API; each service's trusted proxy equal to Traefik's
  address on its network in the ingress override; the admin listener on the
  API's fixed address on Traefik's network only; every router to the API
  requiring the client certificate of its listener's own CA, and every site
  router going through authentik. It names the exact key that breaks a
  rule.
- **authentik outpost version** (`ci/check-outpost-version.sh`): the outpost is
  not newer than authentik as authentik-server's `main` deploys it.
- **Smoke test** (`ci/smoke-test.sh`): starts the ingress stack with
  `ingress/compose.override.yaml`, authentik from authentik-server, and this
  stack, on a runner with test certificates and throwaway secrets, and
  configures authentik and ip-valet as in [First deploy](#first-deploy). Then
  checks: every container running, read-only, without capabilities or root;
  each network's members exactly as in [Networks](#networks); PostgreSQL with
  no network and the API with no route out; the admin API out of reach from
  sso-web's network; the client API and the admin API through Traefik each
  with its own CA's certificate only, refused without one, with the other's
  or with a third CA's; ip-valet set up through the admin endpoint; a worker
  reading its desired state through the client endpoint; the site redirecting to authentik
  without a session; the detection hosts reachable without one; a full sign-in
  through authentik, forward auth and sso-web's OpenID Connect; a registration
  reaching the API; client addresses believed from Traefik only; `pg_dump`
  working; and a second start (as doco-cd does on every deploy) recreating
  nothing. `ci/compose.smoke.yaml` is its only change to `compose.yml`: there,
  authentik is on the same machine.

`Lint`, `Compose config`, `authentik outpost version` and `Smoke test` work as
required status checks. Actions are pinned by commit SHA and the lint tools by
hash; Renovate keeps them current in one grouped pull request.

To run the smoke test elsewhere, on a disposable machine only:
`CI=true ci/smoke-test.sh`, with `SMOKE_SANDBOX=true` where there is no IPv6 or
no access to the CrowdSec hub (`ci/sandbox/`).
