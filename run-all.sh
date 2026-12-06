#!/usr/bin/env bash
# Runs every stage in order and stops at the first failure. Logs go to STATE_DIR/logs.
source "$(dirname "$0")/lib/common.sh"
mkdir -p "${STATE_DIR}/logs"
# Pass a stage name to resume from it, for example: ./run-all.sh 20-infisical
stages=(00-preflight 10-platform 20-infisical 30-configure 40-integrations 50-tests 90-report)
start="${1:-00-preflight}"; started=false
for stage in "${stages[@]}"; do
  [[ "${stage}" == "${start}" ]] && started=true
  ${started} || continue
  step "${stage}"
  "$(dirname "$0")/${stage}.sh" 2>&1 | tee "${STATE_DIR}/logs/${stage}.log"
  status=${PIPESTATUS[0]}
  (( status == 0 )) || die "${stage} failed (exit ${status}); log in ${STATE_DIR}/logs/${stage}.log"
done
