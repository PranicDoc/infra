#!/usr/bin/env bash
# Prints the newest released image (highest vX.Y.Z) of a service, e.g. latest-image.sh cph-ui.
# Needs REGISTRY_USER and REGISTRY_TOKEN with read access to the package.
set -euo pipefail
name="${1:?usage: latest-image.sh <image name>}"
# The credentials go on stdin, so they are in no argument list.
pull="$(printf 'user = "%s:%s"\n' "${REGISTRY_USER:?}" "${REGISTRY_TOKEN:?}" |
  curl -fsS -K - "https://ghcr.io/token?scope=repository:pranicdoc/$name:pull" | jq -r .token | tr -d '\r')"
tag="$(printf 'header = "Authorization: Bearer %s"\n' "$pull" |
  curl -fsS -K - "https://ghcr.io/v2/pranicdoc/$name/tags/list?n=1000" |
  jq -r '.tags[]' | tr -d '\r' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)" || tag=""
[ -n "$tag" ] || { echo "latest-image: no released image of $name" >&2; exit 1; }
echo "ghcr.io/pranicdoc/$name:$tag"
