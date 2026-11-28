#!/usr/bin/env bash
# The authentik outpost must never be newer than the authentik it connects to:
# an outpost speaks its own version's API, and authentik only promises that
# outposts of its own version work. authentik runs on its own VM, deployed from
# PatrickH298/authentik-server's main branch, so that is what this compares
# against.
#
#   outpost == authentik   ok
#   outpost <  authentik   ok, with a warning: merge the outpost's pending
#                          Renovate pull request
#   outpost >  authentik   fails: merge authentik-server's update first, then
#                          re-run this job
#
# Needs curl and GNU sort. Reads nothing secret.
set -euo pipefail
cd "$(dirname "$0")/.."

AUTHENTIK_COMPOSE_URL=https://raw.githubusercontent.com/PatrickH298/authentik-server/main/compose.yml

version_of() { # <image name> <file>: the first tag of that image in the file
  local image
  image=$(grep -m1 -oE "$1:[0-9][^@[:space:]\"]*" "$2") || true
  echo "${image##*:}"
}

outpost=$(version_of 'ghcr\.io/goauthentik/proxy' compose.yml)
[ -n "$outpost" ] || { echo "::error title=No outpost image::No ghcr.io/goauthentik/proxy:<version> in compose.yml"; exit 1; }

server_compose=$(mktemp)
trap 'rm -f "$server_compose"' EXIT
curl --fail --silent --show-error --proto '=https' --retry 3 --max-time 60 -o "$server_compose" "$AUTHENTIK_COMPOSE_URL"
server=$(version_of 'ghcr\.io/goauthentik/server' "$server_compose")
[ -n "$server" ] || { echo "::error title=No authentik version::No ghcr.io/goauthentik/server:<version> in $AUTHENTIK_COMPOSE_URL"; exit 1; }

summary() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >>"$GITHUB_STEP_SUMMARY"; }

if [ "$outpost" = "$server" ]; then
  summary "authentik outpost $outpost, the same as authentik on its VM (authentik-server main)."
elif [ "$(printf '%s\n%s\n' "$outpost" "$server" | sort -V | tail -1)" = "$server" ]; then
  echo "::warning title=Outpost behind authentik::The outpost is $outpost, authentik runs $server: merge the outpost's Renovate pull request."
  summary "authentik outpost $outpost is behind authentik $server (authentik-server main): merge the outpost's Renovate pull request."
else
  echo "::error title=Outpost ahead of authentik::The outpost would be $outpost, authentik runs $server. Merge authentik-server's update to $outpost first, then re-run this job."
  summary "authentik outpost $outpost would be newer than authentik $server (authentik-server main). Merge authentik-server's update first, then re-run this job."
  exit 1
fi
