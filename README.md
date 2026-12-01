# ipvalet-personal-deployment

The [ip-valet](https://github.com/PatrickH298/ip-valet) stack for the ip-valet
VM: the API server, the SSO web client (sso-web), PostgreSQL, and an
[authentik](https://goauthentik.io/) proxy outpost, behind the Traefik +
CrowdSec ingress stack
([traefik-crowdsec](https://github.com/PatrickH298/traefik-crowdsec)).
authentik itself runs on its own VM
([authentik-server](https://github.com/PatrickH298/authentik-server)) at
<https://auth.holderhub.net>.

This repository is the deployed state. stack-sync on the VM
([cloud-infra](https://github.com/PatrickH298/cloud-infra)) fetches `main`
every 3 minutes and applies `compose.yml`; Renovate opens a pull request for every image update;
merging deploys it. The repository is **public**: it holds no secrets, and
must never hold one. Who may register what (sso-web's rules) lives on the VM's
data disk too ([Rules](#rules)).

```
                       ┌──"edge-ipvalet-site"────► sso-web :8091 (site), :8092 (detection) ──"sso-egress"──► auth.holderhub.net
 internet ──► Traefik ─┤                             │
  + CrowdSec           │                          "sso-api"
  (ingress stack)      │                             ▼
                       ├──"edge-ipvalet-api"─────► API :8080 ◄── workers, clients; dashboard, you (/v1/admin/)
                       │   mTLS only (CA ipvalet)    │
                       │                             │
                       │                           "db"
                       │                             ▼
                       │                         PostgreSQL
                       │
                       └──"edge-ipvalet-outpost"─► authentik outpost :9000 ──"outpost-egress"──► auth.holderhub.net
```

## Endpoints

| URL | Serves | Who gets in |
| --- | --- | --- |
| <https://bytebandit.holderhub.net> | sso-web, the registration site | People with an authentik session (forward auth through the outpost); the site then signs them in itself with OpenID Connect, without a second prompt |
| `https://bytebandit.holderhub.net/outpost.goauthentik.io/` | The outpost's own sign-in callback and sign-out | Anyone: it is the way in |
| `https://ipv4-detect.holderhub.net`, `https://ipv6-detect.holderhub.net` | sso-web's address detection, one family each | Anyone, but it answers only with a token the signed-in site issued |
| `https://ipvalet-api.holderhub.net` | The API: the client and worker APIs, and under `/v1/admin/` the admin API; no metrics | Only clients presenting a certificate from ip-valet's client CA (Traefik refuses the TLS handshake otherwise), and then only with a key of the right kind: client or worker keys for the client and worker APIs, admin keys for the admin API |

The four names are one label under `holderhub.net`, so the ingress's wildcard
certificate covers them and they never appear one by one in Certificate
Transparency logs. To use other names, change them in `compose.yml` (the
routers' rules and sso-web's URLs), in authentik and in DNS; the CI checks read
them from `compose.yml`.

## Layout

| Path | What it is | Who changes it |
| --- | --- | --- |
| `compose.yml` | The file stack-sync deploys | Renovate (image digests and tags), you (everything else) |
| `ingress/compose.override.yaml` | The ingress stack's per-host override on this VM: the networks Traefik shares with each service | You; cloud-infra puts it in place ([below](#what-the-host-must-provide)) |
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
| Secrets in the file or in `./secrets` | Files under `/srv/secrets/ip-valet/<service>/`, one directory per service, read through ip-valet's `*_FILE` variables, PostgreSQL's `POSTGRES_PASSWORD_FILE` and authentik's `file://` | Public repository; the only secret store is the host. Each container sees its own secrets and no others. No `.env`, no `${VAR}`. |
| sso-web's rules in the file | In `/srv/ip-valet/config/sso-web/rules.conf` on the data disk, mounted read-only (`IPVALET_SSO_RULES_FILE`) | Who may register what stays out of the public repository, and survives a rebuild of the VM ([Rules](#rules)) |
| One network for everything | PostgreSQL on the internal `db` network, which only the API shares, with a password | Nothing else can reach the database, and it has no route out |
| All ports published | None. Traefik reaches each service over a network it shares with that service alone | Nothing reaches ip-valet around TLS, CrowdSec and the WAF, and nobody can forge `X-Forwarded-For` |
| One default network | One network per pair of containers that talk, internal unless it is a service's own way out ([Networks](#networks)) | The API, the site, the outpost and the database cannot reach one another except where they must; the API and PostgreSQL have no route out |
| Every peer's `X-Forwarded-For` believed | Only Traefik's fixed address on the service's own network | Otherwise any other container could claim any address, and sso-web registers the address it detects |
| The API's port published | No port published for any service; the API, admin API (`/v1/admin/`) included, only through Traefik, with a client certificate; `IPVALET_METRICS=false` | Reachable from anywhere you hold a certificate, and then only as far as your key goes: admin keys for the admin API. Without the ingress, nothing outside reaches the API or the site, a dashboard or client included: only a container attached to their Docker networks could. Metrics need no key, and nothing scrapes them. |
| No dashboard, UniFi worker | Not here | The dashboard runs where you are ([Administration](#administration)); the worker runs beside the firewall it manages; both reach the API over mTLS |
| Default privileges | Read-only root filesystems, every capability dropped (PostgreSQL keeps the five its entrypoint needs to drop to its own user), `no-new-privileges`, memory and process limits, rotated logs | Least privilege, as in the ingress stack |

Every container has a healthcheck: the images' own for the API (`/readyz`,
which needs the database too), sso-web (`/healthz`) and the outpost, and
`pg_isready` for PostgreSQL. sso-web starts once the API is healthy. Traefik
routes only to healthy containers: while one starts, or turns unhealthy (the
API without its database, for example), its host names answer 404. sso-web
sets its own Content-Security-Policy, frame and referrer policies,
so it does not take the ingress's opt-in `secure-headers@file`, which would
overwrite them with weaker ones.

### Networks

| Network | Members | Internal | Carries |
| --- | --- | --- | --- |
| `edge-ipvalet-api` | Traefik (`172.30.250.2`), API | yes | Requests to the API |
| `edge-ipvalet-site` | Traefik (`172.30.251.2`), sso-web | yes | Requests to the site and the detection hosts |
| `edge-ipvalet-outpost` | Traefik (`172.30.252.2`), outpost | yes | Forward-auth checks and the outpost's own pages |
| `ip-valet_db` | API, PostgreSQL | yes | The API's database connection, to `postgres:5432` |
| `ip-valet_sso-api` | sso-web, API | yes | sso-web's API calls, to `http://api:8080`, with its client key (the admin API refuses it) |
| `ip-valet_sso-egress` | sso-web | no | sso-web to authentik (OpenID Connect) |
| `ip-valet_outpost-egress` | outpost | no | The outpost to authentik (API and websocket) |

The three `edge-ipvalet-*` networks belong to the ingress stack, which creates
them from `ingress/compose.override.yaml`. No ip-valet container is on the
shared `edge` network.

## What the host must provide

cloud-infra (its host bootstrap and stack-sync, `hosts/ip-valet/` there)
owns these; nothing here can do them:

- **`/srv` mounted from the data disk** before Docker starts. PostgreSQL's
  data, the secrets and sso-web's rules live there, and the disk outlives VM
  rebuilds.
- **The ingress stack running first**, with:
  - `ingress/compose.override.yaml` from this repository as its
    `compose.override.yaml`, and listed last in its `COMPOSE_FILE`
    (`compose.yaml:overlays/acme-dns-cloudflare.yaml:compose.override.yaml`).
    stack-sync copies it from its checkout of this repository on every run,
    so the ingress always has the networks of the `compose.yml` it deploys,
    and redeploys the ingress first when they change.
  - The wildcard overlay with `ACME_DNS_DOMAIN=holderhub.net`.
  - `MTLS_CLIENT_CAS=ipvalet` and ip-valet's client CA certificate as
    `traefik/client-ca/ipvalet.pem` (cloud-infra's README, "ip-valet's client
    CA"). [Client certificates](#client-certificates) explains the CA.
- **stack-sync** deploying this repository's `main`, after the ingress
  (cloud-infra's `hosts/ip-valet/stacks.json`). `compose.yml` reads no env
  file; Docker resolves the bind mounts, the rules and secrets included, on
  the host.
- **DNS** (Terraform in cloud-infra, Cloudflare, grey cloud):

  | Name | Records |
  | --- | --- |
  | `bytebandit.holderhub.net` | A and AAAA |
  | `ipvalet-api.holderhub.net` | A and AAAA |
  | `ipv4-detect.holderhub.net` | **A only** |
  | `ipv6-detect.holderhub.net` | **AAAA only** |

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
| `postgres/password` | 70 | The database password | Generated once ([First deploy](#first-deploy), step 2) |
| `api/database-url` | 65532 | `postgres://ipvalet:<the same password>@postgres:5432/ipvalet?sslmode=disable` | Generated with it |
| `sso-web/api-key` | 65532 | sso-web's ip-valet client key | ip-valet's admin API (step 4) |
| `sso-web/oidc-client-secret` | 65532 | The client secret of authentik's OAuth2 provider for ip-valet | authentik (step 1) |
| `outpost/token` | 1000 | The outpost's token | authentik (step 1) |

Directories are mode 0500 and files 0400. Docker never creates them
(`create_host_path: false`): until a service's directory exists, Compose does
not create that service, and stack-sync retries on its next run (every
3 minutes).

**The database password** is set when PostgreSQL initialises an empty
`/srv/ip-valet/postgres`, and only then. Never replace `postgres/password`
while that directory exists without changing the role's password too
([Day to day](#day-to-day)); a restore into a fresh PostgreSQL can use a new
pair. The connection stays on the internal `db` network, so it is not
encrypted (`sslmode=disable`).

Each of the other values can be issued again where it came from, so a lost
file costs a few clicks. Keep copies of all of them in your password manager:
Borg holds the database but not these files. Values must end with at most one
newline.

## Rules

Who may register what: sso-web's rules, mapping authentik users and groups to
ip-valet realms, lifetimes and manual entry. ip-valet's
[sso-web README](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/README.md#rules)
explains them, and its
[example file](https://github.com/PatrickH298/ip-valet/blob/main/deploy/sso-web-rules.example.conf)
every key. They live in `/srv/ip-valet/config/sso-web/rules.conf` on the data
disk, not in this public repository, so they survive a rebuild of the VM, and
Borg backs them up with the rest of `/srv/ip-valet`. sso-web reads the file
(`IPVALET_SSO_RULES_FILE`) from its directory, mounted read-only; CI fails if
a rule variable (`IPVALET_SSO_RULE_<NAME>`) comes back into `compose.yml`.

Each rule is a name, then `key=value` pairs. A line starting with a space
continues the rule above; `#` starts a comment:

```bash
sudo install -d -m 0750 -o root -g 65532 /srv/ip-valet/config/sso-web && sudo install -m 0640 -o root -g 65532 /dev/stdin /srv/ip-valet/config/sso-web/rules.conf <<'EOF'
# Users: 12 hours at home, one click.
users    group=ip-valet-users realm=home max_ttl=12h

# Admins: up to 30 days, a week per click, and they may type in addresses.
admins   group=ip-valet-admins realm=home max_ttl=30d ttl=7d
         manual=yes
EOF
```

Group names are authentik's, compared exactly. Each realm a rule names must
exist in ip-valet, with a worker subscribed to it, and sso-web's client must be
bound to it. The file is readable by sso-web's user (group 65532) and root
only.

**Changing the rules:** edit the file, then restart sso-web, which reads it at
start, and check it. stack-sync has nothing to do: the repository did not
change.

```bash
sudoedit /srv/ip-valet/config/sso-web/rules.conf
```

```bash
docker restart ip-valet-sso-web-1 && docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

A mistake in the file stops sso-web, and its log names the line and the
rule.

## First deploy

### 1. authentik

In authentik's admin interface at <https://auth.holderhub.net/if/admin/>. The
smoke test does the same through authentik's API, so these steps are tested.

1. **Groups** (Directory → Groups): those your rules name, for example
   `ip-valet-users` and `ip-valet-admins`, with their members.
2. **The site's sign-in**: Applications → Applications → **Create with
   provider**:
   - Application: name `ip-valet`, slug **`ip-valet`** (it is part of the
     issuer URL in `compose.yml`).
   - Provider: **OAuth2/OpenID Provider**, authorization flow
     `default-provider-authorization-implicit-consent`, client type
     *Confidential*, client ID **`ip-valet`** (replace the generated one),
     grant type *Authorization code* (authentik refuses sign-in with
     `invalid_request` without it), redirect URI *Strict*
     `https://bytebandit.holderhub.net/auth/callback`, signing key *authentik
     Self-signed Certificate* (required: sso-web refuses tokens signed with the
     client secret), no encryption key, the default `openid`, `email` and
     `profile` scope mappings.
   - Keep the **client secret**, for `sso-web/oidc-client-secret`.
   - ip-valet's guide explains each setting:
     [clients/sso-web/docs/authentik.md](https://github.com/PatrickH298/ip-valet/blob/main/clients/sso-web/docs/authentik.md).
3. **Forward auth**: Applications → Applications → **Create with provider**:
   - Application: name `ip-valet (forward auth)`, slug
     `ip-valet-forward-auth`, launch URL `blank://blank`, so only one ip-valet
     tile shows in people's library.
   - Provider: **Proxy Provider**, *Forward auth (single application)*,
     external host `https://bytebandit.holderhub.net`, authorization flow
     `default-provider-authorization-implicit-consent`.
4. **Who may use it**: on each of the two applications' *Policy / Group / User
   Bindings*, bind the groups your rules name. Without bindings every
   authentik user passes forward auth (sso-web would still turn away anyone
   its rules do not take).
5. **The outpost**: Applications → Outposts → Create: name `ip-valet`, type
   *Proxy*, integration *none* (deployed by hand: this repository), the
   application `ip-valet (forward auth)`. In its advanced settings, set
   `authentik_host: https://auth.holderhub.net/`. Save, then **View Deployment
   Info**: keep the token (`AUTHENTIK_TOKEN`), for `outpost/token`.

### 2. The host's files

On the VM, once per data disk. First the rules, as in [Rules](#rules). Then
the database password, in both of
its files; this refuses to overwrite an existing one, which must keep matching
the database:

```bash
sudo install -d -m 0711 /srv/secrets/ip-valet
```

```bash
sudo sh -euc '
  [ ! -e /srv/secrets/ip-valet/postgres/password ] || { echo "already there: it must keep matching the database" >&2; exit 1; }
  p=$(openssl rand -hex 32)
  install -d -m 0500 -o 70 -g 70 /srv/secrets/ip-valet/postgres
  install -d -m 0500 -o 65532 -g 65532 /srv/secrets/ip-valet/api
  printf "%s\n" "$p" | install -m 0400 -o 70 -g 70 /dev/stdin /srv/secrets/ip-valet/postgres/password
  printf "postgres://ipvalet:%s@postgres:5432/ipvalet?sslmode=disable\n" "$p" | install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/api/database-url
'
```

And the outpost's token. `read -rs` keeps the value out of your shell history
and off the screen:

```bash
sudo install -d -m 0500 -o 1000 -g 1000 /srv/secrets/ip-valet/outpost
```

```bash
read -rsp 'Outpost token: ' v; echo; printf '%s\n' "$v" | sudo install -m 0400 -o 1000 -g 1000 /dev/stdin /srv/secrets/ip-valet/outpost/token; unset v
```

### 3. stack-sync's first deploy

stack-sync starts PostgreSQL, the API and the outpost. sso-web waits for its
secrets directory (step 5): until it exists, Compose cannot create sso-web,
the deployment fails for it, and stack-sync tries again on its next run
(`sudo stack-sync status` shows it). Check:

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

Then, on your machine, with your client certificate
([Client certificates](#client-certificates)):

```bash
read -rsp 'Admin key: ' ADMIN_KEY; echo
```

```bash
api() { curl -sS --fail-with-body --cert client.pem --key client.key -H "Authorization: Bearer $ADMIN_KEY" -H 'Content-Type: application/json' "https://ipvalet-api.holderhub.net$@"; }
```

The realm your rules name (`home` in the example), a worker subscribed to it
(an entry no worker would apply is refused), and a client for sso-web bound to
it:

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

stack-sync creates sso-web on its next run. Then check it: the configuration,
authentik, the key and every realm the rules name.

```bash
docker exec ip-valet-sso-web-1 ipvalet-sso-web check
```

### 6. Try it

Open <https://bytebandit.holderhub.net>: authentik asks you to sign in, then
the site shows your addresses. Point the UniFi worker at the API next
([Client certificates](#client-certificates)).

## Administration

The admin API is at `https://ipvalet-api.holderhub.net/v1/admin/`, behind two
locks: a client certificate from ip-valet's CA, checked by Traefik before any
request exists, and an admin key, checked by the API, which refuses a worker's
or client's key there. Use it
with `curl` (as in [First deploy](#first-deploy)) or from the admin dashboard,
running where you are, with its own certificate and key. For example, with
the dashboard's certificate, key and admin key in `~/.ipvalet/dashboard/`:

```bash
docker run --rm -p 127.0.0.1:8090:8090 -e IPVALET_DASHBOARD_API_URL=https://ipvalet-api.holderhub.net -e IPVALET_DASHBOARD_API_CLIENT_CERT_FILE=/certs/client.crt -e IPVALET_DASHBOARD_API_CLIENT_KEY_FILE=/certs/client.key -e IPVALET_DASHBOARD_API_KEY_FILE=/certs/api-key -v "$HOME/.ipvalet/dashboard:/certs:ro" -v ipvalet-dashboard:/data ghcr.io/patrickh298/ip-valet-dashboard:main
```

The dashboard reloads a renewed certificate from the mounted directory without
a restart. Give it its own admin key, with an expiry, so its changes show as
its own in the audit log and it can be revoked alone. Admin keys from
`create-admin-key` can expire (`--expires`); the dashboard's overview lists
keys about to.

**When the ingress is down,** so is administration from outside: no service
publishes a port, so neither the dashboard nor any client reaches the API (or
the site) until the ingress is back. sso-web and the API keep talking over
`sso-api`, and workers keep expiring addresses on their own. On the VM,
`docker exec ip-valet-api-1 ipvalet-api create-admin-key` still works: it
talks to the database, not the network.

## Client certificates

One CA, ip-valet's (endpoint name `ipvalet` in the ingress), for every client
of `https://ipvalet-api.holderhub.net`: each worker and client elsewhere, such
as the UniFi worker beside the firewall, each dashboard, and you. It is a
second lock in front of the API's keys: Traefik checks the certificate before
any request exists, the API checks the key, and the key's kind decides what it
may do. A certificate cannot be revoked (Traefik checks no revocation lists),
so keep them short-lived; a key can be revoked on its own, in the dashboard.

The CA and certificates are made exactly as in the ingress stack's
[operations guide](https://github.com/PatrickH298/traefik-crowdsec/blob/main/docs/operations.md#client-certificate-mtls-endpoints),
with the endpoint name `ipvalet`:

1. **The CA**, on your own machine, never on a VM: `ipvalet-ca.key` (keep it
   offline) and `ipvalet.pem`, which goes to the ingress host (committed to
   cloud-infra as `hosts/ip-valet/ipvalet-client-ca.pem`). A certificate, not
   a key: public.
2. **Per worker, dashboard or person**: the client makes its key and a
   request; you sign it for 30 days with the CA.
3. **The worker**: `IPVALET_UNIFI_API_URL=https://ipvalet-api.holderhub.net`,
   `IPVALET_UNIFI_API_CLIENT_CERT_FILE` and `IPVALET_UNIFI_API_CLIENT_KEY_FILE`
   pointing at the certificate and key, in a mounted directory so renewals load
   without a restart. No CA setting: the server certificate is Let's
   Encrypt's. ip-valet's
   [deployment guide](https://github.com/PatrickH298/ip-valet/blob/main/deploy/README.md#mutual-tls-to-the-api)
   has the details.

Check from the worker's machine:

```bash
curl --cert client.pem --key client.key https://ipvalet-api.holderhub.net/healthz
```

Without a certificate the handshake fails (`alert certificate required`), and
with another CA's (`alert unknown ca`); the ingress guide's table explains the
other alerts. sso-web needs none: it calls the client API directly over
`sso-api`, inside the VM.

## State and backups

| Path on the VM | Holds | Backup |
| --- | --- | --- |
| `/srv/ip-valet/postgres` | Raw PostgreSQL data | Excluded: the database is backed up with `pg_dump` instead |
| `/srv/ip-valet/config/sso-web/rules.conf` | sso-web's rules | Files |
| `/srv/secrets/ip-valet` | Secrets | Password manager ([Secrets](#secrets-srvsecretsip-valet)) |

Nothing else holds state: the outpost's and sso-web's sessions are in memory
and end with the container (people pass through authentik again, without a
prompt while their authentik session lasts). Workers remove expired addresses
on their own, so an outage of this VM leaves no expired access in place.

For borgmatic on the host (in cloud-infra's configuration):

```yaml
source_directories:
  - /srv/ip-valet
exclude_patterns:
  - /srv/ip-valet/postgres
postgresql_databases:
  - name: ipvalet
    username: ipvalet
    pg_dump_command: docker exec ip-valet-postgres-1 pg_dump
    pg_restore_command: docker exec -i ip-valet-postgres-1 pg_restore
    psql_command: docker exec -i ip-valet-postgres-1 psql
```

The dump runs over PostgreSQL's local socket inside its container, so it needs
no password and no published port. The smoke test runs the same `pg_dump`.

**Restoring onto an empty data disk:** pause stack-sync
(`sudo stack-sync pause restoring ip-valet`; it survives reboots),
put the secrets back (or create a new database password pair, as in
[First deploy](#first-deploy) step 2: the fresh PostgreSQL takes whichever is
there), restore the rules file with `borgmatic extract`, start PostgreSQL
alone, restore, then start the rest and resume stack-sync:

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
docker compose -f /tmp/ip-valet-compose.yml up -d --wait && sudo stack-sync resume
```

The same project name as stack-sync's (`ip-valet`), so stack-sync adopts the
containers. The API must not start on an empty database first: it would apply
its migrations, and the restore would then collide with them.

## Updates

Renovate opens a pull request for every image update. No image update merges
itself: merging deploys, through stack-sync, within about 3 minutes. Only CI
tooling merges itself, since it deploys nothing.

| Pull request | What it is | Before merging |
| --- | --- | --- |
| **ip-valet images** | New digests of `ip-valet-api:main` and `ip-valet-sso-web:main`, together. ip-valet publishes no releases yet: its images follow its main branch, rebuilt on every change and weekly. | Read the ip-valet commits since the last update, especially API or configuration changes; check the smoke test |
| **authentik outpost** | `ghcr.io/goauthentik/proxy`, patches for the running line apart from the next line, as in authentik-server | Merge authentik-server's update first. The *authentik outpost version* check fails while the outpost would be newer than authentik on its VM: re-run it once authentik is updated. |
| **postgres** | New digests of `postgres:18-alpine` (minor versions and image fixes). Majors never come this way ([below](#postgresql-major-upgrades)). | Check the smoke test |
| **CI tooling** | Actions and lint tools. Merges itself once the required checks pass; a major update waits for you | Nothing to deploy |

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
PostgreSQL alone on the empty directory (it takes the password in
`postgres/password`), restore, then start the rest.

## Day to day

stack-sync owns the deployment: change things through pull requests, and the
rules in their file ([Rules](#rules)). On the VM, for looking:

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
(`install` replaces it), then restart the one service. The services read their
secret files when they start:

```bash
docker restart ip-valet-sso-web-1
```

**Changing the database password:** set it in PostgreSQL first (over the
socket inside the container, which needs no password), then write it into both
files and restart the API, in one shell:

```bash
p=$(openssl rand -hex 32)
```

```bash
printf "ALTER ROLE ipvalet PASSWORD '%s';\n" "$p" | docker exec -i ip-valet-postgres-1 psql --quiet --username ipvalet --dbname ipvalet
```

```bash
printf '%s\n' "$p" | sudo install -m 0400 -o 70 -g 70 /dev/stdin /srv/secrets/ip-valet/postgres/password
```

```bash
printf 'postgres://ipvalet:%s@postgres:5432/ipvalet?sslmode=disable\n' "$p" | sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/api/database-url
```

```bash
docker restart ip-valet-api-1; unset p
```

## CI

`ci.yml` runs on every pull request and on `main`:

- **Lint**: yamllint, shellcheck, actionlint and zizmor.
- **Compose config** (`ci/check-compose.sh`): static checks of `compose.yml`
  and `ingress/compose.override.yaml` against [Design](#design), in seconds
  and without starting anything: images pinned by digest; no interpolation; no
  published ports; state, secrets and rules only under `/srv`, mounted
  read-only, secrets per service, never created by Docker; no env files; no
  rule variables, and sso-web's rules file in its read-only mount; no image's
  healthcheck turned off, sso-web waiting for a healthy API; read-only, no
  capabilities and `no-new-privileges` everywhere; PostgreSQL on the `db`
  network with the API alone; no network shared by more than two services,
  all internal but each service's own way out, none for the API; each
  service's trusted proxy equal to Traefik's address on its network in the
  ingress override; the API's metrics off and no retired listener settings;
  every router to the API requiring ip-valet's client certificate; every site
  router going through authentik. It names the exact key that breaks a rule.
- **authentik outpost version** (`ci/check-outpost-version.sh`): the outpost is
  not newer than authentik as authentik-server's `main` deploys it.
- **Smoke test** (`ci/smoke-test.sh`): starts the ingress stack with
  `ingress/compose.override.yaml`, authentik from authentik-server, and this
  stack, on a runner with test certificates, throwaway secrets and a rules
  file, and configures authentik and ip-valet as in
  [First deploy](#first-deploy). Then checks: every container running and
  healthy, read-only, without capabilities or root; sso-web's `check` passing
  with the rule from the file; each network's members exactly as in
  [Networks](#networks); PostgreSQL and the API with no route out; the API
  through Traefik with
  ip-valet's client certificate, refused without one or with another CA's;
  ip-valet set up through `/v1/admin/`, which refuses client and worker keys;
  no metrics; a worker reading its desired state; the site redirecting to authentik without a session; the
  detection hosts reachable without one; a full sign-in through authentik,
  forward auth and sso-web's OpenID Connect, with the rules from the host; a
  registration reaching the API; client addresses believed from Traefik only;
  `pg_dump` working; and a second start (as stack-sync does on every deploy)
  recreating nothing. `ci/compose.smoke.yaml` is its only change to
  `compose.yml`: there, authentik is on the same machine.

`Lint`, `Compose config`, `authentik outpost version` and `Smoke test` work as
required status checks. Actions are pinned by commit SHA and the lint tools by
hash; Renovate keeps them current in one grouped pull request, which merges
itself once those checks pass.

To run the smoke test elsewhere, on a disposable machine only:
`CI=true ci/smoke-test.sh`, with `SMOKE_SANDBOX=true` where there is no IPv6 or
no access to the CrowdSec hub (`ci/sandbox/`).
