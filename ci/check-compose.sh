#!/usr/bin/env bash
# Static checks of compose.yml and ingress/compose.override.yaml against
# README.md, "Design": what porting a change from ip-valet's own example could
# undo (a published port, a ${VAR}, a shared network, an unpinned image, rules
# in this public repository...), and that the two files agree on networks and
# Traefik's addresses. Takes seconds, starts nothing and reads no secret.
# ci/smoke-test.sh checks the same properties on running containers.
# The filters below are jq programs: their $names are jq variables.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
check() { # <what must hold> <jq filter printing each offender> [jq args...]
  local what=$1 filter=$2 offenders
  shift 2
  offenders=$(jq -r "$@" "$filter" <<<"$config")
  if [ -n "$offenders" ]; then
    echo "FAIL: $what. Offending:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$offenders"
    status=1
  else
    echo "ok:   $what"
  fi
}

docker compose -f compose.yml config --quiet
echo "ok:   compose.yml is valid"
config=$(docker compose -f compose.yml config --no-interpolate --format json)
stub=$(mktemp)
trap 'rm -f "$stub"' EXIT

# The ingress override on its own is not a project (Traefik's service comes
# from the ingress stack): give it a stand-in image to read it.
printf 'services:\n  traefik:\n    image: stand-in\n' >"$stub"
ingress=$(docker compose -f "$stub" -f ingress/compose.override.yaml config --no-interpolate --format json)
echo "ok:   ingress/compose.override.yaml is valid"

# --- images, interpolation, ports --------------------------------------------------
check "every image pinned by tag and digest" \
  '.services | to_entries[] | select(.value.image | test("^[^@$]+:[^@$]+@sha256:[0-9a-f]{64}$") | not) | "\(.key): \(.value.image)"'
check 'no interpolation: no ${VAR} for a .env file to fill in ($$, an escaped $, only in entrypoint and command)' \
  'paths(type == "string") as $p | getpath($p) as $v
   | select(if ($p[0] == "services" and ($p[2] == "entrypoint" or $p[2] == "command"))
            then ($v | gsub("\\$\\$"; "") | contains("$")) else ($v | contains("$")) end)
   | $p | map(tostring) | join(".")'
check "no published ports" \
  '.services | to_entries[] | select(.value.ports) | .key'

# --- state and secrets ---------------------------------------------------------------
check "bind mounts only under /srv/ip-valet/ and /srv/secrets/ip-valet/" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "bind")
   | select(.source | test("^/srv/(ip-valet|secrets/ip-valet)/") | not) | "\($svc): \(.source)"'
check "secrets mounted read-only, and never created by Docker (create_host_path: false)" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "bind" and (.source | startswith("/srv/secrets/")))
   | select(.read_only != true or .bind.create_host_path != false) | "\($svc): \(.source)"'
check "one secrets directory per service, its own" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "bind" and (.source | startswith("/srv/secrets/")))
   | select(.source != "/srv/secrets/ip-valet/\($svc | sub("^authentik-"; ""))") | "\($svc): \(.source)"'
check "configuration from the host mounted read-only, and never created by Docker" \
  '.services | to_entries[] | .key as $svc | .value.volumes[]? | select(.type == "bind" and (.source | startswith("/srv/ip-valet/config/")))
   | select(.read_only != true or .bind.create_host_path != false) | "\($svc): \(.source)"'
check "no named volumes: state lives on the data disk" \
  '(.volumes // {}) | keys[]'
check "no env files: Compose would read them where it runs, inside doco-cd" \
  '.services | to_entries[] | select(.value.env_file) | .key'
check "no rules in this repository: no IPVALET_SSO_RULE_* variables" \
  '.services[].environment // {} | keys[] | select(startswith("IPVALET_SSO_RULE_"))'
check "sso-web reads its rules from a file in a read-only mount of /srv/ip-valet/config/sso-web" \
  '.services["sso-web"] | (.environment.IPVALET_SSO_RULES_FILE // "unset") as $file
   | select([.volumes[]? | select(.type == "bind" and .source == "/srv/ip-valet/config/sso-web" and .read_only == true)
             | .target as $target | select($file | startswith($target + "/"))] | length == 0)
   | "IPVALET_SSO_RULES_FILE \($file)"'
