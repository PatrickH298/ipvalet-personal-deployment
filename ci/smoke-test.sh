#!/usr/bin/env bash
# End to end, on a disposable machine: starts the ingress stack
# (PatrickH298/traefik-crowdsec) with ingress/compose.override.yaml, authentik
# (PatrickH298/authentik-server), both at their main branch, as deployed, and
# compose.yml beside them, then checks what README.md promises:
#
#   - every container running (and healthy where it has a healthcheck), with
#     a read-only root filesystem, no capabilities, no-new-privileges and no
#     published ports; PostgreSQL and the API with no route out;
#   - each network holding exactly the containers README.md says;
#   - the API, admin API included, through Traefik only with a client
#     certificate from ip-valet's CA, then answering a worker and an admin;
#     the admin API out of sso-web's reach;
#   - the site only after authentik sign-in (forward auth through the outpost),
#     then sso-web's own OpenID Connect sign-in, with rules from the host, and
#     a registration reaching the API; the detection hosts without forward
#     auth;
#   - client addresses believed from Traefik only;
#   - pg_dump working for backups, and a second start (as doco-cd does on
#     every deploy) changing nothing.
#
# CI only. It creates /srv/ip-valet, /srv/secrets/ip-valet, /srv/authentik and
# /srv/secrets/authentik.env with throwaway values, and removes them and every
# container, network and volume it started at the end: never run it on a VM.
#
# Needs Docker with Compose, curl, jq, openssl and git.
#   SMOKE_SANDBOX=true  for machines without IPv6 or access to the CrowdSec
#                       hub: the ingress without CrowdSec and IPv6, authentik
#                       and the outpost listening on IPv4 (ci/sandbox/). CI
#                       never sets it.
#   KEEP_RUNNING=1      leave everything up afterwards, for debugging.
# The jq and sed programs below are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

INGRESS_REPO=https://github.com/PatrickH298/traefik-crowdsec.git
AUTHENTIK_REPO=https://github.com/PatrickH298/authentik-server.git
SMOKE_SANDBOX=${SMOKE_SANDBOX:-false}

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok:   $*"; }
log() { printf '\n== %s\n' "$*"; }

[ "${CI:-}" = "true" ] || fail "CI only: set CI=true on a disposable machine, never on a VM"
for path in /srv/ip-valet /srv/secrets/ip-valet /srv/authentik /srv/secrets/authentik.env; do
  [ ! -e "$path" ] || fail "$path exists: refusing to touch a real host"
done
for net in edge edge-ipvalet-api edge-ipvalet-site edge-ipvalet-outpost; do
  ! docker network inspect "$net" >/dev/null 2>&1 || fail "network $net exists: refusing to touch a real host"
done

sudo() { if [ "$(id -u)" -eq 0 ]; then "$@"; else command sudo "$@"; fi; }

tmp=$(mktemp -d)
pki=$tmp/pki
mkdir -p "$pki" "$tmp/ca"
# Each from its own directory, as on the VM: the ingress reads its .env there.
ingress() { (cd "$tmp/ingress" && docker compose "$@"); }
authentik() { (cd "$tmp/authentik" && docker compose "$@"); }
stack_files=(-f compose.yml -f ci/compose.smoke.yaml)
[ "$SMOKE_SANDBOX" != true ] || stack_files+=(-f ci/sandbox/ip-valet.yaml)
stack() { docker compose "${stack_files[@]}" "$@"; }
export SMOKE_CA_DIR=$tmp/ca

cleanup() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    for project in stack authentik ingress; do
      echo "--- $project"
      "$project" ps -a 2>/dev/null || true
      "$project" logs --no-color --tail 60 2>/dev/null || true
    done
  fi
  if [ "${KEEP_RUNNING:-0}" != 1 ]; then
    stack down --volumes --remove-orphans >/dev/null 2>&1 || true
    authentik down --volumes --remove-orphans >/dev/null 2>&1 || true
    ingress down --volumes --remove-orphans >/dev/null 2>&1 || true
    sudo rm -rf /srv/ip-valet /srv/secrets/ip-valet /srv/authentik /srv/secrets/authentik.env "$tmp"
    [ "$made_secrets_dir" != true ] || sudo rmdir /srv/secrets 2>/dev/null || true
  fi
  exit "$status"
}
made_secrets_dir=false
[ -d /srv/secrets ] || made_secrets_dir=true
trap cleanup EXIT

