#!/usr/bin/env bash
# gen-env.sh fills an environment's .env: generates what is missing, never replaces what is there,
# and never prints a value. Run: bash scripts/env/test-gen-env.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GEN="$ROOT/scripts/env/gen-env.sh"
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
T="$(mktemp -d)"
trap 'rm -r "$T"' EXIT
# The test decides what is "given": nothing from the caller's shell.
unset ADMIN_PASSWORD HEALER_A_PASSWORD HEALER_B_PASSWORD MAIL_HOST MAIL_USERNAME MAIL_PASSWORD HARNESS_FME_SDK_KEY
# value <file> <key> — what sits between the quotes
value() { sed -n "s/^$2='\(.*\)'$/\1/p" "$1"; }

E="$T/new.env"
out="$(bash "$GEN" "$E" 2>&1)" || bad "gen-env.sh failed: $out"
missing=""
for k in POSTGRES_PASSWORD JWT_SECRET TEMPLATE_JWT_SECRET REDIS_PASSWORD ENCRYPTION_KEY INTERNAL_API_KEY CREDIT_API_KEY STORAGE_ACCESS_KEY \
  STORAGE_SECRET_KEY STORAGE_BUCKET ADMIN_PASSWORD HEALER_A_PASSWORD HEALER_B_PASSWORD E2E_TEST_HEALER_ID; do
  [ -n "$(value "$E" "$k" 2>/dev/null)" ] || missing="$missing $k"
done
[ -z "$missing" ] && ok "every key is written" || bad "missing:$missing"
[ "$(value "$E" JWT_SECRET | base64 -d | wc -c)" = 64 ] && ok "JWT_SECRET is 64 bytes" || bad "JWT_SECRET is not 64 bytes"
[ "$(value "$E" TEMPLATE_JWT_SECRET | base64 -d | wc -c)" = 64 ] && ok "TEMPLATE_JWT_SECRET is 64 bytes" || bad "TEMPLATE_JWT_SECRET is not 64 bytes"
[ "$(value "$E" TEMPLATE_JWT_SECRET)" != "$(value "$E" JWT_SECRET)" ] && ok "pdfWorker's key differs from cph's" || bad "TEMPLATE_JWT_SECRET equals JWT_SECRET"
[ "$(value "$E" ENCRYPTION_KEY | base64 -d | wc -c)" = 32 ] && ok "ENCRYPTION_KEY is 32 bytes" || bad "ENCRYPTION_KEY is not 32 bytes"
[ "$(value "$E" STORAGE_BUCKET)" = pranicdoc-uat ] && ok "bucket is pranicdoc-uat" || bad "bucket is not pranicdoc-uat"
[ "$(value "$E" E2E_TEST_HEALER_ID)" = 00000000-0000-7000-8000-0000000000b1 ] && ok "test healer is healer A" || bad "wrong E2E_TEST_HEALER_ID"
[ "$(stat -c %a "$E")" = 600 ] && ok "mode 600" || bad "mode $(stat -c %a "$E")"
leaked=""
for k in POSTGRES_PASSWORD JWT_SECRET TEMPLATE_JWT_SECRET REDIS_PASSWORD ENCRYPTION_KEY INTERNAL_API_KEY STORAGE_SECRET_KEY ADMIN_PASSWORD; do
  v="$(value "$E" "$k")"; [ -n "$v" ] && case "$out" in *"$v"*) leaked="$leaked $k" ;; esac
done
[ -z "$leaked" ] && ok "output holds no value" || bad "output holds:$leaked"

cp "$E" "$T/first"
bash "$GEN" "$E" >/dev/null 2>&1
cmp -s "$E" "$T/first" && ok "a second run changes nothing" || bad "a second run changed the file"

printf 'POSTGRES_PASSWORD=keepme' > "$T/kept.env" # no newline at the end
bash "$GEN" "$T/kept.env" >/dev/null 2>&1
grep -qx 'POSTGRES_PASSWORD=keepme' "$T/kept.env" && [ "$(grep -c '^POSTGRES_PASSWORD=' "$T/kept.env")" = 1 ] \
  && [ -n "$(value "$T/kept.env" JWT_SECRET)" ] && ok "an existing line is kept" || bad "an existing line was not kept"

out="$(ADMIN_PASSWORD=other-value bash "$GEN" "$E" 2>&1)"
cmp -s "$E" "$T/first" && case "$out" in *"ADMIN_PASSWORD"*) true ;; *) false ;; esac \
  && ok "a different given value is reported, not applied" || bad "a different given value: $out"

given='a $b #c d "e" \f'
ADMIN_PASSWORD="$given" MAIL_HOST=smtp.example.com bash "$GEN" "$T/given.env" >/dev/null 2>&1
[ "$(value "$T/given.env" ADMIN_PASSWORD)" = "$given" ] && [ "$(value "$T/given.env" MAIL_HOST)" = smtp.example.com ] \
  && ok "given values are written as typed" || bad "given values were changed"
if command -v docker >/dev/null 2>&1; then
  printf 'services:\n  x:\n    image: none\n    environment:\n      P: ${ADMIN_PASSWORD}\n' > "$T/c.yml"
  got="$(docker compose -f "$T/c.yml" --env-file "$T/given.env" config --format json | jq -r .services.x.environment.P)"
  # compose prints a literal $ as $$ in config output
  [ "${got//\$\$/\$}" = "$given" ] && ok "compose reads the value back exactly" || bad "compose reads: $got"
else
  echo "skip: compose read-back (no Docker here)"
fi

for bad_value in "it's" $'two\nlines' $'cr\r'; do
  cp "$T/first" "$T/reject.env"; sed -i '/^HEALER_B_PASSWORD=/d' "$T/reject.env"; cp "$T/reject.env" "$T/before"
  if out="$(HEALER_B_PASSWORD="$bad_value" bash "$GEN" "$T/reject.env" 2>&1)"; then
    bad "a value with a quote or line break is accepted"
  else
    case "$out" in *HEALER_B_PASSWORD*) cmp -s "$T/reject.env" "$T/before" && ok "rejected, file unchanged" || bad "file changed on rejection" ;; *) bad "rejection does not name the key: $out" ;; esac
  fi
done

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