check "no image's healthcheck turned off" \
  '.services | to_entries[] | select(.value.healthcheck.disable == true) | .key'
check "sso-web starts once the API is healthy" \
  'select(.services["sso-web"].depends_on.api.condition != "service_healthy") | "sso-web"'
check "no Docker socket" \
  '.services | to_entries[] | select([.value.volumes[]?.source // ""] | any(test("docker\\.sock"))) | .key'

# --- privileges ------------------------------------------------------------------------
check "read-only root filesystem on every service" \
  '.services | to_entries[] | select(.value.read_only != true) | .key'
check "every capability dropped on every service" \
  '.services | to_entries[] | select((.value.cap_drop // []) | index("ALL") | not) | .key'
check "capabilities added back only to postgres, for its entrypoint" \
  '.services | to_entries[] | select(.key != "postgres" and (.value.cap_add // [] | length) > 0) | .key'
check "no-new-privileges on every service" \
  '.services | to_entries[] | select((.value.security_opt // []) | index("no-new-privileges:true") | not) | .key'
check "nothing privileged, no host namespaces" \
  '.services | to_entries[] | select(.value.privileged == true or .value.network_mode == "host" or .value.pid == "host" or .value.ipc == "host" or .value.userns_mode == "host") | .key'
check "nothing set to run as root" \
  '.services | to_entries[] | select((.value.user // "") | test("^(root|0)(:|$)")) | .key'

