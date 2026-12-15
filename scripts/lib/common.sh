#!/usr/bin/env bash
# Shared helpers for the VKS validation scripts. Source this file; do not run it.
# shellcheck disable=SC2034  # variables are used by the scripts that source this file

set -euo pipefail
# Command substitutions fail the script too: $(api ...) must not hide an API error.
# Needs bash 4.4 or later (the client VM has it; macOS ships 3.2, so install a newer bash).
shopt -s inherit_errexit 2>/dev/null || echo "WARN: bash ${BASH_VERSION} is older than 4.4; some API errors may not stop the scripts" >&2

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Load user config, then fill defaults for anything unset.
if [[ -f "${REPO_ROOT}/config.env" ]]; then
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/config.env"
fi
eval "$(grep -E '^[A-Z_]+=' "${REPO_ROOT}/config.env.example" | sed -E 's/^([A-Z_]+)=/: "${\1:=/; s/$/}"/')"
# The license can come from a private file instead of the environment.
if [[ -z "${INFISICAL_LICENSE_KEY:-}" && -n "${INFISICAL_LICENSE_KEY_FILE:-}" ]]; then
  [[ -r "${INFISICAL_LICENSE_KEY_FILE}" ]] || { echo "INFISICAL_LICENSE_KEY_FILE ${INFISICAL_LICENSE_KEY_FILE} is not readable" >&2; exit 1; }
  INFISICAL_LICENSE_KEY="$(tr -d '[:space:]' < "${INFISICAL_LICENSE_KEY_FILE}")"
fi

# The proxy in front of Infisical: its namespace (admitted by the NetworkPolicy) and the
# in-cluster HTTPS address clients use.
case "${INGRESS_MODE}" in
  ingress)
    PROXY_NAMESPACE="${INGRESS_SERVICE%%/*}"
    : "${INFISICAL_INTERNAL_URL:=https://${INGRESS_SERVICE##*/}.${PROXY_NAMESPACE}.svc.cluster.local}" ;;
  gateway)
    PROXY_NAMESPACE="${GATEWAY_CONTROLLER_NAMESPACE}"
    : "${INFISICAL_INTERNAL_URL:=https://infisical-https.envoy-gateway-system.svc.cluster.local}" ;;
  *) echo "INGRESS_MODE must be ingress or gateway, not ${INGRESS_MODE}" >&2; exit 1 ;;
esac

NS_INFISICAL="infisical"
NS_DATA="infisical-data"
NS_GATEWAY="infisical-gateway"
# Namespaces only the gateway mode uses.
GATEWAY_NAMESPACES=(); [[ "${INGRESS_MODE}" == gateway ]] && GATEWAY_NAMESPACES=("${NS_GATEWAY}")
NS_OPERATOR="infisical-operator"
NS_APPS="team-payments"
NS_APPS_B="team-checkout"

# Local checks (port-forwards on 127.0.0.1, the Infisical hostname pinned with --resolve)
# must not go through a corporate HTTP proxy that the client VM may have configured.
_no_proxy="${NO_PROXY:-}${NO_PROXY:+${no_proxy:+,}}${no_proxy:-}"
export NO_PROXY="${_no_proxy:+${_no_proxy},}127.0.0.1,localhost,${INFISICAL_HOSTNAME}"
export no_proxy="${NO_PROXY}"
unset _no_proxy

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
  repo="${repo#docker.io/}"; repo="${repo#mirror.gcr.io/}"; repo="${repo#ghcr.io/}"; repo="${repo#quay.io/}"; repo="${repo#registry.k8s.io/}"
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

