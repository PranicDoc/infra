#!/usr/bin/env bash
# Deletes an environment's data (databases and files) and starts it again. Keeps its .env.
# Usage: bash scripts/env/reset.sh <env-file>
set -euo pipefail
file="${1:?usage: reset.sh <env-file>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
docker compose -f "$ROOT/uat/docker-compose.yml" --env-file "$file" --profile tools down -v
bash "$ROOT/scripts/env/up.sh" "$file"
