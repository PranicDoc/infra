#!/usr/bin/env bash
# The storage library signs download links in virtual-host form (<bucket>.<endpoint>) for region
# "auto", and both the browser and cph open them. Starts the stack's storage and proves those links
# work, and that nothing else does. Needs Docker.
# Run: bash scripts/env/test-storage.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export STORAGE_HOST=s3.test STORAGE_BUCKET=pranicdoc-uat
export STORAGE_ACCESS_KEY=uat-test STORAGE_SECRET_KEY
STORAGE_SECRET_KEY="$(openssl rand -hex 24)"
export CI_STORAGE_ALIAS=s3.test CI_BUCKET_ALIAS=pranicdoc-uat.s3.test
compose=(docker compose -p uat-storage-test -f "$ROOT/uat/docker-compose.yml")
cleanup() { "${compose[@]}" --profile tools down -v >/dev/null 2>&1 || true; }
trap cleanup EXIT

"${compose[@]}" up -d storage
"${compose[@]}" run --rm -T storage-init

# Inside the compose network, where s3.test and pranicdoc-uat.s3.test are aliases of storage.
"${compose[@]}" run --rm -T --no-deps --entrypoint bash storage-init -s <<'INNER'
set -euo pipefail
export AWS_DEFAULT_REGION=auto
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
status() { curl -s -o /tmp/body -w '%{http_code}' "$1"; }
head -c 100000 /dev/urandom > /tmp/sent

aws configure set default.s3.addressing_style path
if aws --endpoint-url http://s3.test:8333 s3 cp /tmp/sent "s3://$BUCKET/a/report.pdf" >/dev/null; then
  ok "path-style upload"
else
  bad "path-style upload"
fi

aws configure set default.s3.addressing_style virtual
url="$(aws --endpoint-url http://s3.test:8333 s3 presign "s3://$BUCKET/a/report.pdf" --expires-in 300)"
case "$url" in http://pranicdoc-uat.s3.test:8333/*X-Amz-Signature=*) ok "link is virtual-host and signed" ;; *) bad "unexpected link: ${url%%\?*}" ;; esac
code="$(status "$url")"
if [ "$code" = 200 ] && cmp -s /tmp/body /tmp/sent; then ok "presigned download returns the same bytes"; else bad "presigned download: HTTP $code, sent $(wc -c < /tmp/sent) bytes, got $(wc -c < /tmp/body)"; echo "got: $(head -c 300 /tmp/body | tr -c "[:print:]\n" .)"; aws --endpoint-url http://s3.test:8333 s3api head-object --bucket "$BUCKET" --key a/report.pdf; fi

last="${url: -1}"; other=0; [ "$last" = 0 ] && other=1
code="$(status "${url%?}$other")"
[ "$code" = 403 ] && ok "altered signature is refused" || bad "altered signature: HTTP $code"

code="$(status "http://pranicdoc-uat.s3.test:8333/a/report.pdf")"
[ "$code" = 403 ] && ok "anonymous download is refused (virtual host)" || bad "anonymous virtual-host download: HTTP $code"
code="$(status "http://s3.test:8333/$BUCKET/a/report.pdf")"
[ "$code" = 403 ] && ok "anonymous download is refused (path)" || bad "anonymous path download: HTTP $code"

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
INNER
