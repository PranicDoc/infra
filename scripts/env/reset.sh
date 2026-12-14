#!/usr/bin/env bash
# Deletes an environment's data (databases and files) and starts it again. Keeps its .env and its
# certificate (a new one for every reset would run into Let's Encrypt's limits).
# Usage: bash scripts/env/reset.sh <env-file>
set -euo pipefail
file="${1:?usage: reset.sh <env-file>}"
. "$(dirname "$0")/compose.sh"
project="${COMPOSE_PROJECT_NAME:-uat}"
"${compose[@]}" --profile tools down
docker volume rm -f "${project}_postgres_data" "${project}_storage_data"
bash "$ROOT/scripts/env/up.sh" "$file"
