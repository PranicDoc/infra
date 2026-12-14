#!/usr/bin/env bash
# Runs the "Validate environment" step of deploy-vm.yml and deploy-cloudrun.yml. Cloud Run accepts
# only prod and uat. The VM workflow accepts any well-formed name (server environments are created by
# name); what stops it reaching the wrong VM is its per-environment secrets (test-deploy-target.sh).
# Run: bash scripts/release/test-deploy-env.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
for PY in python3 python; do "$PY" -c "import yaml" 2>/dev/null && break; done
fails=0
for wf in deploy-vm deploy-cloudrun; do
  STEP=$("$PY" - "$ROOT/.github/workflows/$wf.yml" <<'PYCODE'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
print(next(s["run"] for s in wf["jobs"]["check"]["steps"] if s.get("name") == "Validate environment"))
PYCODE
  ) || { echo "FAIL: $wf has no check job / Validate environment step"; fails=$((fails + 1)); continue; }
  good="prod uat"; bad_names=("production" "Prod" "staging" "")
  if [ "$wf" = deploy-vm ]; then good="prod uat qa2 staging"; bad_names=("Prod" "a b" 'x;y' "a" "2qa" "qa-2" "qa_2" "abcdefghijklmnopqrstu" ""); fi
  for env in $good; do
    ENVIRONMENT="$env" bash -c "$STEP" >/dev/null 2>&1 \
      && echo "ok:   $wf accepts $env" || { echo "FAIL: $wf rejects $env"; fails=$((fails + 1)); }
  done
  for env in "${bad_names[@]}"; do
    ENVIRONMENT="$env" bash -c "$STEP" >/dev/null 2>&1 \
      && { echo "FAIL: $wf accepts '$env'"; fails=$((fails + 1)); } || echo "ok:   $wf rejects '$env'"
  done
done
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
