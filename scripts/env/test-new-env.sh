#!/usr/bin/env bash
# new-env.sh with ssh, ansible, GitHub and Cloudflare replaced by stubs that record what they were asked.
# Needs jq. Run: bash scripts/env/test-new-env.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

stub() { cat > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
# args.log: one line per call, arguments only. stdin.log: what was passed on stdin or in a file.
stub ssh-keygen <<'S'
#!/usr/bin/env bash
echo "ssh-keygen $*" >> "$LOG/args.log"
case " $* " in
  *" -y "*) echo "ssh-ed25519 AAAAPUB" ;;
  *) while [ $# -gt 0 ]; do [ "$1" = -f ] && f="$2"; shift; done
     echo GENERATED-PRIVATE-KEY > "$f"; echo "ssh-ed25519 AAAAPUB" > "$f.pub" ;;
esac
S
stub ssh-keyscan <<'S'
#!/usr/bin/env bash
echo "ssh-keyscan $*" >> "$LOG/args.log"
S
stub getent <<'S'
#!/usr/bin/env bash
echo "203.0.113.7 STREAM $2"
S
stub gh <<'S'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG/args.log"
case "$1 ${2-}" in
  "secret set") { printf '%s %s: ' "$3" "$*"; cat; echo; } >> "$LOG/stdin.log" ;;
  "api -X") [[ "$*" != *"/${REFUSE_ENV:-none}/environments/"* ]] || exit 1 ;;
esac
S
stub curl <<'S'
#!/usr/bin/env bash
echo "curl $*" >> "$LOG/args.log"
url=""; method=GET
for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
for m in POST PUT; do [[ " $* " != *" -X $m "* ]] || method=$m; done
[ $method = GET ] || { while [ $# -gt 0 ]; do [ "$1" != --data ] || echo "$2" >> "$LOG/dns.log"; shift; done; }
case "$url" in
  https://ghcr.io/token*) echo '{"token":"pull-token"}' ;;
  */tags/list*) echo '{"tags":["latest","v0.9.0","v0.10.1","sha-abc"]}' ;;
  */zones\?*) echo '{"success":true,"result":[{"id":"zone1"}]}' ;;
  *) echo '{"success":true,"result":[]}' ;;
esac
S
stub ansible-playbook <<'S'
#!/usr/bin/env bash
echo "ansible-playbook $*" >> "$LOG/args.log"
for a in "$@"; do case "$a" in @*) cp "${a#@}" "$LOG/vars.json" ;; esac; done
out="$(jq -r .outputs_file "$LOG/vars.json" | tr -d '\r')"
echo '{"admin":{"username":"admin@uat.example.com","password":"ADMIN-OUT"},"healer_a":{"username":"healer.a@uat.example.com","password":"HEALER-OUT"}}' > "$out"
S

# run <log dir> VAR=value...: new-env.sh with only these inputs.
run() {
  local log="$tmp/$1"; shift
  rm -rf "$log"; mkdir -p "$log"; : > "$log/args.log"; : > "$log/stdin.log"; : > "$log/dns.log"
  env -i PATH="$tmp/bin:$PATH" HOME="$log" LOG="$log" SYSTEMROOT="${SYSTEMROOT-}" TMPDIR="$tmp" \
    "$@" bash "$ROOT/scripts/env/new-env.sh" ${ARGS-} > "$log/out" 2>&1
}
good=(ENV_NAME=uat ENV_HOST=203.0.113.7 ENV_DOMAIN=app-uat.healingark.in ENV_ROOT_PASSWORD=ROOT-SECRET
  GH_TOKEN=GH-SECRET REGISTRY_USER=someone REGISTRY_TOKEN=REG-SECRET)
refused() { # refused <what> VAR=value...
  local what="$1"; shift
  if run refused "${good[@]}" "$@"; then bad "$what is accepted"
  elif [ -s "$tmp/refused/args.log" ]; then bad "$what: something ran first: $(head -n 1 "$tmp/refused/args.log")"
  else ok "$what is refused before anything runs"; fi
}
refused "the name prod" ENV_NAME=prod
refused "a capital letter" ENV_NAME=Prod
refused "a space in the name" "ENV_NAME=a b"
refused "an empty name" ENV_NAME=
refused "a foreign domain" ENV_DOMAIN=app.example.com
refused "prod's domain" ENV_DOMAIN=app.healingark.in
refused "no password and no key" ENV_ROOT_PASSWORD=
refused "a quote in a typed secret" "ADMIN_PASSWORD=a'b"
refused "a line break in a typed secret" $'MAIL_PASSWORD=a\nb'

# Dry run
ARGS=--dry-run run dry "${good[@]}" && ok "dry run succeeds" || bad "dry run fails: $(cat "$tmp/dry/out")"
grep -qE '^(ansible-playbook|gh (secret|variable|api)|curl .* -X (POST|PUT))' "$tmp/dry/args.log" \
  && bad "dry run changes something" || ok "dry run changes nothing"

