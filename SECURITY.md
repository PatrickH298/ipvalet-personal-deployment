# Security policy

This repository deploys an internet-facing service (ip-valet) that keeps
firewall allow-lists. A weakness in it can open those firewalls to addresses
that should not be there.

## Reporting a vulnerability

Please report privately, through GitHub: the repository's **Security** tab,
then **Report a vulnerability**. Do not open a public issue or pull request for
a security problem.

Useful details: the file and setting concerned, what an attacker can do, and
how to reproduce it against a stack started from this repository.

## Scope

- In scope: the compose file, the ingress override, workflows, Renovate and
  doco-cd configuration in this repository.
- Out of scope: vulnerabilities in ip-valet, authentik, Traefik, CrowdSec or
  PostgreSQL themselves; report those to their projects (ip-valet:
  <https://github.com/PatrickH298/ip-valet/security>, authentik:
  <https://github.com/goauthentik/authentik/security>). Updates to them arrive
  here through Renovate.
