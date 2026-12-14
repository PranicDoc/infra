#!/usr/bin/env bash
# Creates an environment on a server, or repairs one: deploy key, GitHub secrets, DNS records,
# provisioning and first deploy. Run again for the same name, it keeps the server's secrets.
#
#   bash scripts/env/new-env.sh [--dry-run]     # asks for what is missing when run in a terminal
#
# Required: ENV_NAME, ENV_HOST, ENV_DOMAIN, GH_TOKEN, and ENV_ROOT_PASSWORD (first run) or ENV_SSH_KEY
#   (the stored deploy key, or a file holding it).
# Optional: ADMIN_PASSWORD, HEALER_A_PASSWORD, HEALER_B_PASSWORD, MAIL_HOST, MAIL_USERNAME,
#   MAIL_PASSWORD, HARNESS_FME_SDK_KEY, CLOUDFLARE_API_TOKEN, USE_GH_ENVIRONMENT=true,
#   ENV_USER (root), REGISTRY_USER and REGISTRY_TOKEN (to read the images; default: the runner's
#   account and GH_TOKEN), CPH_IMAGE, UI_IMAGE, PDFWORKER_IMAGE, CREDITSERVICE_IMAGE (default:
#   the newest release).
# No secret is printed or passed as a command argument.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ORG=PranicDoc
APP_REPOS=(infra cph pdfWorker credit-service)
TYPED=(ADMIN_PASSWORD HEALER_A_PASSWORD HEALER_B_PASSWORD MAIL_HOST MAIL_USERNAME MAIL_PASSWORD HARNESS_FME_SDK_KEY)
die() { echo "new-env: $*" >&2; exit 1; }

dry_run=false
case "${1-}" in "") ;; --dry-run) dry_run=true ;; *) die "unknown argument $1" ;; esac

ask() { # ask <name> <question> [hidden]
  [ -z "${!1-}" ] && [ -t 0 ] || return 0
  if [ "${3-}" = hidden ]; then read -rsp "$2: " "$1"; echo; else read -rp "$2: " "$1"; fi
}
ask ENV_NAME "Environment name"
ask ENV_HOST "Server address"
ask ENV_DOMAIN "Domain (e.g. app-uat.healingark.in)"
[ -n "${ENV_SSH_KEY-}" ] || ask ENV_ROOT_PASSWORD "Root password" hidden
ask GH_TOKEN "GitHub token" hidden

