#!/usr/bin/env bash
# A server environment must never deploy to prod's VM. prod uses the repository's VM_* secrets; every
# other name uses VM_*_<NAME> and nothing else, so a missing one stops the deploy.
# Checks the wiring of deploy-vm.yml and runs its guard step.
# Run: bash scripts/release/test-deploy-target.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
for PY in python3 python; do "$PY" -c "import yaml" 2>/dev/null && break; done
fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

# yq <file> <python expression over d> — print one value of a YAML file
yq() {
  "$PY" -c 'import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null | tr -d '\r'
}
eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1: expected '$3', got '$2'"; }

WF="$ROOT/.github/workflows/deploy-vm.yml"
ACTION="$ROOT/.github/actions/ansible-vm/action.yml"

# The exact expressions: "a && b || c" picks c when b is empty, so each must have this shape.
eq "a GitHub environment only when its flag says so, never for prod" \
  "$(yq "$WF" 'd["jobs"]["deploy"]["environment"]')" \
  "\${{ inputs.environment != 'prod' && vars[format('VM_USE_ENVIRONMENT_{0}', inputs.environment)] == 'true' && inputs.environment || '' }}"
eq "approval is for prod" \
  "$(yq "$WF" 'd["jobs"]["approval"]["if"]')" "inputs.environment == 'prod' && !inputs.read_only"

with_() { yq "$WF" "[s for s in d['jobs']['deploy']['steps'] if 'ansible-vm' in s.get('uses', '')][0]['with']['$1']"; }
for k in host:VM_HOST user:VM_USER ssh_key:VM_SSH_KEY; do
  input=${k%:*} name=${k#*:}
  eq "$input: prod's secret for prod, ${name}_<env> otherwise" "$(with_ $input)" \
    "\${{ inputs.environment == 'prod' && secrets.$name || secrets[format('${name}_{0}', inputs.environment)] }}"
done
eq "prod's password never leaves prod" "$(with_ password)" \
  "\${{ inputs.environment == 'prod' && secrets.VM_PASSWORD || '' }}"
eq "prod uses the prod inventory, everything else the server one" "$(with_ inventory)" \
  "\${{ inputs.environment == 'prod' && 'prod' || 'server' }}"

eq "the guard is the first deploy step" \
  "$(yq "$WF" 'd["jobs"]["deploy"]["steps"][0]["name"]')" "Target is this environment"
for k in HAS_HOST:VM_HOST HAS_USER:VM_USER HAS_KEY:VM_SSH_KEY; do
  eq "guard: ${k%:*} looks at ${k#*:}_<env>" \
    "$(yq "$WF" "d['jobs']['deploy']['steps'][0]['env']['${k%:*}']")" \
    "\${{ secrets[format('${k#*:}_{0}', inputs.environment)] != '' }}"
done

GUARD="$(yq "$WF" 'd["jobs"]["deploy"]["steps"][0]["run"]')"
case "$GUARD" in *HAS_HOST*) ;; *) bad "no guard script to run"; GUARD="exit 3" ;; esac
guard() { ENVIRONMENT="$1" HAS_HOST="$2" HAS_USER="$3" HAS_KEY="$4" bash -c "$GUARD" 2>&1; }
allow() { guard "$@" >/dev/null && ok "guard allows $*" || bad "guard rejects $*"; }
refuse() { guard "$@" >/dev/null && bad "guard allows '$1' $2 $3 $4" || ok "guard refuses '$1' $2 $3 $4"; }
allow prod false false false
allow uat true true true
allow qa2 true true true
refuse uat false true true
refuse uat true false true
refuse uat true true false
refuse qa-2 true true true
refuse Prod true true true
refuse "" true true true
case "$(guard uat false true true)" in *VM_HOST_UAT*) ok "the refusal names the missing secrets" ;; *) bad "the refusal does not name VM_HOST_UAT" ;; esac

# target_group / env_name reach the playbook: run the "Extra vars" step for real.
VARS="$(yq "$WF" '[s for s in d["jobs"]["deploy"]["steps"] if s.get("id") == "vars"][0]["run"]')"
eq "extra vars read the environment input" \
  "$(yq "$WF" '[s for s in d["jobs"]["deploy"]["steps"] if s.get("id") == "vars"][0]["env"]["ENVIRONMENT"]')" '${{ inputs.environment }}'
extra() {
  local out; out="$(mktemp)"
  ENVIRONMENT="$1" SERVICES=cph VERSION=v1 REGISTRY_USER=u REGISTRY_TOKEN= ENV_JSON= GITHUB_OUTPUT="$out" \
    bash -c "$VARS" >/dev/null 2>&1
  sed -n 's/^json=//p' "$out" | jq -r "$2" | tr -d '\r'
  rm -f "$out"
}
eq "prod deploys the prod group" "$(extra prod .target_group)" prod
eq "uat deploys the server group" "$(extra uat .target_group)" server
eq "the playbook is told the environment" "$(extra uat .env_name)" uat

# ansible-vm runs the playbook against the inventory it is given: run its step with a stub.
RUN="$(yq "$ACTION" '[s for s in d["runs"]["steps"] if s.get("name", "").startswith("ansible-playbook")][0]["run"]')"
eq "the action passes its inventory input to that step" \
  "$(yq "$ACTION" '[s for s in d["runs"]["steps"] if s.get("name", "").startswith("ansible-playbook")][0]["env"]["INVENTORY"]')" '${{ inputs.inventory }}'
eq "inventory defaults to prod" "$(yq "$ACTION" 'd["inputs"]["inventory"]["default"]')" prod
stub="$(mktemp -d)"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$stub/ansible-playbook"
chmod +x "$stub/ansible-playbook"
RUN="${RUN//'${{ inputs.playbook }}'/x.yml}"
args="$(PATH="$stub:$PATH" HOST=h USER_NAME=u EXTRA='{}' CHECK=false INVENTORY=server RUNNER_TEMP="$stub" \
  bash -c "$RUN" 2>&1 | tr '\n' ' ')"
case "$args" in *"-i inventory/server.yml "*) ok "playbook runs against inventory/server.yml" ;; *) bad "no -i inventory/server.yml in: $args" ;; esac
rm -rf "$stub"

[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
