#!/usr/bin/env bash
# Fills an environment's .env: every missing secret is generated, or taken from the shell variable of
# the same name when one is given; a line that is already there is never replaced (a new database
# password would lock the services out). Prints key names, never values.
# Usage: bash scripts/env/gen-env.sh <env-file>
set -euo pipefail
file="${1:?usage: gen-env.sh <env-file>}"
umask 077

hex() { openssl rand -hex "$1"; }
b64() { openssl rand -base64 "$1" | tr -d '\n'; }
declare -A make=(
  [POSTGRES_PASSWORD]='hex 24'
  [JWT_SECRET]='b64 64'
  [TEMPLATE_JWT_SECRET]='b64 64'
  [REDIS_PASSWORD]='hex 24'
  [ENCRYPTION_KEY]='b64 32'
  [INTERNAL_API_KEY]='hex 32'
  [CREDIT_API_KEY]='hex 32'
  [STORAGE_ACCESS_KEY]='hex 12'
  [STORAGE_SECRET_KEY]='hex 32'
  [STORAGE_BUCKET]='echo pranicdoc-uat'
  [ADMIN_PASSWORD]='hex 16'
  [HEALER_A_PASSWORD]='hex 16'
  [HEALER_B_PASSWORD]='hex 16'
  [E2E_TEST_HEALER_ID]='echo 00000000-0000-7000-8000-0000000000b1'
)
# Written only when given.
given_only=(MAIL_HOST MAIL_USERNAME MAIL_PASSWORD HARNESS_FME_SDK_KEY)

# Check every given value before writing anything: each is stored single-quoted, on one line.
for key in "${!make[@]}" "${given_only[@]}"; do
  case "${!key-}" in
    *"'"* | *$'\n'* | *$'\r'*) echo "gen-env: $key must not contain a single quote or a line break" >&2; exit 1 ;;
  esac
done

touch "$file"
chmod 600 "$file"
# A file without a final newline would glue the first new key to the last line.
[ -z "$(tail -c 1 "$file")" ] || echo >> "$file"

has() { grep -q "^$1=" "$file"; }
add() { printf "%s='%s'\n" "$1" "$2" >> "$file"; echo "added $1"; }
note() { echo "kept $1 (already set; the given value was not used)"; }

for key in $(printf '%s\n' "${!make[@]}" | sort) "${given_only[@]}"; do
  given="${!key-}"
  if has "$key"; then
    [ -z "$given" ] || grep -qxF -e "$key='$given'" -e "$key=$given" "$file" || note "$key"
  elif [ -n "$given" ]; then
    add "$key" "$given"
  elif [ -n "${make[$key]-}" ]; then
    # shellcheck disable=SC2086  # "hex 24" is a command and its argument
    add "$key" "$(${make[$key]})"
  fi
done
