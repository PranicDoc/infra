#!/usr/bin/env bash
# Starts (or updates) an environment from its .env and seeds the test accounts. Safe to run again.
# nginx starts last, so nothing is reachable before the accounts are in place.
# Usage: bash scripts/env/up.sh <env-file>
set -euo pipefail
file="${1:?usage: up.sh <env-file>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
compose=(docker compose -f "$ROOT/uat/docker-compose.yml" --env-file "$file")

"${compose[@]}" up -d --wait postgres pgbouncer redis storage cph pdfworker creditservice ui
"${compose[@]}" run --rm -T storage-init

# cph creates the Practitioner role just after it reports healthy.
for i in $(seq 1 12); do
  "${compose[@]}" run --rm -T seed && break
  [ "$i" -lt 12 ] || { echo "up: seeding failed" >&2; exit 1; }
  sleep 5
done

"${compose[@]}" up -d --wait nginx
