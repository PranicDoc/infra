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
head() { say ""; say "### $1"; }

value() { sed -n "s/^$1=//p" "$file" | head -n 1 | sed "s/^'\(.*\)'$/\1/"; }

# request METHOD URL [curl args...]: echoes status code; body in $tmp/body, headers in $tmp/headers.
request() {
  local method="$1" url="$2"; shift 2
  curl -s -o "$tmp/body" -D "$tmp/headers" -w '%{http_code}' --max-time 30 \
    -X "$method" "$@" "$url" 2>/dev/null || echo "000"
}

# login EMAIL PASSWORD -> prints the accessToken cookie (name=value) on stdout, empty on failure.
login() {
  local email="$1" pw="$2" code cookie
  code="$(EMAIL="$email" PW="$pw" jq -nc '{email: env.EMAIL, password: env.PW}' |
    request POST "$base/cph/api/v1/auth/login" -H 'Content-Type: application/json' --data-binary @-)"
  [ "$code" = 200 ] || { echo ""; return; }
  tr -d '\r' < "$tmp/headers" | sed -n 's/^[Ss]et-[Cc]ookie: \(accessToken=[^;]*\).*/\1/p' | head -n 1
}

hdr() { tr -d '\r' < "$tmp/headers" | grep -i "^$1:" | head -n 1 | cut -d' ' -f2-; }

say "# Healing Ark — security checks against the ephemeral stack"
say ""
say "Target: \`$base\` (nginx in front of the UI and the cph API). Throwaway stack, seeded accounts, no real data."
say "Run: $(date -u '+%Y-%m-%d %H:%M UTC')"

# ----------------------------------------------------------------------------
head "Browser security headers"
# Home page (served by the UI through nginx)
request GET "$base/" >/dev/null
for h in "Strict-Transport-Security:HSTS" "X-Content-Type-Options:nosniff" "X-Frame-Options:clickjacking protection"; do
  name="${h%%:*}"; label="${h#*:}"
  if [ -n "$(hdr "$name")" ]; then PASS "Home page sends $name ($label)"; else FAIL "Home page: no $name ($label)"; fi
done
[ -n "$(hdr Content-Security-Policy)" ] && PASS "Home page sends Content-Security-Policy" || WARN "Home page: no Content-Security-Policy"
# An API response
request GET "$base/cph/actuator/health" >/dev/null
for h in "Strict-Transport-Security:HSTS" "X-Content-Type-Options:nosniff" "X-Frame-Options:framing"; do
  name="${h%%:*}"; label="${h#*:}"
  if [ -n "$(hdr "$name")" ]; then PASS "API sends $name ($label)"; else WARN "API: no $name ($label)"; fi
done

# ----------------------------------------------------------------------------
head "Session cookies (CSRF surface)"
a_pw="$(value HEALER_A_PASSWORD)"
request POST "$base/cph/api/v1/auth/login" -H 'Content-Type: application/json' \
  --data-binary "$(EMAIL=healer.a@uat.example.com PW="$a_pw" jq -nc '{email: env.EMAIL, password: env.PW}')" >/dev/null
setcookies="$(tr -d '\r' < "$tmp/headers" | grep -i '^set-cookie:')"
for c in accessToken refreshToken; do
  line="$(echo "$setcookies" | grep -i "set-cookie: $c=" | head -n 1)"
  if [ -z "$line" ]; then WARN "$c: no Set-Cookie seen on login"; continue; fi
  echo "$line" | grep -qi 'HttpOnly'  && PASS "$c: HttpOnly" || FAIL "$c: not HttpOnly (readable by JS)"
  echo "$line" | grep -qi 'Secure'    && PASS "$c: Secure"   || WARN "$c: not Secure (expected over plain HTTP in CI)"
  samesite="$(echo "$line" | grep -io 'SameSite=[A-Za-z]*' | head -n 1)"
  case "$samesite" in
    [Ss]ame[Ss]ite=[Ss]trict|[Ss]ame[Ss]ite=[Ll]ax) PASS "$c: $samesite (cross-site forms will not send it)";;
    [Ss]ame[Ss]ite=[Nn]one) FAIL "$c: SameSite=None — other sites' forms send it (CSRF risk)";;
    *) WARN "$c: no SameSite attribute (browser default applies)";;
  esac
