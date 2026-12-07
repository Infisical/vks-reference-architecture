#!/usr/bin/env bash
# Shared helpers for the VKS validation scripts. Source this file; do not run it.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Load user config, then fill defaults for anything unset.
if [[ -f "${REPO_ROOT}/config.env" ]]; then
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/config.env"
fi
eval "$(grep -E '^[A-Z_]+=' "${REPO_ROOT}/config.env.example" | sed -E 's/^([A-Z_]+)=/: "${\1:=/; s/$/}"/')"

NS_INFISICAL="infisical"
NS_DATA="infisical-data"
NS_GATEWAY="infisical-gateway"
NS_OPERATOR="infisical-operator"
NS_APPS="team-payments"
NS_APPS_B="team-checkout"

EVIDENCE_DIR="${STATE_DIR}/evidence"
mkdir -p "${STATE_DIR}" "${EVIDENCE_DIR}"
chmod 700 "${STATE_DIR}"

# ---- Logging --------------------------------------------------------------
c_bold=$'\033[1m'; c_green=$'\033[32m'; c_red=$'\033[31m'; c_yellow=$'\033[33m'; c_reset=$'\033[0m'
step()  { printf '\n%s==> %s%s\n' "${c_bold}" "$*" "${c_reset}"; }
info()  { printf '    %s\n' "$*"; }
warn()  { printf '%s    WARN: %s%s\n' "${c_yellow}" "$*" "${c_reset}" >&2; }
die()   { printf '%s    ERROR: %s%s\n' "${c_red}" "$*" "${c_reset}" >&2; exit 1; }

# ---- Tool wrappers --------------------------------------------------------
k() {
  if [[ -n "${KUBE_CONTEXT}" ]]; then kubectl --context "${KUBE_CONTEXT}" "$@"; else kubectl "$@"; fi
}
h() {
  if [[ -n "${KUBE_CONTEXT}" ]]; then helm --kube-context "${KUBE_CONTEXT}" "$@"; else helm "$@"; fi
}
# Helm 4 applies server-side; charts whose controllers patch their own objects
# (the Agent Injector writes its webhook CA bundle) need --force-conflicts on upgrade.
HELM_FORCE=""
if [[ "$(helm version --template '{{.Version}}' 2>/dev/null)" == v4* ]]; then HELM_FORCE="--force-conflicts"; fi
require() {
  local tool
  for tool in "$@"; do command -v "${tool}" >/dev/null || die "${tool} is required but not installed"; done
}

# Rewrites an image repository to the mirror registry when MIRROR_REGISTRY is set.
# image_repo docker.io/infisical/infisical -> harbor.corp.local/infisical/infisical
image_repo() {
  local repo="$1"
  if [[ -z "${MIRROR_REGISTRY}" ]]; then echo "${repo}"; return; fi
  repo="${repo#docker.io/}"; repo="${repo#mirror.gcr.io/}"; repo="${repo#ghcr.io/}"; repo="${repo#quay.io/}"
  echo "${MIRROR_REGISTRY}/${repo}"
}

# ---- Kubernetes helpers ---------------------------------------------------
# Creates a namespace and sets its Pod Security Admission level (restricted, baseline, privileged).
ensure_namespace() {
  local name="$1" level="$2"
  k create namespace "${name}" --dry-run=client -o yaml | k apply -f - >/dev/null
  k label namespace "${name}" --overwrite \
    "pod-security.kubernetes.io/enforce=${level}" \
    "pod-security.kubernetes.io/audit=restricted" \
    "pod-security.kubernetes.io/warn=restricted" >/dev/null
  info "namespace ${name} (PSA enforce=${level})"
}

wait_deploy() { k -n "$1" rollout status "deployment/$2" --timeout="${3:-300s}"; }
wait_sts()    { k -n "$1" rollout status "statefulset/$2" --timeout="${3:-300s}"; }

# Polls a command until it succeeds or the timeout (seconds) runs out.
wait_until() {
  local timeout="$1"; shift
  local deadline=$((SECONDS + timeout))
  until "$@" >/dev/null 2>&1; do
    (( SECONDS < deadline )) || return 1
    sleep 3
  done
}

# Name of the newest running, non-terminating pod with a label. Usage: newest_pod NAMESPACE SELECTOR
newest_pod() {
  k -n "$1" get pods -l "$2" -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")]
    | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'
}

storage_class_flag() {
  if [[ -n "${STORAGE_CLASS}" ]]; then echo "${STORAGE_CLASS}"; else k get storageclass -o jsonpath='{.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}'; fi
}

# ---- Generated credentials ------------------------------------------------
rand_hex() { openssl rand -hex "$1"; }
rand_b64() { openssl rand -base64 "$1" | tr -d '\n'; }

