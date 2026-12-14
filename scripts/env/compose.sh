# Sourced by up.sh, reset.sh and cert.sh after `file` (the env file) is set. Sets ROOT and `compose`.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# In a checkout the stack is in uat/; on a server its files are in ROOT itself, where
# deploy.yml runs `docker compose`.
STACK="$ROOT/uat"
[ -f "$STACK/docker-compose.yml" ] || STACK="$ROOT"
compose=(docker compose -f "$STACK/docker-compose.yml")
# The images deploy.yml pinned: without this a restart would go back to the ones in .env.
[ ! -f "$STACK/docker-compose.override.yml" ] || compose+=(-f "$STACK/docker-compose.override.yml")
compose+=(--env-file "$file")
