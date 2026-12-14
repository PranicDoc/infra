#!/usr/bin/env bash
# The parts of the stack that need no app image: required variables, the databases through PgBouncer,
# and what nginx refuses. Needs Docker.
# Run: bash scripts/env/test-stack-parts.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
compose=(docker compose -p uat-parts-test -f "$ROOT/uat/docker-compose.yml")
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

if out="$("${compose[@]}" --env-file /dev/null config 2>&1)"; then
  bad "an empty environment is accepted"
else
  case "$out" in *"required variable"*) ok "a missing variable is named" ;; *) bad "unexpected error: $out" ;; esac
fi

. "$ROOT/scripts/env/test-placeholders.sh"
export HTTP_PORT=18080 HTTPS_PORT=18443 STORAGE_BIND=18333
"${compose[@]}" config -q && ok "compose file is valid" || bad "compose file is invalid"
cleanup() { "${compose[@]}" --profile tools down -v >/dev/null 2>&1 || true; }
trap cleanup EXIT

"${compose[@]}" up -d --wait postgres pgbouncer redis
for db in pranic_doc templates credit_service; do
  "${compose[@]}" exec -T postgres psql -U uat -d "$db" -tAc 'select 1' >/dev/null && ok "database $db" || bad "database $db"
done
"${compose[@]}" exec -T -e PGPASSWORD="$POSTGRES_PASSWORD" postgres psql -h pgbouncer -p 6432 -U uat -d pranic_doc -tAc 'select 1' >/dev/null \
  && ok "pranic_doc through PgBouncer" || bad "pranic_doc through PgBouncer"

"${compose[@]}" up -d --no-deps nginx
code() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }
for i in $(seq 1 30); do [ "$(code http://localhost:18080/health)" = 200 ] && break; sleep 2; done
[ "$(code http://localhost:18080/health)" = 200 ] && ok "nginx answers" || bad "nginx does not answer"
for path in /cph/api/v1/bootstrap /cph/api/v1/bootstrap/ /cph/api/v1//bootstrap '/cph/api/v1/%62ootstrap' /cph/api/v1/x/../bootstrap; do
  c="$(code --path-as-is -X POST "http://localhost:18080$path")"
  [ "$c" = 404 ] && ok "POST $path is refused" || bad "POST $path: HTTP $c"
done

[ $fails -eq 0 ] && echo "all passed" || { "${compose[@]}" logs --tail=40; echo "$fails failed"; exit 1; }