# Captured before grep throughout: with pipefail, `cmd | grep -q` can fail
# when grep exits early and cmd gets SIGPIPE.

# --- sso-web's rules, on the host, in the format README.md shows ------------------
# On the VM the file is root's, for doco-cd; here Compose runs as this user.
realm=home
group=ip-valet-admins
sudo install -d -m 0755 -o "$(id -u)" -g "$(id -g)" /srv/ip-valet
printf '%s\n' "IPVALET_SSO_RULE_ADMINS='group=$group realm=$realm max_ttl=30d ttl=7d manual=yes'" |
  install -m 0600 /dev/stdin /srv/ip-valet/sso-web.env

# --- what compose.yml says ------------------------------------------------------
config=$(docker compose -f compose.yml config --no-interpolate --format json)
cfg() { jq -r "$1" <<<"$config"; }
host_of() { sed -E 's/^Host\(`([^`]+)`\).*/\1/' <<<"$1"; }
site_url=$(cfg '.services["sso-web"].environment.IPVALET_SSO_PUBLIC_URL')
site_host=${site_url#https://}
api_host=$(host_of "$(cfg '.services.api.labels["traefik.http.routers.ipvalet-api.rule"]')")
detect4_host=$(host_of "$(cfg '.services["sso-web"].labels["traefik.http.routers.ipvalet-detect.rule"]')")
detect6_host=$(cfg '.services["sso-web"].labels["traefik.http.routers.ipvalet-detect.rule"]' | sed -E 's/.*\|\| Host\(`([^`]+)`\).*/\1/')
auth_url=$(cfg '.services["authentik-outpost"].environment.AUTHENTIK_HOST')
auth_host=${auth_url#https://}
admin_addr=$(cfg '.services.api.environment.IPVALET_ADMIN_LISTEN_ADDR')
oidc_client_id=$(cfg '.services["sso-web"].environment.IPVALET_SSO_OIDC_CLIENT_ID')
oidc_slug=$(cfg '.services["sso-web"].environment.IPVALET_SSO_OIDC_ISSUER' | sed -E 's#.*/application/o/([^/]+)/$#\1#')
# Resolved (without --no-interpolate, which leaves env files unread): the
# single quotes go, the value stays whole.
rules=$(docker compose -f compose.yml config --format json | jq -r '.services["sso-web"].environment.IPVALET_SSO_RULE_ADMINS')
[ "$rules" = "group=$group realm=$realm max_ttl=30d ttl=7d manual=yes" ] ||
  fail "sso-web does not get its rules from /srv/ip-valet/sso-web.env: '$rules'"
for v in site_host api_host detect4_host detect6_host auth_host admin_addr oidc_client_id oidc_slug; do
  [ -n "${!v}" ] && [ "${!v}" != null ] || fail "could not read $v from compose.yml"
done
pass "read from compose.yml: site $site_host, API $api_host, detection $detect4_host and $detect6_host, authentik $auth_host"

# curl to this machine's published ports with the test CA, never through a
# proxy from the environment.
c() {
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy \
    curl -sS --max-time 20 --cacert "$pki/server-ca.pem" \
    --resolve "$site_host:443:127.0.0.1" --resolve "$api_host:443:127.0.0.1" \
    --resolve "$detect4_host:443:127.0.0.1" --resolve "$detect6_host:443:127.0.0.1" \
    --resolve "$auth_host:443:127.0.0.1" "$@"
}

# --- certificates ------------------------------------------------------------------
log "test certificates"
# A server CA and one certificate for every host name (Let's Encrypt cannot
# issue here); ip-valet's client CA with a worker's certificate and an
# admin's, as README.md issues them; a certificate from another CA.
make_ca() { # <name> <subject>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj "/CN=$2" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$pki/$1.key" -out "$pki/$1.pem" 2>/dev/null
}
issue() { # <ca> <name> <subject> <extensions...>
  local ca=$1 name=$2 subject=$3
  shift 3
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$subject" \
    -keyout "$pki/$name.key" -out "$pki/$name.csr" 2>/dev/null
  openssl x509 -req -in "$pki/$name.csr" -CA "$pki/$ca.pem" -CAkey "$pki/$ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days 1 -out "$pki/$name.pem" \
    -extfile <(printf '%s\n' "$@") 2>/dev/null
}
make_ca server-ca "smoke server CA"
issue server-ca server "$site_host" basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature \
  extendedKeyUsage=serverAuth \
  "subjectAltName=DNS:$site_host,DNS:$api_host,DNS:$detect4_host,DNS:$detect6_host,DNS:$auth_host"
make_ca ipvalet "smoke ip-valet client CA"
issue ipvalet worker smoke-worker basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature \
  extendedKeyUsage=clientAuth
issue ipvalet admin smoke-admin basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature \
  extendedKeyUsage=clientAuth
make_ca rogue-ca "smoke rogue CA"
issue rogue-ca rogue smoke-rogue basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature \
  extendedKeyUsage=clientAuth
install -m 0644 "$pki/server-ca.pem" "$tmp/ca/ca.pem"
pass "server, worker, admin and rogue certificates"

# --- the ingress stack, as on the VM ---------------------------------------------------
log "ingress stack"
git clone -q --depth 1 "$INGRESS_REPO" "$tmp/ingress"
ingress_sha=$(git -C "$tmp/ingress" rev-parse HEAD)
cp ingress/compose.override.yaml "$tmp/ingress/compose.override.yaml"
mkdir -p "$tmp/ingress/traefik/dynamic/smoke.local"
install -m 0644 "$pki/server.pem" "$tmp/ingress/traefik/dynamic/smoke.local/cert.pem"
# Read by Traefik's uid in the container.
install -m 0644 "$pki/server.key" "$tmp/ingress/traefik/dynamic/smoke.local/key.pem"
cat >"$tmp/ingress/traefik/dynamic/smoke.local/certificate.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /etc/traefik/dynamic/smoke.local/cert.pem
      keyFile: /etc/traefik/dynamic/smoke.local/key.pem
EOF
install -m 0644 "$pki/ipvalet.pem" "$tmp/ingress/traefik/client-ca/ipvalet.pem"
compose_file=compose.yaml:compose.override.yaml
if [ "$SMOKE_SANDBOX" = true ]; then
  cp ci/sandbox/ingress.yaml "$tmp/ingress/compose.sandbox.yaml"
  compose_file+=:compose.sandbox.yaml
fi
{
  echo "DOCKER_GID=$(getent group docker | cut -d: -f3)"
  echo "COMPOSE_FILE=$compose_file"
  echo "MTLS_CLIENT_CAS=ipvalet"
  # Nowhere: Let's Encrypt must not be asked for these names from CI.
  echo "ACME_CA_SERVER=https://127.0.0.1:9/directory"
} >"$tmp/ingress/.env"
ingress up -d --wait --wait-timeout 600
pass "ingress stack up (traefik-crowdsec $ingress_sha)"

# --- authentik, as on its VM -------------------------------------------------------------
log "authentik"
git clone -q --depth 1 "$AUTHENTIK_REPO" "$tmp/authentik"
authentik_sha=$(git -C "$tmp/authentik" rev-parse HEAD)
ak_token=$(openssl rand -hex 32)
sudo install -d -m 0700 -o "$(id -u)" -g "$(id -g)" /srv/secrets
(
  umask 077
  {
    echo "POSTGRES_PASSWORD=$(openssl rand -hex 24)"
    echo "AUTHENTIK_SECRET_KEY=$(openssl rand -hex 48)"
    echo "AUTHENTIK_BOOTSTRAP_PASSWORD=$(openssl rand -hex 24)"
    echo "AUTHENTIK_BOOTSTRAP_TOKEN=$ak_token"
    if [ "$SMOKE_SANDBOX" = true ]; then
      echo "AUTHENTIK_LISTEN__HTTP=0.0.0.0:9000"
      echo "AUTHENTIK_LISTEN__HTTPS=0.0.0.0:9443"
      echo "AUTHENTIK_LISTEN__METRICS=0.0.0.0:9300"
    fi
  } >/srv/secrets/authentik.env
)
# Started now, waited for later: its first start applies every migration.
authentik up -d
pass "authentik starting (authentik-server $authentik_sha)"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "Smoke test against traefik-crowdsec \`$ingress_sha\` and authentik-server \`$authentik_sha\` (their main branches)."
  } >>"$GITHUB_STEP_SUMMARY"
fi

# --- this stack: the host, as cloud-infra and README.md's first deploy leave it ---------------
log "ip-valet: database and API"
# One password, in PostgreSQL's secret and in the API's database URL, as
# README.md has you create them.
db_password=$(openssl rand -hex 32)
sudo install -d -m 0711 /srv/secrets/ip-valet
sudo install -d -m 0500 -o 70 -g 70 /srv/secrets/ip-valet/postgres
sudo install -d -m 0500 -o 65532 -g 65532 /srv/secrets/ip-valet/api
printf '%s\n' "$db_password" | sudo install -m 0400 -o 70 -g 70 /dev/stdin /srv/secrets/ip-valet/postgres/password
printf 'postgres://ipvalet:%s@postgres:5432/ipvalet?sslmode=disable\n' "$db_password" |
  sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/api/database-url
stack up -d --wait --wait-timeout 300 postgres api
pass "postgres and api up: the API connects over the db network with the password"

admin_key=$(docker exec ip-valet-api-1 ipvalet-api create-admin-key --name smoke --expires 1d | grep -oE 'ipv_[a-z2-7]+_[a-z2-7]+' | head -1)
[ -n "$admin_key" ] || fail "create-admin-key printed no key"
# Through Traefik, with an admin's certificate from ip-valet's CA, as from
# your machine.
with_admin_cert=(--cert "$pki/admin.pem" --key "$pki/admin.key")
admin() { # <method> <path> [json]
  c --fail-with-body "${with_admin_cert[@]}" -X "$1" -H "Authorization: Bearer $admin_key" \
    -H 'Content-Type: application/json' ${3:+--data "$3"} "https://$api_host$2"
}
for _ in $(seq 1 30); do
  [ "$(c -o /dev/null -w '%{http_code}' "${with_admin_cert[@]}" "https://$api_host/healthz" || true)" = 200 ] && break
  sleep 2
done
admin POST /v1/admin/realms "{\"name\": \"$realm\"}" >/dev/null
worker_id=$(admin POST /v1/admin/workers '{"name": "smoke", "label": "smoke worker", "ipv4": true, "ipv6": true}' | jq -r .id)
admin POST "/v1/admin/workers/$worker_id/subscriptions" "{\"realm\": \"$realm\", \"user\": \"*\", \"group\": \"*\"}" >/dev/null
client_id=$(admin POST /v1/admin/clients "{\"name\": \"sso-web\", \"realms\": [\"$realm\"]}" | jq -r .id)
client_key=$(admin POST /v1/admin/keys "{\"kind\": \"client\", \"client_id\": \"$client_id\", \"name\": \"sso-web\"}" | jq -r .key)
worker_key=$(admin POST /v1/admin/keys "{\"kind\": \"worker\", \"worker_id\": \"$worker_id\", \"name\": \"smoke\"}" | jq -r .key)
for v in worker_id client_id client_key worker_key; do
  [ -n "${!v}" ] && [ "${!v}" != null ] || fail "admin API: no $v"
done
pass "admin API at https://$api_host/v1/admin/ with an admin's certificate: realm $realm, a worker, sso-web's client and keys"

# --- authentik: what README.md has you create in its admin interface -------------------------------
log "authentik: providers, applications and the outpost"
ak() { # <method> <path> [json]: authentik's API through the ingress
  c --fail-with-body -X "$1" -H "Authorization: Bearer $ak_token" -H 'Content-Type: application/json' \
    ${3:+--data "$3"} "https://$auth_host/api/v3$2"
}
for _ in $(seq 1 120); do
  ak GET /core/users/me/ >/dev/null 2>&1 && break
  sleep 5
done
authentik up -d --wait --wait-timeout 600 >/dev/null
ak GET /core/users/me/ >/dev/null || fail "authentik's API does not answer at https://$auth_host"
pass "authentik answers at https://$auth_host"

# authentik's worker applies its built-in blueprints (default flows, scope
# mappings) after it reports healthy: wait for what this needs.
wait_pk() { # <API path>: the pk of the first result, once there is one
  local pk
  for _ in $(seq 1 60); do
    pk=$(ak GET "$1" | jq -r '.results[0].pk // empty')
    [ -z "$pk" ] || { echo "$pk"; return; }
    sleep 5
  done
  fail "authentik: nothing at $1 after five minutes"
}
authorization_flow=$(wait_pk '/flows/instances/?slug=default-provider-authorization-implicit-consent')
invalidation_flow=$(wait_pk '/flows/instances/?slug=default-provider-invalidation-flow')
signing_key=$(wait_pk '/crypto/certificatekeypairs/?has_key=true&name=authentik%20Self-signed%20Certificate')
scopes=$(for scope in openid email profile; do
  wait_pk "/propertymappings/provider/scope/?managed=goauthentik.io/providers/oauth2/scope-$scope"
done | jq -Rcs 'split("\n") | map(select(. != ""))')
[ "$(jq length <<<"$scopes")" = 3 ] || fail "authentik: expected the openid, email and profile scope mappings, got $scopes"

group_pk=$(ak POST /core/groups/ "{\"name\": \"$group\"}" | jq -r .pk)
user_password=$(openssl rand -hex 16)
user_pk=$(ak POST /core/users/ "{\"username\": \"smoke\", \"name\": \"Smoke Test\", \"groups\": [\"$group_pk\"], \"path\": \"users\"}" | jq -r .pk)
ak POST "/core/users/$user_pk/set_password/" "{\"password\": \"$user_password\"}" >/dev/null

oidc_secret=$(openssl rand -hex 32)
oauth_pk=$(ak POST /providers/oauth2/ "$(jq -n --arg af "$authorization_flow" --arg if "$invalidation_flow" \
  --arg id "$oidc_client_id" --arg secret "$oidc_secret" --arg key "$signing_key" \
  --arg redirect "$site_url/auth/callback" --argjson scopes "$scopes" \
  '{name: "ip-valet", authorization_flow: $af, invalidation_flow: $if, client_type: "confidential",
    client_id: $id, client_secret: $secret, signing_key: $key, property_mappings: $scopes,
    grant_types: ["authorization_code"],
    redirect_uris: [{matching_mode: "strict", url: $redirect}]}')" | jq -r .pk)
ak POST /core/applications/ "{\"name\": \"ip-valet\", \"slug\": \"$oidc_slug\", \"provider\": $oauth_pk}" >/dev/null

proxy_pk=$(ak POST /providers/proxy/ "$(jq -n --arg af "$authorization_flow" --arg if "$invalidation_flow" \
  --arg host "$site_url" \
  '{name: "ip-valet forward auth", authorization_flow: $af, invalidation_flow: $if,
    mode: "forward_single", external_host: $host}')" | jq -r .pk)
ak POST /core/applications/ "{\"name\": \"ip-valet (forward auth)\", \"slug\": \"ip-valet-forward-auth\", \"provider\": $proxy_pk}" >/dev/null

outpost_pk=$(ak POST /outposts/instances/ "$(jq -n --argjson provider "$proxy_pk" --arg host "$auth_url/" \
  '{name: "ip-valet", type: "proxy", providers: [$provider], config: {authentik_host: $host}}')" | jq -r .pk)
outpost_token=
for _ in $(seq 1 30); do
  outpost_token=$(ak GET "/core/tokens/ak-outpost-$outpost_pk-api/view_key/" 2>/dev/null | jq -r '.key // empty') && [ -n "$outpost_token" ] && break
  sleep 2
done
[ -n "$outpost_token" ] || fail "authentik: no token for outpost $outpost_pk"
pass "OAuth2 provider and application '$oidc_slug', forward-auth provider, outpost and its token"

# --- this stack: the secrets README.md has you put in place, then everything ------------------------
log "ip-valet: everything"
sudo install -d -m 0500 -o 65532 -g 65532 /srv/secrets/ip-valet/sso-web
sudo install -d -m 0500 -o 1000 -g 1000 /srv/secrets/ip-valet/outpost
printf '%s\n' "$client_key" | sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/sso-web/api-key
printf '%s\n' "$oidc_secret" | sudo install -m 0400 -o 65532 -g 65532 /dev/stdin /srv/secrets/ip-valet/sso-web/oidc-client-secret
printf '%s\n' "$outpost_token" | sudo install -m 0400 -o 1000 -g 1000 /dev/stdin /srv/secrets/ip-valet/outpost/token
stack up -d --wait --wait-timeout 300
pass "every service up; the outpost healthy"

# --- containers ----------------------------------------------------------------------------------
log "containers"
services=$(cfg '.services | keys[]')
for svc in $services; do
  ctr=ip-valet-$svc-1
  [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$ctr")" = "true 0" ] || fail "$svc: not running, or restarted"
  [ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$ctr")" = true ] || fail "$svc: root filesystem is writable"
  [ -z "$(docker port "$ctr")" ] || fail "$svc: publishes ports"
  mounts=$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$ctr")
  [[ $mounts != *docker.sock* ]] || fail "$svc: Docker socket mounted"
  pid=$(docker inspect -f '{{.State.Pid}}' "$ctr")
  status=$(sudo cat "/proc/$pid/status")
  grep -qE '^CapEff:[[:space:]]+0+$' <<<"$status" || fail "$svc: main process has capabilities"
  grep -qE '^NoNewPrivs:[[:space:]]+1$' <<<"$status" || fail "$svc: no-new-privileges is off"
  grep -qE '^Uid:[[:space:]]+[1-9]' <<<"$status" || fail "$svc: main process runs as root"
done
pass "running, read-only, no capabilities, no-new-privileges, not root, no ports, no socket: $(tr '\n' ' ' <<<"$services")"

# --- networks ----------------------------------------------------------------------------------------
log "networks"
members() { docker network inspect "$1" -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep . | sort | tr '\n' ' '; }
expect_members() { # <network> <containers...>
  local want
  want=$(printf '%s\n' "${@:2}" | sort | tr '\n' ' ')
  [ "$(members "$1")" = "$want" ] || fail "$1 holds '$(members "$1")', expected '$want'"
}
expect_members edge-ipvalet-api ingress-traefik-1 ip-valet-api-1
expect_members edge-ipvalet-site ingress-traefik-1 ip-valet-sso-web-1
expect_members edge-ipvalet-outpost ingress-traefik-1 ip-valet-authentik-outpost-1
expect_members ip-valet_db ip-valet-api-1 ip-valet-postgres-1
expect_members ip-valet_sso-api ip-valet-api-1 ip-valet-sso-web-1
expect_members ip-valet_sso-egress ip-valet-sso-web-1
expect_members ip-valet_outpost-egress ip-valet-authentik-outpost-1
for net in edge-ipvalet-api edge-ipvalet-site edge-ipvalet-outpost ip-valet_db ip-valet_sso-api; do
  [ "$(docker network inspect -f '{{.Internal}}' "$net")" = true ] || fail "$net is not internal"
done
edge=$(members edge)
[[ $edge != *ip-valet* ]] || fail "an ip-valet container is on edge: $edge"
pass "each network holds only the containers that talk over it; none on edge"

has_default_route() { # <container>: from its network namespace's routing table, needing no tools in it
  sudo awk 'NR > 1 && $2 == "00000000" { found = 1 } END { exit !found }' "/proc/$(docker inspect -f '{{.State.Pid}}' "$1")/net/route"
}
! has_default_route ip-valet-postgres-1 || fail "postgres has a route out"
! has_default_route ip-valet-api-1 || fail "the API has a route out"
has_default_route ip-valet-sso-web-1 || fail "sso-web has no route out"
has_default_route ip-valet-authentik-outpost-1 || fail "the outpost has no route out"
pass "postgres and the API have no route out; sso-web and the outpost have one each"

# The admin listener is on the API's address on edge-ipvalet-api only: from
# sso-api, where sso-web is, the client listener answers and it does not.
from_sso_api() { # <url>; the PostgreSQL image, pinned and pulled, has BusyBox's wget
  docker run --rm --network ip-valet_sso-api --entrypoint wget "$(cfg .services.postgres.image)" -q -T 5 -O /dev/null "$1" 2>&1
}
from_sso_api http://api:8080/healthz >/dev/null || fail "the client listener does not answer on sso-api"
! from_sso_api "http://api:${admin_addr##*:}/healthz" >/dev/null || fail "the admin API answers on sso-api, where sso-web is"
# Nor does the client listener serve the admin routes: 404, not 401.
not_admin=$(from_sso_api http://api:8080/v1/admin/realms || true)
[[ $not_admin == *404* ]] || fail "the client listener does not answer 404 for /v1/admin/: $not_admin"
pass "from sso-api, the client listener answers, without the admin routes, and the admin listener does not"
# For when the ingress is down: the VM itself reaches the admin listener
# (README.md, "Administration").
[ "$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
  "http://$admin_addr/healthz")" = 200 ] || fail "the VM does not reach the admin listener at $admin_addr"
pass "the VM itself reaches the admin listener at $admin_addr"

# --- the API through Traefik: mTLS ------------------------------------------------------------------
log "the API through Traefik: client certificates"
tls_alert() { # <host> <alert> [curl options...]: the server ends the handshake with that alert
  # With TLS 1.3 the alert comes after the client's last handshake message,
  # so a client must send a request to see it: curl does.
  local host=$1 want=$2 out
  shift 2
  out=$(c -o /dev/null "$@" "https://$host/healthz" 2>&1 || true)
  grep -q "alert $want" <<<"$out"
}
for _ in $(seq 1 30); do
  [ "$(c -o /dev/null -w '%{http_code}' --cert "$pki/worker.pem" --key "$pki/worker.key" "https://$api_host/healthz" || true)" = 200 ] && break
  sleep 2
done
[ "$(c -o /dev/null -w '%{http_code}' --cert "$pki/worker.pem" --key "$pki/worker.key" "https://$api_host/healthz")" = 200 ] ||
  fail "with a certificate from ip-valet's CA, https://$api_host/healthz does not answer 200"
pass "with ip-valet's client certificate: 200"
tls_alert "$api_host" 'certificate required' || fail "API without a certificate: the handshake did not fail with 'certificate required'"
pass "API without a certificate: handshake refused"
tls_alert "$api_host" 'unknown ca' --cert "$pki/rogue.pem" --key "$pki/rogue.key" || fail "API with another CA's certificate: not refused with 'unknown ca'"
pass "API with another CA's certificate: handshake refused"
# /v1/admin/ reaches the admin listener, which takes admin keys only.
[ "$(c -o /dev/null -w '%{http_code}' --cert "$pki/worker.pem" --key "$pki/worker.key" -H "Authorization: Bearer $admin_key" \
  "https://$api_host/v1/admin/realms")" = 200 ] || fail "https://$api_host/v1/admin/ does not reach the admin API"
worker_on_admin=$(c -o /dev/null -w '%{http_code}' --cert "$pki/worker.pem" --key "$pki/worker.key" \
  -H "Authorization: Bearer $worker_key" "https://$api_host/v1/admin/realms")
case $worker_on_admin in 401 | 403) ;; *) fail "a worker's key on the admin API got $worker_on_admin" ;; esac
pass "/v1/admin/ reaches the admin API, which refuses a worker's key ($worker_on_admin)"

desired=$(c --fail-with-body --cert "$pki/worker.pem" --key "$pki/worker.key" -H "Authorization: Bearer $worker_key" \
  -H 'X-Forwarded-For: 198.51.100.77' "https://$api_host/v1/worker/desired-state")
jq -e 'type == "object"' <<<"$desired" >/dev/null || fail "worker desired state through Traefik: $desired"
pass "a worker, with its certificate and key, reads its desired state through Traefik"
c -o /dev/null --cert "$pki/worker.pem" --key "$pki/worker.key" -H 'Authorization: Bearer ipv_aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' \
  -H 'X-Forwarded-For: 198.51.100.77' "https://$api_host/v1/worker/desired-state" || true

# --- the site: forward auth, then sso-web's own sign-in -------------------------------------------------
log "the site: authentik, then sso-web"
jar=$tmp/cookies
code_location=$(c -o /dev/null -w '%{http_code} %{redirect_url}' -c "$jar" -b "$jar" "$site_url/")
case $code_location in
  "302 https://$site_host/outpost.goauthentik.io/"* | "302 https://$auth_host/"*) ;;
  *) fail "without an authentik session, $site_url/ answered '$code_location', not a redirect to sign in" ;;
esac
pass "without an authentik session, the site redirects to sign in (${code_location%%\?*})"

detect=$(c -w ' %{http_code}' "https://$detect4_host/detect")
[[ $detect == *'"error":"reload the page'*' 403' ]] || fail "detection host without forward auth: $detect"
pass "the detection hosts reach sso-web without forward auth"

# Through authentik's sign-in as a browser would, with the flow executor API.
landing=$(c -L -o /dev/null -w '%{url_effective}' -c "$jar" -b "$jar" "$site_url/")
[[ $landing == "https://$auth_host/if/flow/"* ]] || fail "following the redirects did not reach authentik's sign-in page: $landing"
flow_slug=$(sed -E 's#^https://[^/]+/if/flow/([^/]+)/.*#\1#' <<<"$landing")
query=${landing#*\?}
executor="https://$auth_host/api/v3/flows/executor/$flow_slug/?query=$(jq -rn --arg q "$query" '$q | @uri')"
step() { # [json]: one step of the flow, as the browser's flow interface takes it.
  # authentik answers each answer with a redirect to the next challenge.
  if [ $# -eq 0 ]; then
    c --fail-with-body -c "$jar" -b "$jar" -H 'Accept: application/json' "$executor"
  else
    c --fail-with-body -L -c "$jar" -b "$jar" -H 'Accept: application/json' -H 'Content-Type: application/json' \
      --data "$1" "$executor"
  fi
}
challenge=$(step)
for _ in $(seq 1 8); do
  case $(jq -r .component <<<"$challenge") in
    ak-stage-identification)
      # The password too, if this stage asks for it on the same page.
      challenge=$(step "$(jq -n --arg p "$user_password" --argjson with "$(jq .password_fields <<<"$challenge")" \
        '{component: "ak-stage-identification", uid_field: "smoke"} + (if $with then {password: $p} else {} end)')") ;;
    ak-stage-password)
      challenge=$(step "$(jq -n --arg p "$user_password" '{component: "ak-stage-password", password: $p}')") ;;
    xak-flow-redirect) break ;;
    *) fail "unexpected step in authentik's sign-in: $challenge" ;;
  esac
