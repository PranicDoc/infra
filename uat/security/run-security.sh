#!/usr/bin/env bash
# Security checks against a running throwaway stack (uat/). Read-only HTTP probes plus a
# cross-account access-control (IDOR) test using the seeded healer accounts. Active attack
# traffic (ZAP) is run separately by the workflow. Nothing here touches production.
# Usage: bash uat/security/run-security.sh <env-file> <base-url>
set -uo pipefail

file="${1:?usage: run-security.sh <env-file> <base-url>}"
base="${2:?usage: run-security.sh <env-file> <base-url>}"

OUT="${SECURITY_REPORT:-$PWD/security-report.md}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pass=0; warn=0; fail=0
: > "$OUT"
say()  { echo "$1"; echo "$1" >> "$OUT"; }
PASS() { pass=$((pass+1)); say "- **PASS** $1"; }
WARN() { warn=$((warn+1)); say "- **WARN** $1"; }
FAIL() { fail=$((fail+1)); say "- **FAIL** $1"; }
section() { say ""; say "### $1"; }

value() { sed -n "s/^$1=//p" "$file" | head -n 1 | sed "s/^'\(.*\)'$/\1/"; }

# request METHOD URL [curl args...]: echoes status code; body in $tmp/body, headers in $tmp/headers.
request() {
  local method="$1" url="$2"; shift 2
  curl -s -o "$tmp/body" -D "$tmp/headers" -w '%{http_code}' --max-time 30 \
    -X "$method" "$@" "$url" 2>/dev/null || echo "000"
}

hdr() { tr -d '\r' < "$tmp/headers" | grep -i "^$1:" | head -n 1 | cut -d' ' -f2-; }

# auth EMAIL PASSWORD: sets AUTH_CODE (login HTTP status) and AUTH_COOKIE (accessToken=... or empty).
AUTH_CODE=""; AUTH_COOKIE=""
auth() {
  local json; json="$(EMAIL="$1" PW="$2" jq -nc '{email: env.EMAIL, password: env.PW}')"
  AUTH_CODE="$(request POST "$base/cph/api/v1/auth/login" -H 'Content-Type: application/json' --data-binary "$json")"
  AUTH_COOKIE="$(tr -d '\r' < "$tmp/headers" | sed -n 's/^[Ss]et-[Cc]ookie: \(accessToken=[^;]*\).*/\1/p' | head -n 1)"
}

say "# Healing Ark — security checks against the ephemeral stack"
say ""
say "Target: \`$base\` (nginx in front of the UI and the cph API). Throwaway stack, seeded accounts, no real data."
say "Run: $(date -u '+%Y-%m-%d %H:%M UTC')"

# ----------------------------------------------------------------------------
section "Browser security headers"
request GET "$base/" >/dev/null
for h in "Strict-Transport-Security:HSTS" "X-Content-Type-Options:nosniff" "X-Frame-Options:clickjacking protection"; do
  name="${h%%:*}"; label="${h#*:}"
  if [ -n "$(hdr "$name")" ]; then PASS "Home page sends $name ($label)"; else FAIL "Home page: no $name ($label)"; fi
done
[ -n "$(hdr Content-Security-Policy)" ] && PASS "Home page sends Content-Security-Policy" || WARN "Home page: no Content-Security-Policy"
request GET "$base/cph/actuator/health" >/dev/null
for h in "Strict-Transport-Security:HSTS" "X-Content-Type-Options:nosniff" "X-Frame-Options:framing"; do
  name="${h%%:*}"; label="${h#*:}"
  if [ -n "$(hdr "$name")" ]; then PASS "API sends $name ($label)"; else WARN "API: no $name ($label)"; fi
done

# ----------------------------------------------------------------------------
section "Session cookies (CSRF surface)"
auth healer.a@uat.example.com "$(value HEALER_A_PASSWORD)"
say "- (login as healer.a returned HTTP ${AUTH_CODE})"
if [ "$AUTH_CODE" != 200 ]; then
  WARN "Could not sign in to inspect cookies (HTTP $AUTH_CODE); skipped the cookie checks"
else
  # Show the raw Set-Cookie lines with the secret values redacted.
  while IFS= read -r l; do [ -n "$l" ] && say "  - \`$(printf '%s' "$l" | sed -E 's/((access|refresh)Token=)[^;]*/\1<redacted>/')\`"; done \
    < <(tr -d '\r' < "$tmp/headers" | grep -i '^set-cookie:')
  for c in accessToken refreshToken; do
    line="$(tr -d '\r' < "$tmp/headers" | grep -i "^set-cookie: $c=" | head -n 1)"
    if [ -z "$line" ]; then WARN "$c: no Set-Cookie seen on login"; continue; fi
    echo "$line" | grep -qi 'HttpOnly' && PASS "$c: HttpOnly" || FAIL "$c: not HttpOnly (readable by JS)"
    echo "$line" | grep -qi 'Secure'   && PASS "$c: Secure"   || WARN "$c: not Secure (expected over plain HTTP in CI; prod serves HTTPS)"
    samesite="$(echo "$line" | grep -io 'SameSite=[A-Za-z]*' | head -n 1)"
    case "$samesite" in
      [Ss]ame[Ss]ite=[Ss]trict|[Ss]ame[Ss]ite=[Ll]ax) PASS "$c: $samesite (cross-site forms will not send it)";;
      [Ss]ame[Ss]ite=[Nn]one) FAIL "$c: SameSite=None — other sites' forms send it (CSRF risk)";;
      *) WARN "$c: no SameSite attribute (browser default applies)";;
    esac
  done