# A namespace that exists only for one test. Refuses a namespace of the same name that the
# kit did not create, and recreates one left by an earlier, interrupted run, so every test
# starts clean and cleanup deletes only what the kit owns.
TEST_NS_LABEL="vks-validation.infisical.com/test-namespace"
ensure_test_namespace() {
  local name="$1" level="$2" current owned
  # --ignore-not-found prints nothing only when the namespace is absent; any other error
  # stops the script instead of being taken for "absent".
  current="$(k get namespace "${name}" --ignore-not-found -o json)"
  if [[ -n "${current}" ]]; then
    owned="$(jq -r --arg l "${TEST_NS_LABEL}" '.metadata.labels[$l] // empty' <<<"${current}")"
    [[ "${owned}" == true ]] || die "namespace ${name} exists and was not created by this kit; delete or rename it, then run again"
    k delete namespace "${name}" --wait=true --timeout=300s >/dev/null
  fi
  # create (not apply) fails if a namespace of this name appeared in the meantime.
  k create namespace "${name}" >/dev/null
  k label namespace "${name}" --overwrite "${TEST_NS_LABEL}=true" \
    "pod-security.kubernetes.io/enforce=${level}" \
    "pod-security.kubernetes.io/audit=restricted" \
    "pod-security.kubernetes.io/warn=restricted" >/dev/null
  info "namespace ${name} (test namespace, PSA enforce=${level})"
}