# --- networks ----------------------------------------------------------------------------
check "postgres on the db network only, which only the API shares and which has no route out" \
  'select((.services.postgres.networks // {} | keys) != ["db"] or .networks.db.internal != true
     or ([.services | to_entries[] | select((.value.networks // {}) | has("db")) | .key] | sort) != ["api", "postgres"])
   | "postgres on \(.services.postgres.networks // {} | keys | join(" ")); db internal: \(.networks.db.internal // false)"'
check "nothing on the shared edge network, or Docker's default one" \
  '.services | to_entries[] | select((.value.networks // {"default": null}) | has("edge") or has("default")) | .key'
check "every network joined by two services at most: only containers that talk share one" \
  '[.services | to_entries[] | .key as $svc | (.value.networks // {}) | keys[] | {net: ., svc: $svc}]
   | group_by(.net)[] | select(length > 2) | "\(.[0].net): \(map(.svc) | join(", "))"'
check "networks internal, except each service's own way out (*-egress)" \
  '.networks | to_entries[] | select(.value.external != true and .value.internal != true and (.key | endswith("-egress") | not)) | .key'
check "each way out used by one service" \
  '[.services | to_entries[] | .key as $svc | (.value.networks // {}) | keys[] | select(endswith("-egress")) | {net: ., svc: $svc}]
   | group_by(.net)[] | select(length > 1) | "\(.[0].net): \(map(.svc) | join(", "))"'
check "the API has no way out" \
  '.services.api.networks | keys[] | select(endswith("-egress"))'

ingress_nets=$(jq -c '.networks | keys' <<<"$ingress")
check "external networks are exactly those ingress/compose.override.yaml creates" \
  '[.networks | to_entries[] | select(.value.external == true) | .key] | sort as $ext
   | select($ext != ($ingress | sort)) | "compose.yml: \($ext | join(" ")); ingress: \($ingress | join(" "))"' \
  --argjson ingress "$ingress_nets"
check "every Traefik network in ingress/compose.override.yaml is internal" \
  '$ingress_cfg.networks | to_entries[] | select(.value.internal != true) | .key' --argjson ingress_cfg "$ingress"

# --- Traefik routing and trust -------------------------------------------------------------
check "each service Traefik routes to: on one Traefik network, and labelled with it" \
  '.services | to_entries[] | select(.value.labels["traefik.enable"] == "true")
   | [(.value.networks // {}) | keys[] | select(startswith("edge-"))] as $edge
   | select(($edge | length) != 1 or .value.labels["traefik.docker.network"] != $edge[0])
   | "\(.key): on \($edge | join(" ")), label \(.value.labels["traefik.docker.network"] // "none")"'
check "only services Traefik routes to are on a Traefik network" \
  '.services | to_entries[] | select(.value.labels["traefik.enable"] != "true")
   | select((.value.networks // {}) | keys | any(startswith("edge-"))) | .key'

# The variable each service reads its trusted proxies from, and Traefik's
# address on that service's network, per ingress/compose.override.yaml.
check "each service trusts X-Forwarded-For from Traefik's address on its network, and nothing else" \
  '{"api": "IPVALET_TRUSTED_PROXIES", "sso-web": "IPVALET_SSO_TRUSTED_PROXIES",
    "authentik-outpost": "AUTHENTIK_LISTEN__TRUSTED_PROXY_CIDRS"} as $vars
   | .services | to_entries[] | select(.value.labels["traefik.enable"] == "true") | .key as $svc
   | ((.value.networks // {}) | keys[] | select(startswith("edge-"))) as $net
   | ($ingress_cfg.services.traefik.networks[$net].ipv4_address // "none") as $traefik
   | (.value.environment[$vars[$svc] // "-"] // "unset") as $trust
   | select(($trust | sub("/32$"; "")) != $traefik)
   | "\($svc): \($vars[$svc] // "no trusted-proxy variable known") is \($trust), Traefik is \($traefik) on \($net)"' \
  --argjson ingress_cfg "$ingress"
check "the API: metrics off (they need no key), no retired listener settings" \
  '.services.api.environment | select(.IPVALET_METRICS != "false" or has("IPVALET_ADMIN_LISTEN_ADDR") or has("IPVALET_METRICS_ADDR"))
   | "IPVALET_METRICS \(.IPVALET_METRICS // "unset"); \([keys[] | select(. == "IPVALET_ADMIN_LISTEN_ADDR" or . == "IPVALET_METRICS_ADDR")] | join(" "))"'
check "the API's fixed address on its Traefik network is not Traefik's" \
  'select(.services.api.networks["edge-ipvalet-api"].ipv4_address == $ingress_cfg.services.traefik.networks["edge-ipvalet-api"].ipv4_address)
   | "both \(.services.api.networks["edge-ipvalet-api"].ipv4_address)"' \
  --argjson ingress_cfg "$ingress"
# One listener serves the whole API, admin routes included; the API's keys
# decide who may use which.
check "every router to the API requires ip-valet's client certificate (mtls-ipvalet@file) and reaches its listener, 8080" \
  '$labels | to_entries[] | select(.key | test("^traefik\\.http\\.routers\\.[^.]+\\.rule$"))
   | (.key | split(".")[3]) as $r
   | ($labels["traefik.http.services.\($labels["traefik.http.routers.\($r).service"] // "-").loadbalancer.server.port"] // "none") as $port
   | select($labels["traefik.http.routers.\($r).tls.options"] != "mtls-ipvalet@file" or $port != "8080")
   | "\($r): port \($port), tls.options \($labels["traefik.http.routers.\($r).tls.options"] // "none")"' \
  --argjson labels "$(jq '.services.api.labels' <<<"$config")"
check "every router to the site goes through authentik (ipvalet-authentik@docker)" \
  '.services["sso-web"].environment.IPVALET_SSO_PUBLIC_URL | sub("^https://"; "") as $site
   | $labels | to_entries[] | select(.key | test("^traefik\\.http\\.routers\\.[^.]+\\.rule$"))
   | select(.value | contains("Host(`\($site)`)")) | (.key | split(".")[3]) as $r
   | select($labels["traefik.http.routers.\($r).middlewares"] // "" | split(",") | index("ipvalet-authentik@docker") | not) | $r' \
  --argjson labels "$(jq '.services["sso-web"].labels' <<<"$config")"
check "the outpost router serves the outpost's own path only" \
  '.services["authentik-outpost"].labels | to_entries[] | select(.key | test("^traefik\\.http\\.routers\\.[^.]+\\.rule$"))
   | select(.value | contains("&& PathPrefix(`/outpost.goauthentik.io/`)") | not) | .key'

exit "$status"