# Everything is checked before anything is run.
ENV_NAME="${ENV_NAME-}" ENV_HOST="${ENV_HOST-}" ENV_DOMAIN="${ENV_DOMAIN-}" ENV_USER="${ENV_USER:-root}"
[[ "$ENV_NAME" =~ ^[a-z][a-z0-9]{1,19}$ ]] || die "the name must be 2-20 lower-case letters and digits, starting with a letter"
[ "$ENV_NAME" != prod ] || die "prod is not created by this script"
[[ "$ENV_DOMAIN" =~ ^([a-z0-9-]+\.)+healingark\.in$ ]] || die "the domain must be under healingark.in"
[ "$ENV_DOMAIN" != app.healingark.in ] || die "that domain is production's"
[[ "$ENV_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || die "the server address must be an IP address or host name"
[ -n "${ENV_ROOT_PASSWORD-}${ENV_SSH_KEY-}" ] || die "give ENV_ROOT_PASSWORD or ENV_SSH_KEY"
[ -n "${GH_TOKEN-}" ] || die "GH_TOKEN is not set"
export GH_TOKEN
for name in "${TYPED[@]}" ENV_ROOT_PASSWORD; do
  case "${!name-}" in
    *"'"* | *$'\n'* | *$'\r'*) die "$name must not contain a single quote or a line break" ;;
  esac
done

upper="${ENV_NAME^^}"
records=("$ENV_DOMAIN" "s3.$ENV_DOMAIN" "pranicdoc-uat.s3.$ENV_DOMAIN")

if [ $dry_run = true ]; then
  cat <<PLAN
Dry run: nothing is changed.
  server        $ENV_USER@$ENV_HOST
  GitHub        VM_HOST_$upper, VM_USER_$upper, VM_SSH_KEY_$upper in ${APP_REPOS[*]} infra-ops;
                E2E_BASE_URL_$upper, E2E_USERNAME_$upper, E2E_PASSWORD_$upper in cph
  DNS records   ${records[*]} -> $ENV_HOST
PLAN
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
umask 077

if [ -n "${USE_GH_ENVIRONMENT-}" ] && [ "$USE_GH_ENVIRONMENT" = true ]; then
  for repo in "${APP_REPOS[@]}"; do
    gh api -X PUT "repos/$ORG/$repo/environments/$ENV_NAME" >/dev/null ||
      die "$ORG/$repo refused the GitHub environment (private repositories need a paid plan). Nothing was changed; run again without it."
  done
else
  USE_GH_ENVIRONMENT=false
fi

# The deploy key: the stored one, or a new one.
key="$tmp/deploy_key"
if [ -n "${ENV_SSH_KEY-}" ]; then
  if [ -f "$ENV_SSH_KEY" ]; then cat "$ENV_SSH_KEY" > "$key"; else printf '%s\n' "$ENV_SSH_KEY" > "$key"; fi
else
  ssh-keygen -q -t ed25519 -N '' -C "deploy-$ENV_NAME" -f "$key"
fi
chmod 600 "$key"
public="$(ssh-keygen -y -f "$key")"

# set_secret <repo> <name>: the value comes on stdin. infra-ops keeps repository secrets: its form reads them.
set_secret() {
  if [ "$USE_GH_ENVIRONMENT" = true ] && [ "$1" != infra-ops ]; then gh secret set "$2" -R "$ORG/$1" --env "$ENV_NAME"
  else gh secret set "$2" -R "$ORG/$1"; fi
}
# Stored before the server is touched: once password sign-in is off, this key is the way back in.
for repo in "${APP_REPOS[@]}" infra-ops; do
  printf '%s' "$ENV_HOST" | set_secret "$repo" "VM_HOST_$upper"
  printf '%s' "$ENV_USER" | set_secret "$repo" "VM_USER_$upper"
  set_secret "$repo" "VM_SSH_KEY_$upper" < "$key"
done

# DNS before the server: certificates need the names to resolve.
if [ -n "${CLOUDFLARE_API_TOKEN-}" ]; then
  [[ "$ENV_HOST" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "DNS records need ENV_HOST to be an IPv4 address"
  printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" > "$tmp/cloudflare"
  cloudflare() { # cloudflare <path> [curl arguments]
    local path="$1"; shift
    curl -sS -K "$tmp/cloudflare" -H 'Content-Type: application/json' "$@" "https://api.cloudflare.com/client/v4/$path" > "$tmp/answer"
    [ "$(jq -r .success "$tmp/answer" | tr -d '\r')" = true ] || die "Cloudflare refused: $(jq -c .errors "$tmp/answer")"
  }
  cloudflare "zones?name=healingark.in"
  zone="$(jq -r '.result[0].id // empty' "$tmp/answer" | tr -d '\r')"
  [ -n "$zone" ] || die "the DNS token cannot see healingark.in"
  for record in "${records[@]}"; do
    cloudflare "zones/$zone/dns_records?type=A&name=$record"
    id="$(jq -r '.result[0].id // empty' "$tmp/answer" | tr -d '\r')"
    body="$(jq -nc --arg n "$record" --arg c "$ENV_HOST" '{type: "A", name: $n, content: $c, ttl: 60, proxied: false}')"
    if [ -n "$id" ]; then cloudflare "zones/$zone/dns_records/$id" -X PUT --data "$body"
    else cloudflare "zones/$zone/dns_records" -X POST --data "$body"; fi
    echo "DNS: $record -> $ENV_HOST"
  done
else
  echo "Create these DNS records (A, DNS only):"
  printf '  %s -> %s\n' "${records[0]}" "$ENV_HOST" "${records[1]}" "$ENV_HOST" "${records[2]}" "$ENV_HOST"
fi
for record in "${records[@]}"; do
  waited=0
  until found="$(getent ahostsv4 "$record" | awk '{print $1}')" && [ -n "$found" ] &&
    { [[ ! "$ENV_HOST" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || grep -qx "$ENV_HOST" <<<"$found"; }; do
    [ "$waited" -lt "${DNS_WAIT:-300}" ] || die "$record does not point at $ENV_HOST yet; create the record and run again"
    sleep 10
    waited=$((waited + 10))
  done
done

export REGISTRY_USER="${REGISTRY_USER:-${GITHUB_ACTOR:-}}" REGISTRY_TOKEN="${REGISTRY_TOKEN:-$GH_TOKEN}"
CPH_IMAGE="${CPH_IMAGE:-$(bash "$ROOT/scripts/env/latest-image.sh" cph)}"
UI_IMAGE="${UI_IMAGE:-$(bash "$ROOT/scripts/env/latest-image.sh" cph-ui)}"
PDFWORKER_IMAGE="${PDFWORKER_IMAGE:-$(bash "$ROOT/scripts/env/latest-image.sh" pdfworker)}"
CREDITSERVICE_IMAGE="${CREDITSERVICE_IMAGE:-$(bash "$ROOT/scripts/env/latest-image.sh" creditservice)}"

# Values go to Ansible in a file, read from the environment by jq.
export CPH_IMAGE UI_IMAGE PDFWORKER_IMAGE CREDITSERVICE_IMAGE ENV_NAME ENV_DOMAIN ENV_USER public key tmp
for name in "${TYPED[@]}" ENV_ROOT_PASSWORD; do [ -z "${!name-}" ] || export "${name?}"; done
jq -n '{
  env_name: env.ENV_NAME, domain: env.ENV_DOMAIN, deploy_public_key: env.public, deploy_key_file: env.key,
  outputs_file: (env.tmp + "/env-outputs.json"), registry_user: env.REGISTRY_USER, registry_token: env.REGISTRY_TOKEN,
  images: {cph: env.CPH_IMAGE, ui: env.UI_IMAGE, pdfworker: env.PDFWORKER_IMAGE, creditservice: env.CREDITSERVICE_IMAGE},
  secrets: ([$ARGS.positional[] | select((env[.] // "") != "") | {(.): env[.]}] | add // {}),
  ansible_ssh_private_key_file: env.key
} + (if (env.ENV_ROOT_PASSWORD // "") != "" then {ansible_password: env.ENV_ROOT_PASSWORD} else {} end)' \
  --args "${TYPED[@]}" > "$tmp/vars.json"

mkdir -p "$HOME/.ssh"
ssh-keyscan -H "$ENV_HOST" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
(cd "$ROOT/ansible" && ansible-playbook playbooks/new-env.yml -i inventory/server.yml \
  -e ansible_host="$ENV_HOST" -e ansible_user="$ENV_USER" -e "@$tmp/vars.json")

# The server is ready: what the end-to-end run needs, then (optionally) switch deploys to the environment.
output() { jq -rj "$1" "$tmp/env-outputs.json"; }
e2e_scope=()
[ "$USE_GH_ENVIRONMENT" != true ] || e2e_scope=(--env "$ENV_NAME")
gh variable set "E2E_BASE_URL_$upper" -R "$ORG/cph" --body "https://$ENV_DOMAIN" ${e2e_scope[@]+"${e2e_scope[@]}"}
output .healer_a.username | set_secret cph "E2E_USERNAME_$upper"
output .healer_a.password | set_secret cph "E2E_PASSWORD_$upper"
for repo in "${APP_REPOS[@]}"; do
  if [ "$USE_GH_ENVIRONMENT" = true ]; then
    gh variable set "VM_USE_ENVIRONMENT_$upper" -R "$ORG/$repo" --body true
  else
    gh variable delete "VM_USE_ENVIRONMENT_$upper" -R "$ORG/$repo" >/dev/null 2>&1 || true
  fi
done

echo "Ready: https://$ENV_DOMAIN"
echo "Accounts admin@uat.example.com, healer.a@uat.example.com, healer.b@uat.example.com; passwords are in /opt/pranicdoc/.env on the server."