# Reads a value from the local state file, generating and saving it on first use.
state_get_or_create() {
  local key="$1" generator="$2" file="${STATE_DIR}/credentials.env"
  touch "${file}"; chmod 600 "${file}"
  local existing
  existing="$(grep -E "^${key}=" "${file}" | head -1 | cut -d= -f2- || true)"
  if [[ -n "${existing}" ]]; then echo "${existing}"; return; fi
  local value; value="$(${generator})"
  echo "${key}=${value}" >> "${file}"
  echo "${value}"
}
state_set() {
  local key="$1" value="$2" file="${STATE_DIR}/credentials.env"
  touch "${file}"; chmod 600 "${file}"
  grep -v -E "^${key}=" "${file}" > "${file}.tmp" || true
  echo "${key}=${value}" >> "${file}.tmp"; mv "${file}.tmp" "${file}"; chmod 600 "${file}"
}
state_get() { grep -E "^$1=" "${STATE_DIR}/credentials.env" 2>/dev/null | head -1 | cut -d= -f2- || true; }

# ---- Infisical API --------------------------------------------------------
API_LOCAL_PORT="${API_LOCAL_PORT:-18080}"
API_URL="http://127.0.0.1:${API_LOCAL_PORT}"
INTERNAL_URL="http://infisical-infisical-standalone-infisical.${NS_INFISICAL}.svc.cluster.local:8080"

# Opens a port-forward to the Infisical service for API calls from this machine.
api_connect() {
  if curl -sf --max-time 5 "${API_URL}/api/status" >/dev/null 2>&1; then return; fi
  # A port-forward dies with its pod (after an upgrade or failover); replace it.
  api_disconnect
  k -n "${NS_INFISICAL}" port-forward "svc/infisical-infisical-standalone-infisical" "${API_LOCAL_PORT}:8080" >/dev/null 2>&1 &
  echo $! > "${STATE_DIR}/port-forward.pid"
  wait_until 30 curl -sf "${API_URL}/api/status" || die "could not reach Infisical through port-forward"
}
api_disconnect() {
  [[ -f "${STATE_DIR}/port-forward.pid" ]] && kill "$(cat "${STATE_DIR}/port-forward.pid")" 2>/dev/null || true
  rm -f "${STATE_DIR}/port-forward.pid"
}

# Calls the Infisical API with the admin token. Usage: api METHOD PATH [JSON_BODY]
# Prints the response body; exits non-zero on HTTP errors and prints the error body.
api() {
  local method="$1" path="$2" body="${3:-}" token out code
  token="${INFISICAL_TOKEN:-$(state_get ADMIN_TOKEN)}"
  api_connect
  out="$(mktemp)"
  code="$(curl -sS -o "${out}" -w '%{http_code}' -X "${method}" "${API_URL}${path}" \
    -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    ${body:+--data "${body}"})"
  if [[ "${code}" -ge 400 ]]; then
    printf '%s    API %s %s -> HTTP %s: %s%s\n' "${c_red}" "${method}" "${path}" "${code}" "$(cat "${out}")" "${c_reset}" >&2
    rm -f "${out}"; return 1
  fi
  cat "${out}"; rm -f "${out}"
}

# ---- Evidence -------------------------------------------------------------
# Records a test result for the reference architecture. Usage: record ID PASS|FAIL|SKIP "description" ["detail"]
record() {
  local id="$1" result="$2" desc="$3" detail="${4:-}"
  local color="${c_green}"; [[ "${result}" == FAIL ]] && color="${c_red}"; [[ "${result}" == SKIP ]] && color="${c_yellow}"
  printf '    %s[%s]%s %s %s\n' "${color}" "${result}" "${c_reset}" "${id}" "${desc}"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${id}" "${result}" "${desc}" "${detail}" >> "${EVIDENCE_DIR}/results.tsv"
}

# Records a change the kit had to make to the documented install for VKS.
# Usage: delta ID "what changed" "why"
delta() {
  printf '    %s[VKS DELTA]%s %s %s\n' "${c_yellow}" "${c_reset}" "$1" "$2"
  printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" >> "${EVIDENCE_DIR}/deltas.tsv"
}
default_profile() { [[ "${INSTALL_PROFILE}" != "production" ]]; }

# Checks a namespace for pods that Pod Security rejected. If any, relabels it to
# baseline, restarts its workloads, and records a delta. Usage: relax_if_rejected NS ID
relax_if_rejected() {
  local ns="$1" id="$2" rejected level
  level="$(k get namespace "${ns}" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  [[ "${level}" == "restricted" ]] || return 0
  rejected="$(k -n "${ns}" get events --field-selector reason=FailedCreate -o json 2>/dev/null \
    | jq -r '[.items[] | select(.message | test("violates PodSecurity")) | .involvedObject.name] | unique | join(", ")')"
  [[ -n "${rejected}" ]] || return 0
  delta "${id}" "namespace ${ns} needs Pod Security baseline instead of restricted" "rejected under restricted: ${rejected}"
  ensure_namespace "${ns}" baseline
  k -n "${ns}" get events --field-selector reason=FailedCreate -o json | jq -r '.items[] | select(.message | test("violates PodSecurity")) | .message' \
    | sort -u > "${EVIDENCE_DIR}/psa-rejections-${ns}.txt"
  k -n "${ns}" rollout restart deploy,statefulset >/dev/null 2>&1 || true
}

# Runs a command, shows it, and saves the command plus its output as evidence.
# Usage: capture NAME -- command args...
capture() {
  local name="$1"; shift; [[ "$1" == "--" ]] && shift
  local file="${EVIDENCE_DIR}/${name}.txt"
  { echo "\$ $*"; "$@" 2>&1; } | tee "${file}" | sed 's/^/    /'
}