fi

# ----------------------------------------------------------------------------
section "CORS"
for origin in "https://evil.example" "null"; do
  request GET "$base/cph/api/v1/auth/login" -H "Origin: $origin" >/dev/null
  acao="$(hdr Access-Control-Allow-Origin)"
  if [ "$acao" = "$origin" ] || [ "$acao" = "*" ]; then
    FAIL "Origin '$origin' is allowed (Access-Control-Allow-Origin: $acao)"
  else
    PASS "Origin '$origin' not reflected (Access-Control-Allow-Origin: ${acao:-none})"
  fi
done

# ----------------------------------------------------------------------------
section "Exposed paths (unauthenticated)"
# Server endpoints: any non-200 means blocked; a 200 would be a real leak.
blocked() {
  local code; code="$(request GET "$base$1")"
  if [ "$code" = 200 ]; then FAIL "$1 reachable unauthenticated (HTTP 200)"; else PASS "$1 blocked (HTTP $code)"; fi
}
for p in /cph/actuator/env /cph/actuator/heapdump /cph/actuator/configprops /cph/actuator/mappings \
         /cph/actuator/prometheus /cph/swagger-ui/index.html /cph/v3/api-docs; do
  blocked "$p"
done
# Dotfiles at the web root: the SPA catch-all returns index.html (HTTP 200) for unknown paths,
# which is NOT a leak. Only flag a 200 whose body is the real file, not the SPA.
dotfile() {
  local code; code="$(request GET "$base$1")"
  if [ "$code" != 200 ]; then PASS "$1 blocked (HTTP $code)"; return; fi
  if grep -qiE '<!doctype html|<html|<div id=.?root' "$tmp/body"; then
    PASS "$1 returns the SPA page, not the file (HTTP 200)"
  else
    FAIL "$1 returns non-SPA content (HTTP 200) — possible file exposure"
  fi
}
dotfile /.env
dotfile /.git/config
code="$(request POST "$base/cph/api/v1/internal/e2e/token")"
if [ "$code" = 200 ]; then FAIL "e2e cleanup token mintable unauthenticated (HTTP 200)"; else PASS "e2e cleanup token refused unauthenticated (HTTP $code)"; fi

# ----------------------------------------------------------------------------
section "Authentication required"
code="$(request GET "$base/cph/api/v1/patients")"
case "$code" in 401|403) PASS "Patient list refused without a session (HTTP $code)";; 200) FAIL "Patient list returned without a session (HTTP 200)";; *) WARN "Patient list without a session gave HTTP $code";; esac

# ----------------------------------------------------------------------------
section "Cross-account access (A01 / IDOR)"
auth healer.a@uat.example.com "$(value HEALER_A_PASSWORD)"; code_a="$AUTH_CODE"; cookie_a="$AUTH_COOKIE"
auth healer.b@uat.example.com "$(value HEALER_B_PASSWORD)"; code_b="$AUTH_CODE"; cookie_b="$AUTH_COOKIE"
say "- (healer.a login HTTP $code_a, healer.b login HTTP $code_b)"
if [ -z "$cookie_a" ] || [ -z "$cookie_b" ]; then
  WARN "Could not sign in both healer accounts (A=$code_a B=$code_b); skipped the cross-account test"
else
  body="$(jq -nc '{firstName:"Idor",lastName:"Probe",contact:"9000000001"}')"
  code="$(request POST "$base/cph/api/v1/patients" -H "Cookie: $cookie_a" -H 'Content-Type: application/json' --data-binary "$body")"
  pid="$(jq -r '.id // .patientId // empty' "$tmp/body" 2>/dev/null)"
  if [ "$code" != 200 ] && [ "$code" != 201 ]; then
    WARN "Could not create a patient as healer A (HTTP $code); skipped the cross-account test"
  elif [ -z "$pid" ]; then
    WARN "Created a patient as healer A but found no id in the response (HTTP $code); skipped the cross-account test"
  else
    say "- (healer A created patient \`$pid\`)"
    code="$(request GET "$base/cph/api/v1/patients/$pid" -H "Cookie: $cookie_b")"
    case "$code" in
      403|404) PASS "Healer B cannot read healer A's patient (HTTP $code)";;
      200) FAIL "Healer B READ healer A's patient (HTTP 200) — broken object-level access control";;
      *) WARN "Healer B reading A's patient gave HTTP $code";;
    esac
    code="$(request DELETE "$base/cph/api/v1/patients/$pid" -H "Cookie: $cookie_b")"
    case "$code" in
      403|404) PASS "Healer B cannot delete healer A's patient (HTTP $code)";;
      200|204) FAIL "Healer B DELETED healer A's patient (HTTP $code) — broken access control";;
      *) WARN "Healer B deleting A's patient gave HTTP $code";;
    esac
    request GET "$base/cph/api/v1/patients" -H "Cookie: $cookie_b" >/dev/null
    if grep -q "$pid" "$tmp/body" 2>/dev/null; then
      FAIL "Healer A's patient appears in healer B's list — tenant isolation leak"
    else
      PASS "Healer A's patient is not in healer B's list"
    fi
    request DELETE "$base/cph/api/v1/patients/$pid" -H "Cookie: $cookie_a" >/dev/null
  fi
fi

# ----------------------------------------------------------------------------
say ""
say "## Summary"
say ""
say "- PASS: $pass"
say "- WARN: $warn"
say "- FAIL: $fail"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$OUT" >> "$GITHUB_STEP_SUMMARY"; fi
echo "security checks done: $pass passed, $warn warnings, $fail failed"
exit 0
