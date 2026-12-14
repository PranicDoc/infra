#!/usr/bin/env bash
# Starts (or updates) an environment from its .env and seeds the test accounts. Safe to run again.
# nginx starts last, so nothing is reachable before the accounts are in place.
# Usage: bash scripts/env/up.sh <env-file>
set -euo pipefail
file="${1:?usage: up.sh <env-file>}"
. "$(dirname "$0")/compose.sh"

"${compose[@]}" up -d --wait postgres pgbouncer redis storage cph pdfworker creditservice ui
"${compose[@]}" run --rm -T storage-init

# cph creates the Practitioner role just after it reports healthy.
for i in $(seq 1 12); do
  "${compose[@]}" run --rm -T seed && break
  [ "$i" -lt 12 ] || { echo "up: seeding failed" >&2; exit 1; }
  sleep 5
done

# A server's nginx cannot start without a certificate.
if grep -qE "^NGINX_CONF='?server'?$" "$file"; then
  bash "$ROOT/scripts/env/cert.sh" --placeholder "$file"
fi
"${compose[@]}" up -d --wait nginx
