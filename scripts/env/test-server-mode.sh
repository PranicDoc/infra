#!/usr/bin/env bash
# What a server environment adds: nginx with TLS in front of the app and the storage. Uses the
# placeholder certificate; getting a real one needs a public domain. Needs Docker.
# Run: bash scripts/env/test-server-mode.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/scripts/env/test-placeholders.sh"
export COMPOSE_PROJECT_NAME=uat-server-test HTTP_PORT=18080 HTTPS_PORT=18443 STORAGE_BIND=18333
export NGINX_CONF=server NGINX_STORAGE_ALIAS=s3.test NGINX_BUCKET_ALIAS=pranicdoc-uat.s3.test
compose=(docker compose -f "$ROOT/uat/docker-compose.yml")
cleanup() { "${compose[@]}" --profile tools down -v >/dev/null 2>&1 || true; }
trap cleanup EXIT
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

bash "$ROOT/scripts/env/cert.sh" --placeholder /dev/null
bash "$ROOT/scripts/env/cert.sh" --placeholder /dev/null && ok "the placeholder can be asked for twice"
"${compose[@]}" up -d storage
"${compose[@]}" run --rm -T storage-init
"${compose[@]}" up -d --no-deps nginx

code() { curl -s -k -o /dev/null -w '%{http_code}' "$@" || true; }
app=(--resolve app.test:18443:127.0.0.1)
for i in $(seq 1 30); do [ "$(code "${app[@]}" https://app.test:18443/health)" = 200 ] && break; sleep 2; done
[ "$(code "${app[@]}" https://app.test:18443/health)" = 200 ] && ok "the app name answers over TLS" || bad "no TLS answer"
[ "$(code "${app[@]}" -X POST https://app.test:18443/cph/api/v1/bootstrap)" = 404 ] && ok "bootstrap is refused over TLS" || bad "bootstrap reachable"
location="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: app.test' http://localhost:18080/health || true)"
[ "$location" = "301 https://app.test/health" ] && ok "plain HTTP redirects" || bad "HTTP: $location"

"${compose[@]}" run --rm -T --no-deps --entrypoint sh certbot -c \
  'mkdir -p /var/www/certbot/.well-known/acme-challenge && echo probe > /var/www/certbot/.well-known/acme-challenge/probe' </dev/null
[ "$(curl -s http://localhost:18080/.well-known/acme-challenge/probe || true)" = probe ] \
  && ok "certificate challenges are served over HTTP" || bad "challenge not served"

# Signed links through nginx: inside the network the two storage names are nginx.
if "${compose[@]}" run --rm -T --no-deps --entrypoint bash storage-init -s <<'INNER'
set -euo pipefail
export AWS_DEFAULT_REGION=auto
head -c 100000 /dev/urandom > /tmp/sent
aws configure set default.s3.addressing_style virtual
aws --no-verify-ssl --endpoint-url https://s3.test s3 cp /tmp/sent "s3://$BUCKET/a/report.pdf" >/dev/null 2>&1
url="$(aws --endpoint-url https://s3.test s3 presign "s3://$BUCKET/a/report.pdf" --expires-in 300)"
case "$url" in https://pranicdoc-uat.s3.test/*X-Amz-Signature=*) ;; *) echo "unexpected link: ${url%%\?*}"; exit 1 ;; esac
code="$(curl -s -k -o /tmp/body -w '%{http_code}' "$url")"
[ "$code" = 200 ] || { echo "download: HTTP $code"; exit 1; }
[ "$(sha256sum < /tmp/body)" = "$(sha256sum < /tmp/sent)" ] || { echo "download differs"; exit 1; }
code="$(curl -s -k -o /dev/null -w '%{http_code}' "https://s3.test/$BUCKET/a/report.pdf")"
[ "$code" = 403 ] || { echo "anonymous download: HTTP $code"; exit 1; }
INNER
then ok "signed upload and download through nginx"; else bad "storage through nginx"; fi

[ $fails -eq 0 ] && echo "all passed" || { "${compose[@]}" logs --tail=40 nginx storage; echo "$fails failed"; exit 1; }