done

# ----------------------------------------------------------------------------
head "CORS"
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
head "Exposed paths (unauthenticated)"
blocked() { # path  -> expect NOT 200 (401/403/404 all fine)
  local code; code="$(request GET "$base$1")"
  if [ "$code" = 200 ]; then FAIL "$1 reachable unauthenticated (HTTP 200)"; else PASS "$1 blocked (HTTP $code)"; fi
}
for p in /cph/actuator/env /cph/actuator/heapdump /cph/actuator/configprops /cph/actuator/mappings \
         /cph/actuator/prometheus /cph/swagger-ui/index.html /cph/v3/api-docs /.env /.git/config; do
  blocked "$p"
done
code="$(request POST "$base/cph/api/v1/internal/e2e/token")"
if [ "$code" = 200 ]; then FAIL "e2e cleanup token mintable unauthenticated (HTTP 200)"; else PASS "e2e cleanup token refused unauthenticated (HTTP $code)"; fi

# ----------------------------------------------------------------------------
head "Authentication required"
code="$(request GET "$base/cph/api/v1/patients")"
case "$code" in 401|403) PASS "Patient list refused without a session (HTTP $code)";; 200) FAIL "Patient list returned without a session (HTTP 200)";; *) WARN "Patient list without a session gave HTTP $code";; esac

# ----------------------------------------------------------------------------
head "Cross-account access (A01 / IDOR)"
b_pw="$(value HEALER_B_PASSWORD)"
cookie_a="$(login healer.a@uat.example.com "$a_pw")"
cookie_b="$(login healer.b@uat.example.com "$b_pw")"
if [ -z "$cookie_a" ] || [ -z "$cookie_b" ]; then
  WARN "Could not sign in both healer accounts; skipped the cross-account test"
else
  # Healer A creates a patient.
  body="$(jq -nc '{firstName:"Idor",lastName:"Probe",contact:"9000000001"}')"
  code="$(request POST "$base/cph/api/v1/patients" -H "Cookie: $cookie_a" -H 'Content-Type: application/json' --data-binary "$body")"
  pid="$(jq -r '.id // .patientId // empty' "$tmp/body" 2>/dev/null)"
  if [ "$code" != 200 ] && [ "$code" != 201 ]; then
    WARN "Could not create a patient as healer A (HTTP $code); skipped the cross-account test"
  elif [ -z "$pid" ]; then
    WARN "Created a patient as healer A but found no id in the response; skipped the cross-account test"
  else
    say "- (healer A created patient \`$pid\`)"
    # Healer B tries to read it.
    code="$(request GET "$base/cph/api/v1/patients/$pid" -H "Cookie: $cookie_b")"
    case "$code" in
      403|404) PASS "Healer B cannot read healer A's patient (HTTP $code)";;
      200) FAIL "Healer B READ healer A's patient (HTTP 200) — broken object-level access control";;
      *) WARN "Healer B reading A's patient gave HTTP $code";;
    esac
    # Healer B tries to delete it.
    code="$(request DELETE "$base/cph/api/v1/patients/$pid" -H "Cookie: $cookie_b")"
    case "$code" in
      403|404) PASS "Healer B cannot delete healer A's patient (HTTP $code)";;
      200|204) FAIL "Healer B DELETED healer A's patient (HTTP $code) — broken access control";;
      *) WARN "Healer B deleting A's patient gave HTTP $code";;
    esac
    # Healer B's own list must not contain A's patient.
    request GET "$base/cph/api/v1/patients" -H "Cookie: $cookie_b" >/dev/null
    if grep -q "$pid" "$tmp/body" 2>/dev/null; then
      FAIL "Healer A's patient appears in healer B's list — tenant isolation leak"
    else
      PASS "Healer A's patient is not in healer B's list"
    fi
    # Clean up (best effort) as A.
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
# A FAIL is a real finding to report, not a broken run, so the step itself stays green.
exit 0