# Applies a Secret from KEY=VALUE lines on stdin, so values never appear in process
# arguments. Usage: printf 'A=1\nB=2\n' | secret_apply NAMESPACE NAME [TYPE]
secret_apply() {
  local ns="$1" name="$2" type="${3:-Opaque}"
  jq -Rn --arg ns "${ns}" --arg name "${name}" --arg type "${type}" '
    {apiVersion: "v1", kind: "Secret", type: $type, metadata: {name: $name, namespace: $ns},
     stringData: ([inputs | select(length > 0) | (capture("^(?<key>[A-Za-z0-9_.-]+)=(?<value>.*)$") // error("secret_apply: line without KEY= (multiline values are not supported)"))] | from_entries)}' \
    | k apply -f - >/dev/null
}

# Starts a kubectl port-forward in the background and prints its PID. kubectl runs as
# the background process itself (not inside a function subshell), so killing the PID
# really closes the forward. Usage: pid="$(port_forward NAMESPACE TARGET LOCAL:REMOTE)"
port_forward() {
  if [[ -n "${KUBE_CONTEXT}" ]]; then
    kubectl --context "${KUBE_CONTEXT}" -n "$1" port-forward "$2" "$3" >/dev/null 2>&1 &
  else
    kubectl -n "$1" port-forward "$2" "$3" >/dev/null 2>&1 &
  fi
  echo $!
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

# Opens a port-forward to the Infisical service for API calls from this machine. The
# script owns the forward (tracked by PID), so a stale forward to another cluster is
# never reused. It is closed when the script exits.
api_connect() {
  local pidfile="${STATE_DIR}/port-forward.pid"
  if [[ -f "${pidfile}" ]] && pf_is_ours "$(cat "${pidfile}")" \
     && curl -sf --max-time 5 "${API_URL}/api/status" >/dev/null 2>&1; then
    return
  fi
  # A port-forward dies with its pod (after an upgrade or failover); replace it.
  api_disconnect
  if curl -s --max-time 2 "${API_URL}/api/status" >/dev/null 2>&1; then
    die "port ${API_LOCAL_PORT} is already in use by another process; stop it or set API_LOCAL_PORT"
  fi
  port_forward "${NS_INFISICAL}" svc/infisical-infisical-standalone-infisical "${API_LOCAL_PORT}:8080" > "${pidfile}"
  wait_until 30 curl -sf "${API_URL}/api/status" || die "could not reach Infisical through port-forward"
}
# True when PID is a running kubectl port-forward to the Infisical service.
pf_is_ours() { grep -q "port-forward svc/infisical-infisical-standalone-infisical ${API_LOCAL_PORT}:8080" <<<"$(ps -p "$1" -o args= 2>/dev/null)"; }
api_disconnect() {
  if [[ -f "${STATE_DIR}/port-forward.pid" ]] && pf_is_ours "$(cat "${STATE_DIR}/port-forward.pid")"; then
    kill "$(cat "${STATE_DIR}/port-forward.pid")" 2>/dev/null || true
  fi
  rm -f "${STATE_DIR}/port-forward.pid"
}

# Runs curl with a bearer token read from a private file instead of the command line.
# Usage: curl_token TOKEN curl-args...
curl_token() {
  local token="$1"; shift
  local hdr; hdr="$(mktemp "${STATE_DIR}/hdr.XXXXXX")"
  printf 'Authorization: Bearer %s\n' "${token}" > "${hdr}"
  local rc=0; curl -H @"${hdr}" "$@" || rc=$?
  rm -f "${hdr}"; return "${rc}"
}

# Calls the Infisical API with the admin token. Usage: api METHOD PATH [JSON_BODY]
# Prints the response body. Returns non-zero, with the error on stderr, when the request
# fails to complete or the response is not 2xx. The body is sent on stdin, not argv.
api() {
  local method="$1" path="$2" body="${3:-}" token out code rc=0
  token="${INFISICAL_TOKEN:-$(state_get ADMIN_TOKEN)}"
  api_connect
  out="$(mktemp "${STATE_DIR}/api.XXXXXX")"
  if [[ -n "${body}" ]]; then
    code="$(printf '%s' "${body}" | curl_token "${token}" -sS -o "${out}" -w '%{http_code}' -X "${method}" "${API_URL}${path}" \
      -H 'Content-Type: application/json' --data-binary @-)" || rc=$?
  else
    code="$(curl_token "${token}" -sS -o "${out}" -w '%{http_code}' -X "${method}" "${API_URL}${path}")" || rc=$?
  fi
  if (( rc != 0 )) || [[ ! "${code}" =~ ^2[0-9][0-9]$ ]]; then
    printf '%s    API %s %s -> curl exit %s, HTTP %s: %s%s\n' "${c_red}" "${method}" "${path}" "${rc}" "${code:-none}" "$(cat "${out}")" "${c_reset}" >&2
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
  [[ "${result}" == FAIL ]] && TESTS_FAILED=$((TESTS_FAILED + 1))
  return 0
}
# A script that recorded a FAIL exits with status 3 (a hard error exits 1), so make all
# can finish the remaining stages and the report, and still exit non-zero.
TESTS_FAILED=0
on_exit() {
  local rc=$?
  api_disconnect
  if (( rc == 0 && TESTS_FAILED > 0 )); then
    printf '%s    %s test(s) failed; see %s%s\n' "${c_red}" "${TESTS_FAILED}" "${EVIDENCE_DIR}/results.tsv" "${c_reset}" >&2
    exit 3
  fi
}
trap on_exit EXIT

# Records a change the kit had to make to the documented install for VKS.
# Usage: delta ID "what changed" "why"
delta() {
  printf '    %s[VKS DELTA]%s %s %s\n' "${c_yellow}" "${c_reset}" "$1" "$2"
  printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" >> "${EVIDENCE_DIR}/deltas.tsv"
}
default_profile() { [[ "${INSTALL_PROFILE}" != "production" ]]; }

# Runs a command, shows it, and saves the command plus its output as evidence.
# Usage: capture NAME -- command args...
capture() {
  local name="$1"; shift; [[ "$1" == "--" ]] && shift
  local file="${EVIDENCE_DIR}/${name}.txt"
  { echo "\$ $*"; "$@" 2>&1; } | tee "${file}" | sed 's/^/    /'
}

# The state directory belongs to one cluster. Refuse to reuse its credentials and IDs
# against a different cluster. Usage: bind_state_to_cluster (called by preflight and install)
bind_state_to_cluster() {
  local uid saved
  uid="$(k get namespace kube-system -o jsonpath='{.metadata.uid}')" || die "cannot reach the cluster (KUBE_CONTEXT=${KUBE_CONTEXT:-current})"
  saved="$(state_get CLUSTER_UID)"
  if [[ -z "${saved}" ]]; then state_set CLUSTER_UID "${uid}"
  elif [[ "${saved}" != "${uid}" ]]; then
    die "${STATE_DIR} holds state for another cluster. Use a different STATE_DIR for this cluster"
  fi
}
