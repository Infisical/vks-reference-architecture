#!/usr/bin/env bash
# Turns the evidence directory into ra-evidence.md: the cluster facts and package
# table for the reference architecture, plus the validation results table.
source "$(dirname "$0")/lib/common.sh"
out="${EVIDENCE_DIR}/ra-evidence.md"
results="${EVIDENCE_DIR}/results.tsv"

# results.tsv holds the current run only: preflight.sh starts a new one and moves the
# previous file to evidence/previous/. Within a run, the latest result per test ID wins.
latest_results() {
  [[ -f "${results}" ]] || return 0
  awk -F'\t' '{ last[$2]=$0 } END { for (id in last) print last[id] }' "${results}" | sort -t$'\t' -k2,2
}
EXPECTED_IDS="SRV-02 SRV-03 SRV-05 OP-01 OP-02 INJ-00 CSI-01 PKI-01 ROT-01 ROT-02 ROT-03 ISO-01 ISO-02 ISO-03 ISO-04 ISO-05 ISO-06 ISO-07 HA-01 HA-02 HA-03 HA-04 UPG-01 DR-01 AUD-01 AUD-02 PSA-01"
[[ "${INFISICAL_FIPS}" == true ]] && EXPECTED_IDS="SRV-01 ${EXPECTED_IDS}"
[[ -n "${INFISICAL_LICENSE_KEY:-}" ]] && EXPECTED_IDS="SRV-04 ${EXPECTED_IDS}"

# Prints an evidence file, or says it was not collected (for example after a run limited
# with TESTS=, or without preflight.sh).
show() { if [[ -s "${EVIDENCE_DIR}/$1" ]]; then cat "${EVIDENCE_DIR}/$1"; else echo "(not collected in this run)"; fi; }

{
  echo "# Infisical on vSphere Kubernetes Service: validation evidence"
  echo
  echo "Generated $(date -u +%Y-%m-%dT%H:%M:%SZ) from \`${EVIDENCE_DIR}\`. Install profile: **${INSTALL_PROFILE}**, FIPS image: **${INFISICAL_FIPS}**."
  echo
  echo "Run started $(cat "${EVIDENCE_DIR}/run-started.txt" 2>/dev/null || echo unknown); cluster kube-system UID \`$(state_get CLUSTER_UID)\`; kit commit \`$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)\`."
  echo
  echo "## Cluster"
  echo
  echo '```'
  show node-facts.txt
  echo '```'
  [[ -f "${EVIDENCE_DIR}/vks-packages.txt" ]] && { echo; echo "### VKS packages"; echo; echo '```'; tail -n +2 "${EVIDENCE_DIR}/vks-packages.txt"; echo '```'; }
  if [[ -f "${EVIDENCE_DIR}/vks-cluster.yaml" && ( ! -f "${EVIDENCE_DIR}/vks-cluster.json" || "${EVIDENCE_DIR}/vks-cluster.yaml" -nt "${EVIDENCE_DIR}/vks-cluster.json" ) ]]; then
    echo; echo "### Cluster API manifest"; echo; echo '```yaml'; cat "${EVIDENCE_DIR}/vks-cluster.yaml"; echo '```'
  elif [[ -f "${EVIDENCE_DIR}/vks-cluster.json" ]]; then
    echo; echo "### Cluster API manifest"; echo; echo '```json'; cat "${EVIDENCE_DIR}/vks-cluster.json"; echo '```'
  fi
  echo
  echo "## Infisical components (for Table 3, Kubernetes Cluster Packages)"
  echo
  echo "| Package | Chart version | App version | Namespace |"
  echo "|---|---|---|---|"
  h list -A -o json 2>/dev/null | jq -r '.[] | select(.name | test("^(infisical|infisical-gateway|infisical-operator|infisical-agent-injector|infisical-csi-provider|infisical-pki-issuer|csi|cnpg|redis|envoy-gateway|cert-manager)$")) | (.chart | capture("^(?<n>.+)-(?<v>v?[0-9][^-]*)$")) as $c
    | "| \($c.n) | \($c.v) | \(.app_version) | \(.namespace) |"' | sort -u || true
  img="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  [[ -n "${img}" ]] && { echo; echo "Running Infisical image: \`${img}\`"; }
  echo
  echo "## Pod Security posture"
  echo
  echo '```'
  show psa-posture.txt
  echo '```'
  echo
  echo "## VKS deltas from the documented install"
  echo
  if [[ -s "${EVIDENCE_DIR}/deltas.tsv" ]]; then
    echo "Each row is a change the kit made to Infisical's documented steps so they work on VKS."
    echo
    echo "| ID | Change | Why |"
    echo "|---|---|---|"
    awk -F'\t' '{ last[$2]=$0 } END { for (id in last) print last[id] }' "${EVIDENCE_DIR}/deltas.tsv" | sort -t$'\t' -k2,2 \
      | awk -F'\t' '{ printf "| %s | %s | %s |\n", $2, $3, $4 }'
  else
    echo "None recorded."
  fi
  echo
  echo "## Validation results"
  echo
  echo "| ID | Result | Test | Detail |"
  echo "|---|---|---|---|"
  latest_results | awk -F'\t' '{ printf "| %s | %s | %s | %s |\n", $2, $3, $4, $5 }'
  echo
  pass="$(latest_results | awk -F'\t' '$3=="PASS"' | wc -l | tr -d ' ')"
  fail="$(latest_results | awk -F'\t' '$3=="FAIL"' | wc -l | tr -d ' ')"
  skip="$(latest_results | awk -F'\t' '$3=="SKIP"' | wc -l | tr -d ' ')"
  missing=""
  # Capture first: grep -q closes the pipe early, and with pipefail that reads as no match.
  recorded="$(latest_results | cut -f2)"
  for id in ${EXPECTED_IDS}; do grep -qx "${id}" <<<"${recorded}" || missing+="${id} "; done
  echo "**${pass} passed, ${fail} failed, ${skip} skipped.**${missing:+ Not run in this run: ${missing}}"
} > "${out}"

step "Wrote ${out}"
latest_results | awk -F'\t' '{ printf "    %-7s %-5s %s\n", $2, $3, $4 }'
