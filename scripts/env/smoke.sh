#!/usr/bin/env bash
# Checks a running environment: each seeded account signs in with nothing left to accept, and only
# healer A may use the end-to-end cleanup. Prints no password or token.
# Usage: bash scripts/env/smoke.sh <env-file> <base-url>
set -euo pipefail
file="${1:?usage: smoke.sh <env-file> <base-url>}"
base="${2:?usage: smoke.sh <env-file> <base-url>}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
value() { sed -n "s/^$1=//p" "$file" | head -n 1 | sed "s/^'\(.*\)'$/\1/"; }
# request <curl arguments>: prints the status code, leaves the body and headers in $tmp.
request() { curl -s -o "$tmp/body" -D "$tmp/headers" -w '%{http_code}' --max-time 30 "$@" || true; }

for i in $(seq 1 30); do
  [ "$(request "$base/cph/actuator/health")" = 200 ] && break
  sleep 2
done

for account in admin:ADMIN_PASSWORD healer.a:HEALER_A_PASSWORD healer.b:HEALER_B_PASSWORD; do
  name="${account%:*}"
  # The body goes on stdin so the password is in no argument list.
  code="$(EMAIL="$name@uat.example.com" PW="$(value "${account#*:}")" jq -nc '{email: env.EMAIL, password: env.PW}' |
    request -H 'Content-Type: application/json' --data-binary @- "$base/cph/api/v1/auth/login")"
  cookie="$(tr -d '\r' < "$tmp/headers" | sed -n 's/^[Ss]et-[Cc]ookie: \(accessToken=[^;]*\).*/\1/p' | head -n 1)"
  if [ "$code" != 200 ] || [ -z "$cookie" ]; then
    bad "$name: sign-in gave HTTP $code"
    continue
  fi
  ok "$name signs in"

  code="$(request -H "Cookie: $cookie" "$base/cph/api/v1/consents/outstanding")"
  if [ "$code" = 200 ] && [ "$(jq -c . "$tmp/body")" = '[]' ]; then ok "$name has nothing to accept"
  else bad "$name: outstanding consents, HTTP $code"; fi

  code="$(request -X POST -H "Cookie: $cookie" "$base/cph/api/v1/internal/e2e/token")"
  case "$name:$code" in
    healer.a:200) ok "healer.a gets a cleanup token" ;;
    healer.a:*) bad "healer.a: cleanup token gave HTTP $code" ;;
    *:200) bad "$name must not get a cleanup token" ;;
    *) ok "$name is refused a cleanup token" ;;
  esac
done

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