done
next=$(jq -r .to <<<"$challenge")
[ "$(jq -r .component <<<"$challenge")" = xak-flow-redirect ] || fail "authentik's sign-in did not finish: $challenge"
case $next in /*) next=https://$auth_host$next ;; esac
home=$(c -L -c "$jar" -b "$jar" -w '\n%{url_effective} %{http_code}' "$next")
final=$(tail -1 <<<"$home")
[ "$final" = "$site_url/ 200" ] || fail "after signing in, the redirects ended at '$final', not $site_url/"
grep -q 'action="/register"' <<<"$home" || fail "the home page has no registration form"
pass "signed in through authentik: forward auth, then sso-web's OpenID Connect sign-in"

# The address sso-web saw is what Traefik saw, not Traefik's own address.
token=$(grep -oE 'data-detect-token="[^"]+"' <<<"$home" | head -1 | cut -d'"' -f2)
detected=$(c "https://$detect4_host/detect?t=$token" -H 'X-Forwarded-For: 198.51.100.66' | jq -r .address)
traefik_site_ip=$(cfg '.services["sso-web"].environment.IPVALET_SSO_TRUSTED_PROXIES')
case $detected in
  "" | null) fail "the detection host returned no address" ;;
  "$traefik_site_ip") fail "sso-web detected Traefik's own address: X-Forwarded-For from Traefik is not believed" ;;
  198.51.100.66) fail "sso-web believed the client's own X-Forwarded-For" ;;
esac
pass "sso-web takes the client's address from Traefik ($detected)"

ttl=$(grep -oE '<option value="[^"]+"' <<<"$home" | grep -v 'value="/' | tail -1 | cut -d'"' -f2)
registered=$(c -L -c "$jar" -b "$jar" -w '\n%{http_code}' --data-urlencode address=8.8.4.4/32 --data-urlencode "ttl=$ttl" "$site_url/register/manual")
[ "$(tail -1 <<<"$registered")" = 200 ] || fail "manual registration did not answer 200"
entries=$(admin GET "/v1/admin/entries?realm=$realm")
jq -e --arg g "$group" '.items[] | select(.prefix == "8.8.4.4/32" and .user == "smoke" and .group == $g)' <<<"$entries" >/dev/null ||
  fail "the registration did not reach the API: $entries"
pass "a registration on the site reaches the API, for user smoke in group $group"

# The API believes X-Forwarded-For from Traefik only: it logs the worker's
# calls through Traefik with the address Traefik saw (as sso-web did), never
# Traefik's own or the one the client sent.
traefik_api_ip=$(cfg '.services.api.environment.IPVALET_TRUSTED_PROXIES')
api_seen=$(docker logs ip-valet-api-1 2>&1 | grep '"route":"/v1/worker/desired-state"' | jq -r .client_ip | sort -u)
[ "$api_seen" = "$detected" ] ||
  fail "the API logged the worker's calls from '$(tr '\n' ' ' <<<"$api_seen")', expected the client's address $detected (Traefik is $traefik_api_ip; the client claimed 198.51.100.77)"
pass "the API takes the client's address from Traefik ($api_seen), for authenticated and refused calls alike"

# --- backups and re-deploys -------------------------------------------------------------------------------
log "backups and re-deploys"
dump_bytes=$(docker exec ip-valet-postgres-1 pg_dump --username ipvalet --format custom ipvalet | wc -c)
[ "$dump_bytes" -gt 10000 ] || fail "pg_dump produced only $dump_bytes bytes"
pass "pg_dump through docker exec: $dump_bytes bytes"

before=$(docker ps -q --filter label=com.docker.compose.project=ip-valet --no-trunc | sort)
stack up -d --wait --wait-timeout 300
after=$(docker ps -q --filter label=com.docker.compose.project=ip-valet --no-trunc | sort)
[ "$before" = "$after" ] || fail "a second start recreated containers"
pass "second start: nothing recreated, every service up"

echo
echo "smoke test passed"
