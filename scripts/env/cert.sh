#!/usr/bin/env bash
# Gets or renews the certificate for <domain>, s3.<domain> and <bucket>.s3.<domain> and reloads nginx.
# Safe to run daily. With --placeholder it only makes sure nginx has some certificate to start with.
# Usage: bash scripts/env/cert.sh [--placeholder] <env-file>
set -euo pipefail
placeholder_only=false
if [ "${1-}" = --placeholder ]; then placeholder_only=true; shift; fi
file="${1:?usage: cert.sh [--placeholder] <env-file>}"
. "$(dirname "$0")/compose.sh"

# nginx reads /etc/letsencrypt/nginx/, never certbot's own live/ directory, which certbot must be
# the only one to create.
in_certs() { "${compose[@]}" run --rm -T --no-deps "$@"; }

if ! in_certs --entrypoint sh certbot -c 'test -s /etc/letsencrypt/nginx/fullchain.pem' </dev/null; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=placeholder \
    -keyout "$tmp/privkey.pem" -out "$tmp/fullchain.pem" 2>/dev/null
  in_certs -v "$tmp:/placeholder:ro" --entrypoint sh certbot \
    -c 'mkdir -p /etc/letsencrypt/nginx && cp /placeholder/*.pem /etc/letsencrypt/nginx/' </dev/null
fi
[ "$placeholder_only" = false ] || exit 0

value() { sed -n "s/^$1=//p" "$file" | head -n 1 | sed "s/^'\(.*\)'$/\1/"; }
domain="$(value BASE_URL)"
domain="${domain#https://}"
bucket="$(value STORAGE_BUCKET)"
case "$(value BASE_URL)" in https://?*) ;; *) echo "cert: BASE_URL in $file must be https://<domain>" >&2; exit 1 ;; esac
[ -n "$bucket" ] || { echo "cert: STORAGE_BUCKET is not set in $file" >&2; exit 1; }

"${compose[@]}" up -d --no-deps nginx
in_certs certbot certonly --webroot -w /var/www/certbot --cert-name env --keep-until-expiring --expand \
  --non-interactive --agree-tos --register-unsafely-without-email \
  -d "$domain" -d "s3.$domain" -d "$bucket.s3.$domain" </dev/null
in_certs --entrypoint sh certbot -c \
  'cp -L /etc/letsencrypt/live/env/fullchain.pem /etc/letsencrypt/live/env/privkey.pem /etc/letsencrypt/nginx/' </dev/null
"${compose[@]}" exec -T nginx nginx -s reload </dev/null