# A first run
run first "${good[@]}" ADMIN_PASSWORD='typed $1 #x' && ok "first run succeeds" || bad "first run fails: $(cat "$tmp/first/out")"
log="$tmp/first"
for repo in infra cph pdfWorker credit-service infra-ops; do
  for name in VM_HOST_UAT VM_USER_UAT VM_SSH_KEY_UAT; do
    grep -q "^gh secret set $name -R PranicDoc/$repo\$" "$log/args.log" || bad "$name is not set in $repo"
  done
done
grep -q '^gh variable set E2E_BASE_URL_UAT -R PranicDoc/cph --body https://app-uat.healingark.in$' "$log/args.log" \
  && ok "E2E_BASE_URL_UAT set" || bad "E2E_BASE_URL_UAT not set"
grep -q '^E2E_PASSWORD_UAT .*: HEALER-OUT$' "$log/stdin.log" && ok "the healer's password reaches cph" || bad "no E2E password"
grep -qE 'SECRET|typed \$1|HEALER-OUT|ADMIN-OUT|GENERATED-PRIVATE' "$log/args.log" "$log/out" \
  && bad "a secret is in an argument or in the output" || ok "no secret in arguments or output"
[ "$(jq -r .secrets.ADMIN_PASSWORD "$log/vars.json" | tr -d '\r')" = 'typed $1 #x' ] && ok "the typed password reaches the server as typed" || bad "typed password changed"
[ "$(jq -r .images.cph "$log/vars.json" | tr -d '\r')" = ghcr.io/pranicdoc/cph:v0.10.1 ] && ok "newest released image" || bad "wrong image: $(jq -c .images "$log/vars.json")"
[ "$(jq -r .ansible_password "$log/vars.json" | tr -d '\r')" = ROOT-SECRET ] && ok "password sign-in for the first run" || bad "no password"
grep -q 'environments' "$log/args.log" && bad "a GitHub environment was touched" || ok "no GitHub environment"
grep -q '^gh variable delete VM_USE_ENVIRONMENT_UAT -R PranicDoc/cph$' "$log/args.log" && ok "an old environment switch is removed" || bad "switch not removed"
grep -q 'app-uat.healingark.in' "$log/out" && grep -q 'pranicdoc-uat.s3.app-uat.healingark.in' "$log/out" && ok "DNS records are printed" || bad "records not printed"

# A second run with the stored key
run again "${good[@]}" ENV_ROOT_PASSWORD= ENV_SSH_KEY=STORED-PRIVATE-KEY && ok "a second run needs no password" || bad "second run fails: $(cat "$tmp/again/out")"
grep -q '^ssh-keygen -t' "$tmp/again/args.log" && bad "a new key was generated" || ok "the stored key is used"

# With a GitHub environment
run ghenv "${good[@]}" USE_GH_ENVIRONMENT=true && ok "environment run succeeds" || bad "environment run fails: $(cat "$tmp/ghenv/out")"
log="$tmp/ghenv"
grep -q '^gh secret set VM_HOST_UAT -R PranicDoc/cph --env uat$' "$log/args.log" && ok "secrets go into the environment" || bad "not in the environment"
grep -q '^gh secret set VM_SSH_KEY_UAT -R PranicDoc/infra-ops$' "$log/args.log" && ok "infra-ops keeps a repository secret" || bad "infra-ops secret missing"
last_play="$(grep -n '^ansible-playbook' "$log/args.log" | tail -n 1 | cut -d: -f1)"
switch="$(grep -n '^gh variable set VM_USE_ENVIRONMENT_UAT' "$log/args.log" | head -n 1 | cut -d: -f1)"
[ -n "$switch" ] && [ "$switch" -gt "$last_play" ] && ok "the switch is set after the server is ready" || bad "switch missing or early"
if run refuse "${good[@]}" USE_GH_ENVIRONMENT=true REFUSE_ENV=pdfWorker; then bad "a refused environment is ignored"
else
  grep -q pdfWorker "$tmp/refuse/out" && ! grep -qE '^(ansible-playbook|gh secret)' "$tmp/refuse/args.log" \
    && ok "a repository without environments stops the run first" || bad "refusal: $(cat "$tmp/refuse/out")"
fi

# Cloudflare
run dns "${good[@]}" CLOUDFLARE_API_TOKEN=CF-SECRET && ok "run with a DNS token succeeds" || bad "DNS run fails: $(cat "$tmp/dns/out")"
[ "$(tr -d '\r' < "$tmp/dns/dns.log" | jq -r 'select(.proxied == false and .type == "A" and .content == "203.0.113.7") | .name' | tr -d '\r' | sort | tr '\n' ' ')" \
  = "app-uat.healingark.in pranicdoc-uat.s3.app-uat.healingark.in s3.app-uat.healingark.in " ] \
  && ok "three unproxied A records" || bad "records: $(cat "$tmp/dns/dns.log")"
grep -q CF-SECRET "$tmp/dns/args.log" "$tmp/dns/out" && bad "the DNS token is visible" || ok "the DNS token stays hidden"

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
