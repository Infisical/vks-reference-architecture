#!/usr/bin/env bash
# Enterprise operations tests. Each test records PASS/FAIL/SKIP to the evidence file.
#   ROT  secret rotation reaches workloads through the Operator and the CSI provider
#   ISO  tenant isolation (identity scope) and network isolation (NetworkPolicy)
#   HA   availability while Infisical pods, the Postgres primary, the Redis master, and a node fail
#   UPG  rolling upgrade of Infisical with no failed reads
#   DR   backup, restore into a fresh database, and decrypt with the escrowed root key
#   AUD  audit events land in the separate audit database; optional SIEM stream
#   PSA  Pod Security posture of every namespace the kit uses
# Run all tests, or name groups: ./validate.sh ROT ISO
source "$(dirname "$0")/lib/common.sh"
require kubectl jq openssl
bind_state_to_cluster
api_connect

GROUPS_TO_RUN="${*:-ROT ISO UPG AUD PSA DR HA}"
want() { [[ " ${GROUPS_TO_RUN} " == *" $1 "* ]]; }

# Waits until Postgres, Redis, and Infisical are all healthy, so each failure test
# starts from a clean state instead of stacking on the previous one.
wait_healthy() {
  if default_profile; then
    k -n "${NS_INFISICAL}" rollout status statefulset/postgresql --timeout=300s >/dev/null 2>&1 || warn "bundled Postgres not ready"
    k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=300s >/dev/null || warn "Infisical not fully ready"
    return
  fi
  pg_ok() { [[ "$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.phase}')" == "Cluster in healthy state" ]]; }
  wait_until 600 pg_ok || warn "Postgres not healthy after 10 minutes"
  k -n "${NS_DATA}" rollout status statefulset/redis-node --timeout=300s >/dev/null || warn "Redis not fully ready"
  k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=300s >/dev/null || warn "Infisical not fully ready"
}

PAYMENTS_PROJECT="$(state_get PROJECT_PAYMENTS)"
PAYMENTS_ID="$(k -n "${NS_APPS}" get secret infisical-identity-payments-app -o jsonpath='{.data.identityId}' | base64 -d)"
CHECKOUT_ID="$(k -n "${NS_APPS_B}" get secret infisical-identity-checkout-app -o jsonpath='{.data.identityId}' | base64 -d)"
CURL_IMAGE="$(image_repo docker.io/curlimages/curl):8.14.1"
POD_SC='{"runAsNonRoot":true,"runAsUser":10001,"runAsGroup":10001,"seccompProfile":{"type":"RuntimeDefault"}}'
CTR_SC='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

set_secret() { # path name value
  api PATCH "/api/v4/secrets/$2" "$(jq -cn --arg p "${PAYMENTS_PROJECT}" --arg sp "$1" --arg v "$3" \
    '{projectId:$p, environment:"prod", secretPath:$sp, secretValue:$v}')" >/dev/null
}
# Seconds until a command's output equals the expected value, or -1 after the timeout.
seconds_until_equal() { # timeout expected cmd...
  local timeout="$1" expected="$2"; shift 2
  local start=${SECONDS}
  while (( SECONDS - start < timeout )); do
    [[ "$("$@" 2>/dev/null)" == "${expected}" ]] && { echo $((SECONDS - start)); return; }
    sleep 2
  done
  echo -1
}

# ---- Read probe -----------------------------------------------------------
# A pod in team-payments that logs in with Kubernetes Auth and reads a secret twice
# a second, printing one line per request: "<unix-time> <http-code>".
# Usage: probe_start NAME [NODE_TO_AVOID]
probe_start() {
  local name="$1" avoid="${2:-}" affinity=""
  [[ -n "${avoid}" ]] && affinity="affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchExpressions: [{key: kubernetes.io/hostname, operator: NotIn, values: [${avoid}]}]}]}}}"
  k -n "${NS_APPS}" delete pod "${name}" --ignore-not-found --wait=true >/dev/null
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: ${name}, namespace: ${NS_APPS}, labels: {app: read-probe}}
spec:
  ${affinity}
  serviceAccountName: payments-app
  restartPolicy: Never
  securityContext: ${POD_SC}
  containers:
    - name: probe
      image: ${CURL_IMAGE}
      securityContext: ${CTR_SC}
      command: [sh, -c]
      args:
        - |
          url="${INFISICAL_INTERNAL_URL}"
          login() {
            jwt=\$(cat /var/run/secrets/infisical/token)
            curl -s --cacert /ca/ca.crt --max-time 5 -X POST "\$url/api/v1/auth/kubernetes-auth/login" -H 'Content-Type: application/json' \
              -d "{\"identityId\":\"${PAYMENTS_ID}\",\"jwt\":\"\$jwt\"}" | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p'
          }
          token=""
          while true; do
            [ -z "\$token" ] && token=\$(login)
            code=\$(curl -s --cacert /ca/ca.crt -o /dev/null -w '%{http_code}' --max-time 3 -H "Authorization: Bearer \$token" \
              "\$url/api/v4/secrets/API_KEY?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/")
            [ "\$code" = 401 ] && token=""
            echo "\$(date +%s) \$code"
            sleep 0.5
          done
      volumeMounts:
        - {name: token, mountPath: /var/run/secrets/infisical, readOnly: true}
        - {name: ca, mountPath: /ca, readOnly: true}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
  volumes:
    - name: token
      projected:
        sources: [{serviceAccountToken: {audience: infisical, expirationSeconds: 3600, path: token}}]
    - name: ca
      configMap: {name: lab-root-ca}
EOF
  k -n "${NS_APPS}" wait pod/"${name}" --for=condition=Ready --timeout=120s >/dev/null
  sleep 5
}
# Prints "<total> <failed> <longest-failure-seconds>" for the probe's log since it started.
probe_stop() {
  local name="$1"
  k -n "${NS_APPS}" logs "${name}" > "${EVIDENCE_DIR}/${name}.log"
  k -n "${NS_APPS}" delete pod "${name}" --wait=false >/dev/null
  # Prints "<total> <failed> <longest-failure-seconds> <first-code> <last-code>".
  awk 'NF==2 { total++; if (total==1) first=$2; lastcode=$2
               if ($2 != "200") { failed++; if (!start) start=$1; failend=$1 }
               else if (start) { gap=$1-start; if (gap>max) max=gap; start=0 } }
       END { if (start) { gap=failend-start+1; if (gap>max) max=gap }
             printf "%d %d %d %s %s\n", total, failed+0, max+0, (first==""?"none":first), (lastcode==""?"none":lastcode) }' "${EVIDENCE_DIR}/${name}.log"
}
# Records an availability test from probe output.
# Usage: ha_result ID "description" "<total> <failed> <gap> <first> <last>" MAX_GAP_SECONDS MAX_FAILED
# PASS needs: reads succeeded before the fault and after it, the longest run of failed
# reads within MAX_GAP_SECONDS, and at most MAX_FAILED failed reads in total.
ha_result() {
  local id="$1" desc="$2" total failed gap first last; read -r total failed gap first last <<<"$3"
  local max_gap="$4" max_failed="$5"
  local detail="${total} reads, ${failed} failed, longest outage ${gap}s"
  if (( total > 0 )) && [[ "${first}" == 200 && "${last}" == 200 ]] && (( gap <= max_gap && failed <= max_failed )); then
    record "${id}" PASS "${desc}" "${detail}"
  else
    record "${id}" FAIL "${desc}" "${detail}; first read ${first:-none}, last read ${last:-none}"
  fi
}

# ===========================================================================
if want ROT; then
  step "ROT: rotation reaches workloads"
  # Every delivery path is timed from the same change and polled in one loop, so no
  # path's time includes waiting for another.
  new="rotated-$(rand_hex 8)"
  before_gen="$(k -n "${NS_APPS}" get deploy payments-api -o jsonpath='{.metadata.generation}')"
  csi_pod="$(newest_pod "${NS_APPS}" app=payments-worker)"
  set_secret /database DB_PASSWORD "${new}"
  t0=${SECONDS}
  info "DB_PASSWORD rotated at $(date -u +%H:%M:%S)"
  op_secs=-1; csi_secs=-1
  [[ -n "${csi_pod}" ]] || csi_secs=skip
  while (( SECONDS - t0 < 300 )); do
    if [[ "${op_secs}" == -1 ]] && [[ "$(k -n "${NS_APPS}" get secret payments-api-env -o jsonpath='{.data.DB_PASSWORD}' | base64 -d)" == "${new}" ]]; then op_secs=$((SECONDS - t0)); fi
    if [[ "${csi_secs}" == -1 ]] && [[ "$(k -n "${NS_APPS}" exec "${csi_pod}" -- cat /mnt/secrets/db-password 2>/dev/null)" == "${new}" ]]; then csi_secs=$((SECONDS - t0)); fi
    [[ "${op_secs}" != -1 && "${csi_secs}" != -1 ]] && break
    sleep 2
  done
  [[ "${op_secs}" != -1 ]] && record ROT-01 PASS "Operator updated the Kubernetes Secret" "${op_secs}s after the change" \
    || record ROT-01 FAIL "Operator did not update the Secret within 300s"
  if [[ "${csi_secs}" == skip ]]; then record ROT-03 SKIP "payments-worker not running"
  elif [[ "${csi_secs}" != -1 ]] && [[ "$(newest_pod "${NS_APPS}" app=payments-worker)" == "${csi_pod}" ]]; then
    record ROT-03 PASS "CSI-mounted file updated in place, same pod" "${csi_secs}s after the change"
  else record ROT-03 FAIL "CSI file not updated in place within 300s"; fi

  if wait_until 180 sh -c "[ \"\$(kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_APPS} get deploy payments-api -o jsonpath='{.metadata.generation}')\" != '${before_gen}' ]" \
     && k -n "${NS_APPS}" rollout status deploy/payments-api --timeout=180s >/dev/null; then
    pod="$(newest_pod "${NS_APPS}" app=payments-api)"
    [[ "$(k -n "${NS_APPS}" exec "${pod}" -- printenv DB_PASSWORD)" == "${new}" ]] \
      && record ROT-02 PASS "auto-reload rolled payments-api; new pods have the rotated value" "rollout done $((SECONDS - t0))s after the change" \
      || record ROT-02 FAIL "payments-api rolled but env is stale"
  else
    record ROT-02 FAIL "payments-api did not roll after the Secret changed"
  fi
fi

# ===========================================================================
if want ISO; then
  step "ISO: tenant and network isolation"
  # Bodies go on stdin and tokens in a private header file, never on the command line.
  login() { # identityId namespace serviceaccount audience -> writes body to $out, prints HTTP code
    local jwt; jwt="$(k -n "$2" create token "$3" ${4:+--audience "$4"} --duration=10m)"
    jq -cn --arg i "$1" --arg j "${jwt}" '{identityId:$i, jwt:$j}' \
      | curl -s -o "${out}" -w '%{http_code}' -X POST "${API_URL}/api/v1/auth/kubernetes-auth/login" \
          -H 'Content-Type: application/json' --data-binary @-
  }
  out="$(mktemp "${STATE_DIR}/iso.XXXXXX")"
  # Positive control: the payments identity logs in from its own service account.
  code="$(login "${PAYMENTS_ID}" "${NS_APPS}" payments-app infisical)"
  if [[ "${code}" != 200 ]]; then
    record ISO-01 FAIL "control login for the payments identity failed (HTTP ${code}); isolation results would be meaningless"
  else
    code="$(login "${PAYMENTS_ID}" "${NS_APPS_B}" checkout-app infisical)"
    [[ "${code}" == 401 || "${code}" == 403 ]] && record ISO-01 PASS "checkout's service account cannot log in as the payments identity" "HTTP ${code}; control login HTTP 200" \
      || record ISO-01 FAIL "cross-tenant login returned HTTP ${code}"
    code="$(login "${PAYMENTS_ID}" "${NS_APPS}" payments-app "")"
    [[ "${code}" == 401 || "${code}" == 403 ]] && record ISO-02 PASS "payments token without the infisical audience is rejected" "HTTP ${code}; control login HTTP 200" \
      || record ISO-02 FAIL "token with the wrong audience returned HTTP ${code}"
  fi

  code="$(login "${CHECKOUT_ID}" "${NS_APPS_B}" checkout-app "")"
  tok="$(jq -r '.accessToken // empty' "${out}")"
  if [[ "${code}" != 200 || -z "${tok}" ]]; then
    record ISO-03 FAIL "checkout identity could not log in (HTTP ${code})"
    record ISO-04 FAIL "checkout identity could not log in (HTTP ${code})"
  else
    own="$(curl_token "${tok}" -s -o /dev/null -w '%{http_code}' "${API_URL}/api/v4/secrets/API_KEY?projectId=$(state_get PROJECT_CHECKOUT)&environment=prod&secretPath=/")"
    code="$(curl_token "${tok}" -s -o /dev/null -w '%{http_code}' "${API_URL}/api/v4/secrets/DB_PASSWORD?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/database")"
    [[ "${own}" == 200 && ( "${code}" == 403 || "${code}" == 404 ) ]] && record ISO-03 PASS "checkout identity cannot read payments secrets" "HTTP ${code}; own project HTTP ${own}" \
      || record ISO-03 FAIL "cross-project read returned HTTP ${code}; own project HTTP ${own}"
    code="$(jq -cn --arg p "$(state_get PROJECT_CHECKOUT)" '{projectId:$p, environment:"prod", secretPath:"/", secretValue:"x"}' \
      | curl_token "${tok}" -s -o /dev/null -w '%{http_code}' -X PATCH -H 'Content-Type: application/json' --data-binary @- "${API_URL}/api/v4/secrets/API_KEY")"
    [[ "${code}" == 403 ]] && record ISO-04 PASS "viewer role cannot modify its own project's secrets" "HTTP ${code}" \
      || record ISO-04 FAIL "viewer write returned HTTP ${code}"
  fi
  rm -f "${out}"

  ensure_test_namespace untrusted restricted
  # Prints the HTTP code (000 on timeout), or "noprobe" if the probe pod never ran.
  # Usage: net_probe NAMESPACE URL [CA_CONFIGMAP]
  net_probe() {
    local ns="$1" url="$2" cm="${3:-}" vols="" mounts="" ca_args=""
    if [[ -n "${cm}" ]]; then
      vols=",\"volumes\":[{\"name\":\"ca\",\"configMap\":{\"name\":\"${cm}\"}}]"
      mounts=",\"volumeMounts\":[{\"name\":\"ca\",\"mountPath\":\"/ca\",\"readOnly\":true}]"
      ca_args="\"--cacert\",\"/ca/ca.crt\","
    fi
    # Create, wait, read logs: `kubectl run -i` can miss the output of a pod that exits
    # before kubectl attaches.
    local out="" name="net-probe-${RANDOM}" phase=""
    k -n "${ns}" run "${name}" --restart=Never --image="${CURL_IMAGE}" \
      --overrides="{\"spec\":{\"securityContext\":${POD_SC}${vols},\"containers\":[{\"name\":\"c\",\"image\":\"${CURL_IMAGE}\",\"args\":[${ca_args}\"-s\",\"-o\",\"/dev/null\",\"-w\",\"probe:%{http_code}\",\"--max-time\",\"5\",\"${url}/api/status\"],\"securityContext\":${CTR_SC}${mounts}}]}}" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do
      phase="$(k -n "${ns}" get pod "${name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "${phase}" == Succeeded || "${phase}" == Failed ]] && break
      sleep 2
    done
    out="$(k -n "${ns}" logs "${name}" 2>/dev/null || true)"
    k -n "${ns}" delete pod "${name}" --wait=false >/dev/null 2>&1 || true
    [[ "${out}" == *probe:* ]] && echo "${out##*probe:}" | cut -c1-3 || echo noprobe
  }
  # Prints "open" if a TCP connection to HOST:PORT succeeds, "closed" if it times out or is
  # refused, "error:<curl exit code>" for anything else (DNS, setup), or "noprobe" if the
  # probe pod never ran. Usage: tcp_probe NAMESPACE HOST PORT [POD_LABELS]
  tcp_probe() {
    local ns="$1" host="$2" port="$3" labels="${4:-}" out="" name="tcp-probe-${RANDOM}" phase=""
    k -n "${ns}" run "${name}" --restart=Never --image="${CURL_IMAGE}" ${labels:+--labels="${labels}"} \
      --overrides="{\"spec\":{\"securityContext\":${POD_SC},\"containers\":[{\"name\":\"c\",\"image\":\"${CURL_IMAGE}\",\"args\":[\"-s\",\"-o\",\"/dev/null\",\"-w\",\"probe:%{time_connect}:%{exitcode}\",\"--connect-timeout\",\"5\",\"--max-time\",\"6\",\"telnet://${host}:${port}\"],\"securityContext\":${CTR_SC}}]}}" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do
      phase="$(k -n "${ns}" get pod "${name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "${phase}" == Succeeded || "${phase}" == Failed ]] && break
      sleep 2
    done
    out="$(k -n "${ns}" logs "${name}" 2>/dev/null || true)"
    k -n "${ns}" delete pod "${name}" --wait=false >/dev/null 2>&1 || true
    # time_connect stays 0 when no connection was made. Exit codes: 28 timeout (dropped
    # by a NetworkPolicy), 7 connection refused.
    local res connect code
    if [[ "${out}" != *probe:* ]]; then echo noprobe; return; fi
    res="${out##*probe:}"; connect="${res%%:*}"; code="${res##*:}"
    if awk -v t="${connect}" 'BEGIN { exit !(t + 0 > 0) }'; then echo open
    elif [[ "${code}" == 28 || "${code}" == 7 ]]; then echo closed
    else echo "error:${code}"; fi
  }
  direct="http://infisical-infisical-standalone-infisical.${NS_INFISICAL}.svc.cluster.local:8080"
  # Control: a tenant pod reaches Infisical through the ingress proxy over verified HTTPS.
  control="$(net_probe "${NS_APPS}" "${INFISICAL_INTERNAL_URL}" lab-root-ca)"
  [[ "${control}" == 200 ]] && record ISO-06 PASS "a tenant pod reaches Infisical through the ingress proxy over HTTPS, certificate verified" \
    || record ISO-06 FAIL "tenant pod could not reach Infisical through the ingress proxy: ${control}"
  if [[ "${control}" != 200 ]]; then
    record ISO-05 FAIL "control probe failed, so a blocked result proves nothing" "control: ${control}"
  else
    tenant_direct="$(net_probe "${NS_APPS}" "${direct}")"
    other_direct="$(net_probe untrusted "${direct}")"
    if [[ "${tenant_direct}" == 000 && "${other_direct}" == 000 ]]; then
      record ISO-05 PASS "no pod reaches the Infisical pods directly; only the ingress proxy does (NetworkPolicy)" "tenant and unrelated namespaces both timed out; control HTTP 200"
    else
      record ISO-05 FAIL "Infisical pods reachable without the ingress proxy" "tenant: ${tenant_direct}, unrelated namespace: ${other_direct}"
    fi
  fi
  # ISO-07: only Infisical reaches PostgreSQL and Redis. Each Service must have ready
  # endpoints first, so a closed port is the NetworkPolicy, not a missing service.
  if default_profile; then
    stores=("postgresql.${NS_INFISICAL}.svc.cluster.local:5432" "redis-master.${NS_INFISICAL}.svc.cluster.local:6379")
  else
    stores=("infisical-db-rw.${NS_DATA}.svc.cluster.local:5432" "redis.${NS_DATA}.svc.cluster.local:6379")
  fi
  reachable=""; probes=""
  for hp in "${stores[@]}"; do
    svc="${hp%%.*}"; svc_ns="$(cut -d. -f2 <<<"${hp}")"
    ready="$(k -n "${svc_ns}" get endpointslices -l "kubernetes.io/service-name=${svc}" -o json \
      | jq '[.items[].endpoints[]? | select(.conditions.ready != false)] | length')"
    [[ "${ready}" -gt 0 ]] || reachable+="${svc}(no ready endpoints) "
  done
  # Control: a pod the NetworkPolicies admit (labeled like the Infisical pods, in their
  # namespace) must reach each exact host and port, so "closed" below means blocked, not
  # broken. The label alone matches neither the Infisical Service nor its Deployment,
  # which also select on app and release, so the control pod receives no traffic.
  for hp in "${stores[@]}"; do
    r="$(tcp_probe "${NS_INFISICAL}" "${hp%:*}" "${hp##*:}" component=infisical)"
    probes+="control->${hp%%.*}:${r} "
    [[ "${r}" == open ]] || reachable+="control->${hp%%.*}(${r}, expected open) "
  done
  for ns in "${NS_APPS}" untrusted; do
    for hp in "${stores[@]}"; do
      r="$(tcp_probe "${ns}" "${hp%:*}" "${hp##*:}")"
      probes+="${ns}->${hp%%.*}:${r} "
      [[ "${r}" == closed ]] || reachable+="${ns}->${hp%%.*}(${r}) "
    done
  done
  [[ -z "${reachable}" ]] && record ISO-07 PASS "no pod outside Infisical reaches PostgreSQL or Redis (NetworkPolicy)" "${probes}" \
    || record ISO-07 FAIL "data stores reachable from outside Infisical, or the probe could not run" "${reachable}"
  k delete namespace untrusted --wait=false >/dev/null
fi

# ===========================================================================
if want HA; then
  wait_healthy
  step "HA-01: delete one Infisical pod"
  probe_start ha-01-probe
  victim="$(k -n "${NS_INFISICAL}" get pods -l component=infisical -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null and any(.status.conditions[]?; .type=="Ready" and .status=="True"))][0].metadata.name // empty')"
  [[ -n "${victim}" ]] || die "no ready Infisical pod to delete"
  k -n "${NS_INFISICAL}" delete pod "${victim}" --wait=false >/dev/null
  sleep 45
  ha_result HA-01 "no failed secret reads while a ready Infisical pod (${victim}) is deleted" "$(probe_stop ha-01-probe)" 0 0

  if default_profile; then
    for t in HA-02 HA-03 HA-04; do
      record "${t}" SKIP "Option A runs single-instance PostgreSQL and Redis (Option B covers this)"
    done
  else
  wait_healthy
  step "HA-02: delete the Postgres primary"
  old_primary="$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')"
  probe_start ha-02-probe
  k -n "${NS_DATA}" delete pod "${old_primary}" --wait=false >/dev/null
  wait_until 180 sh -c "[ \"\$(kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_DATA} get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')\" != '${old_primary}' ]" || true
  sleep 30
  new_primary="$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')"
  result="$(probe_stop ha-02-probe)"
  if [[ "${new_primary}" == "${old_primary}" ]]; then record HA-02 FAIL "Postgres primary did not change after deleting ${old_primary}"
  else ha_result HA-02 "reads recover after Postgres failover (${old_primary} -> ${new_primary})" "${result}" 60 120; fi
  if set_secret / FEATURE_FLAGS "{\"failoverTest\":\"$(date +%s)\"}"; then record HA-02b PASS "writes succeed on the new Postgres primary"; else record HA-02b FAIL "write failed after failover"; fi

  wait_healthy
  step "HA-03: delete the Redis master"
  redis_pw="$(state_get REDIS_PASSWORD)"
  REDIS_CLI_TLS=""; [[ "${REDIS_TLS}" == true ]] && REDIS_CLI_TLS="--tls --cacert /opt/bitnami/redis/certs/ca.crt"
  # Prints the replication role of a Redis pod. The password goes on stdin, not in the
  # exec arguments.
  redis_role() {
    local info
    # shellcheck disable=SC2086,SC2016
    info="$(k -n "${NS_DATA}" exec -i "$1" -c redis -- sh -c 'read -r REDISCLI_AUTH; export REDISCLI_AUTH; exec redis-cli "$@" info replication' sh ${REDIS_CLI_TLS} <<<"${redis_pw}" 2>/dev/null || true)"
    sed -n 's/^role:\([a-z]*\).*/\1/p' <<<"${info}"
  }
  master_pod=""
  for p in $(k -n "${NS_DATA}" get pods -l app.kubernetes.io/instance=redis -o jsonpath='{.items[*].metadata.name}'); do
    if [[ "$(redis_role "${p}")" == master ]]; then master_pod="${p}"; break; fi
  done
  [[ -n "${master_pod}" ]] || die "could not find the Redis master"
  probe_start ha-03-probe
  k -n "${NS_DATA}" delete pod "${master_pod}" --wait=false >/dev/null
  sleep 60
  new_master=""
  for p in $(k -n "${NS_DATA}" get pods -l app.kubernetes.io/instance=redis -o jsonpath='{.items[*].metadata.name}'); do
    if [[ "$(redis_role "${p}")" == master ]]; then new_master="${p}"; fi
  done
  info "Redis master after failover: ${new_master:-unknown}"
  result="$(probe_stop ha-03-probe)"
  if [[ -z "${new_master}" ]]; then record HA-03 FAIL "no Redis master found after deleting ${master_pod}"
  elif [[ "${new_master}" == "${master_pod}" ]]; then record HA-03 FAIL "Sentinel did not promote another node: ${master_pod} is still the master"
  else ha_result HA-03 "reads continue through Redis Sentinel failover (master was ${master_pod}, now ${new_master})" "${result}" 30 60; fi
  if set_secret / FEATURE_FLAGS "{\"redisFailover\":\"$(date +%s)\"}"; then record HA-03b PASS "writes succeed after Redis failover"; else record HA-03b FAIL "write failed after Redis failover"; fi

  wait_healthy
  step "HA-04: drain a worker node"
  primary_node="$(k -n "${NS_DATA}" get pod "$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')" -o jsonpath='{.spec.nodeName}')"
  node="$(k -n "${NS_INFISICAL}" get pod -l component=infisical -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | grep -v -x "${primary_node}" | head -1)"
  k get pods -A -o wide --field-selector "spec.nodeName=${node}" --no-headers | awk '{print $1"/"$2}' > "${EVIDENCE_DIR}/ha-04-pods-on-node.txt"
  [[ -n "${node}" ]] || die "no worker node to drain"
  # The probe runs on another node, so the drain does not evict the probe itself.
  probe_start ha-04-probe "${node}"
  trap 'k uncordon "${node}" >/dev/null 2>&1 || true; on_exit' EXIT
  if k drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=300s >/dev/null 2>"${EVIDENCE_DIR}/ha-04-drain.txt"; then
    sleep 20
    left="$(k -n "${NS_INFISICAL}" get pods -l component=infisical -o wide --field-selector "spec.nodeName=${node}" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "${left}" == 0 ]]; then
      ha_result HA-04 "reads continue while node ${node} is drained (PodDisruptionBudgets respected)" "$(probe_stop ha-04-probe)" 5 10
    else
      probe_stop ha-04-probe >/dev/null; record HA-04 FAIL "drain reported success but ${left} Infisical pod(s) remain on ${node}"
    fi
  else
    probe_stop ha-04-probe >/dev/null; record HA-04 FAIL "drain of ${node} did not complete (see ha-04-drain.txt)"
  fi
  k uncordon "${node}" >/dev/null
  trap on_exit EXIT
  k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=300s >/dev/null || warn "Infisical not fully ready after uncordon"
  fi
fi

# ===========================================================================
if want UPG; then
  step "UPG-01: rolling upgrade to ${INFISICAL_UPGRADE_TAG}"
  before="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.spec.template.spec.containers[0].image}')"
  probe_start upg-01-probe
  h upgrade infisical infisical-helm-charts/infisical-standalone --version "${CHART_INFISICAL_VERSION}" --namespace "${NS_INFISICAL}" \
    -f "${STATE_DIR}/infisical-values.yaml" --set infisical.image.tag="${INFISICAL_UPGRADE_TAG}" >/dev/null
  if ! k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=600s >/dev/null; then
    probe_stop upg-01-probe >/dev/null
    record UPG-01 FAIL "upgrade rollout to ${INFISICAL_UPGRADE_TAG} did not finish in 10 minutes"
  else
    sleep 10
    running="$(k -n "${NS_INFISICAL}" get pods -l component=infisical -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | .spec.containers[0].image | sub(".*:"; "")] | unique | join(",")')"
    result="$(probe_stop upg-01-probe)"
    if [[ "${before##*:}" == "${INFISICAL_UPGRADE_TAG}" ]]; then
      record UPG-01 FAIL "already running ${INFISICAL_UPGRADE_TAG}; nothing was upgraded. Reinstall at the chart's version to repeat the test"
    elif [[ "${running}" != "${INFISICAL_UPGRADE_TAG}" ]]; then
      record UPG-01 FAIL "pods run ${running}, expected only ${INFISICAL_UPGRADE_TAG}"
    else
      state_set UPGRADED_IMAGE_TAG "${INFISICAL_UPGRADE_TAG}"
      ha_result UPG-01 "zero failed reads during the rolling upgrade ${before##*:} -> ${INFISICAL_UPGRADE_TAG}" "${result}" 0 0
    fi
  fi
fi

# ===========================================================================
if want DR && default_profile; then
  record DR-01 SKIP "the restore drill uses CloudNativePG (Option B)"
elif want DR; then
  step "DR-01: back up, restore into a fresh cluster, decrypt with the escrowed key"
  primary="$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')"
  # Encrypted at rest, as Infisical's hardening guide shows (gpg, AES-256, symmetric).
  require gpg
  dump="${STATE_DIR}/backup-$(date -u +%Y%m%dT%H%M%SZ).dump.gpg"
  passfile="${STATE_DIR}/escrow/backup-passphrase"
  [[ -s "${passfile}" ]] || { rand_b64 32 > "${passfile}"; chmod 600 "${passfile}"; }
  k -n "${NS_DATA}" exec "${primary}" -c postgres -- pg_dump -Fc -d infisical \
    | gpg --batch --yes --quiet --symmetric --cipher-algo AES256 --passphrase-file "${passfile}" --output "${dump}"
  info "encrypted logical backup $(du -h "${dump}" | cut -f1) -> ${dump} (passphrase in ${passfile})"
  # The audit-log database is separate; back it up the same way. The drill below restores
  # and checks the main database only.
  audit_dump="${dump%.dump.gpg}-audit.dump.gpg"
  k -n "${NS_DATA}" exec "${primary}" -c postgres -- pg_dump -Fc -d infisical_audit \
    | gpg --batch --yes --quiet --symmetric --cipher-algo AES256 --passphrase-file "${passfile}" --output "${audit_dump}"
  info "encrypted audit-log backup $(du -h "${audit_dump}" | cut -f1) -> ${audit_dump}"

  ensure_test_namespace dr-restore restricted
  source "${STATE_DIR}/escrow/infisical-root-keys.env"
  DR_PW="$(rand_hex 16)"
  printf 'username=infisical\npassword=%s\n' "${DR_PW}" | secret_apply dr-restore dr-db-owner kubernetes.io/basic-auth
  {
    printf 'ENCRYPTION_KEY=%s\nAUTH_SECRET=%s\nSITE_URL=http://localhost:8080\nTELEMETRY_ENABLED=false\n' "${ENCRYPTION_KEY}" "${AUTH_SECRET}"
    printf 'DB_CONNECTION_URI=postgresql://infisical:%s@dr-db-rw.dr-restore.svc:5432/infisical\n' "${DR_PW}"
    printf 'REDIS_URL=redis://dr-redis.dr-restore.svc:6379\n'
    if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then printf 'LICENSE_KEY=%s\n' "${INFISICAL_LICENSE_KEY}"; fi
  } | secret_apply dr-restore dr-infisical-env
  k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: dr-db, namespace: dr-restore}
spec:
  instances: 1
  imageName: $(image_repo ghcr.io/cloudnative-pg/postgresql):${POSTGRES_IMAGE_TAG}
  storage: {size: 2Gi, storageClass: $(storage_class_flag)}
  bootstrap: {initdb: {database: infisical, owner: infisical, secret: {name: dr-db-owner}}}
---
apiVersion: v1
kind: Pod
metadata: {name: dr-redis, namespace: dr-restore, labels: {app: dr-redis}}
spec:
  securityContext: ${POD_SC}
  containers:
    - name: redis
      image: $(image_repo docker.io/valkey/valkey):8.1-alpine
      args: [valkey-server, --save, "", --appendonly, "no"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
---
apiVersion: v1
kind: Service
metadata: {name: dr-redis, namespace: dr-restore}
spec: {selector: {app: dr-redis}, ports: [{port: 6379}]}
EOF
  k -n dr-restore wait cluster.postgresql.cnpg.io/dr-db --for=condition=Ready --timeout=600s >/dev/null || warn "restore database not ready"
  k -n dr-restore wait pod/dr-redis --for=condition=Ready --timeout=120s >/dev/null || warn "restore Redis not ready"
  restore_ok=true
  # One pipeline, so with pipefail a gpg failure counts as much as a pg_restore failure.
  gpg --batch --quiet --decrypt --passphrase-file "${passfile}" "${dump}" 2>"${EVIDENCE_DIR}/dr-decrypt.txt" \
    | k -n dr-restore exec -i dr-db-1 -c postgres -- pg_restore --no-owner --no-privileges --role=infisical --exit-on-error -d infisical \
      2>"${EVIDENCE_DIR}/dr-restore.txt" || restore_ok=false
  img="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.spec.template.spec.containers[0].image}')"
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: dr-infisical, namespace: dr-restore, labels: {app: dr-infisical}}
spec:
  securityContext: {runAsNonRoot: true, runAsUser: 1001, fsGroup: 1001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: infisical
      image: ${img}
      envFrom: [{secretRef: {name: dr-infisical-env}}]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      readinessProbe: {httpGet: {path: /api/status, port: 8080}, periodSeconds: 5}
EOF
  if [[ "${restore_ok}" != true ]]; then
    record DR-01 FAIL "decryption or pg_restore failed (see dr-decrypt.txt and dr-restore.txt)"
  elif k -n dr-restore wait pod/dr-infisical --for=condition=Ready --timeout=420s >/dev/null 2>&1; then
    pf="$(port_forward dr-restore pod/dr-infisical 18090:8080)"; sleep 4
    # Compare every payments secret (both folders) and the identity list, not one value.
    dr_get() { curl_token "$(state_get ADMIN_TOKEN)" -sf "http://127.0.0.1:18090$1"; }
    live_get() { api GET "$1"; }
    q="/api/v4/secrets?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/&recursive=true"
    norm='[.secrets[] | {k: .secretKey, p: .secretPath, v: .secretValue}] | sort_by(.p, .k)'
    restored="$(dr_get "${q}" | jq -c "${norm}" || echo restore-read-failed)"
    current="$(live_get "${q}" | jq -c "${norm}")"
    ids_restored="$(dr_get "/api/v2/organizations/$(state_get ORG_ID)/identity-memberships" | jq -c '[.identityMemberships[].identity.id] | sort' 2>/dev/null || echo none)"
    ids_current="$(live_get "/api/v2/organizations/$(state_get ORG_ID)/identity-memberships" | jq -c '[.identityMemberships[].identity.id] | sort' 2>/dev/null || echo none)"
    kill "${pf}" 2>/dev/null || true
    n="$(jq length <<<"${current}" 2>/dev/null || echo 0)"
    if [[ "${restored}" == "${current}" && "${n}" -gt 0 && "${ids_restored}" == "${ids_current}" && "${ids_current}" == \[\"* ]]; then
      record DR-01 PASS "restored database decrypts with the escrowed ENCRYPTION_KEY; all ${n} payments secrets and the identity list match" "backup ${dump##*/}"
    else
      record DR-01 FAIL "restored instance does not match the live one" "secrets match: $([[ "${restored}" == "${current}" ]] && echo yes || echo no); identities match: $([[ "${ids_restored}" == "${ids_current}" ]] && echo yes || echo no)"
    fi
  else
    record DR-01 FAIL "restored Infisical did not become ready"
    k -n dr-restore logs dr-infisical --tail=20 2>&1 | sed 's/^/    /'
  fi
  k delete namespace dr-restore --wait=false >/dev/null
fi

# ===========================================================================
if want AUD; then
  step "AUD: audit trail"
  audit_enabled="$(api GET "/api/v1/organizations/$(state_get ORG_ID)/plan?refreshCache=true" | jq -r '.plan.auditLogs')"
  if [[ "${audit_enabled}" != "true" ]]; then
    record AUD-01 SKIP "the current plan does not store audit logs (needs an enterprise license)"
  else
    wait_healthy
    # Read one secret as the payments machine identity, then look for that exact event.
    marker="$(date -u +%Y-%m-%dT%H:%M:%S)"
    jwt="$(k -n "${NS_APPS}" create token payments-app --audience infisical --duration=10m)"
    tok="$(jq -cn --arg i "${PAYMENTS_ID}" --arg j "${jwt}" '{identityId:$i, jwt:$j}' \
      | curl -sf -X POST "${API_URL}/api/v1/auth/kubernetes-auth/login" -H 'Content-Type: application/json' --data-binary @- | jq -r .accessToken)"
    if ! curl_token "${tok:-none}" -sf -o /dev/null "${API_URL}/api/v4/secrets/API_KEY?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/"; then
      record AUD-01 FAIL "the payments identity could not read API_KEY, so there is no event to look for"
    else
    sql="select \"eventType\", actor, \"actorMetadata\"->>'identityId', \"createdAt\" from audit_logs
         where \"eventType\" = 'get-secret' and actor = 'identity' and \"actorMetadata\"->>'identityId' = '${PAYMENTS_ID}'
           and \"createdAt\" >= '${marker}' order by \"createdAt\" desc limit 5"
    audit_psql() {
      if default_profile; then
        # The password is the first line on stdin, ahead of the SQL, not an exec argument.
        # shellcheck disable=SC2016
        { state_get DB_PASSWORD; cat; } | k -n "${NS_INFISICAL}" exec -i postgresql-0 -- \
          sh -c 'read -r PGPASSWORD; export PGPASSWORD; exec psql -U infisical -d infisicalDB -At -F "$1" -f -' sh $'\t'
      else
        k -n "${NS_DATA}" exec -i "$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')" -c postgres -- psql -d infisical_audit -At -F $'\t' -f -
      fi
    }
    found=""
    for _ in $(seq 1 20); do
      found="$(audit_psql <<<"${sql}" 2>"${EVIDENCE_DIR}/audit-query-error.txt" || true)"
      [[ -n "${found}" ]] && break; sleep 3
    done
    echo "${found}" > "${EVIDENCE_DIR}/audit-identity-read.tsv"
    [[ -n "${found}" ]] && record AUD-01 PASS "a secret read by the payments machine identity is in the audit log, attributed to that identity" "$(head -1 <<<"${found}" | cut -f1,3)" \
      || record AUD-01 FAIL "no get-secret event for identity ${PAYMENTS_ID} after ${marker}"
    fi
  fi
  if [[ -z "${INFISICAL_LICENSE_KEY:-}" ]]; then
    record AUD-02 SKIP "audit log streaming to a SIEM needs an enterprise license"
  else
    # A new collector for every run, so its log holds only events from this run.
    k -n "${NS_INFISICAL}" delete pod audit-sink --ignore-not-found --wait=true >/dev/null
    k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: audit-sink, namespace: ${NS_INFISICAL}, labels: {app: audit-sink}}
spec:
  securityContext: ${POD_SC}
  containers:
    - name: sink
      image: $(image_repo docker.io/library/python):3.13-alpine
      securityContext: ${CTR_SC}
      command: [python, -u, -c]
      args:
        - |
          from http.server import BaseHTTPRequestHandler, HTTPServer
          class H(BaseHTTPRequestHandler):
              def do_POST(self):
                  n = int(self.headers.get("Content-Length", 0)); print(self.rfile.read(n).decode(), flush=True)
                  self.send_response(200); self.end_headers()
              def log_message(self, *a): pass
          HTTPServer(("", 8080), H).serve_forever()
---
apiVersion: v1
kind: Service
metadata: {name: audit-sink, namespace: ${NS_INFISICAL}}
spec: {selector: {app: audit-sink}, ports: [{port: 8080}]}
EOF
    k -n "${NS_INFISICAL}" wait pod/audit-sink --for=condition=Ready --timeout=120s >/dev/null || warn "audit sink not ready"
    if [[ -z "$(state_get AUDIT_STREAM)" ]]; then
      api POST /api/v1/audit-log-streams/custom "$(jq -cn --arg u "http://audit-sink.${NS_INFISICAL}.svc.cluster.local:8080/" '{credentials:{url:$u, headers:[{key:"X-Source",value:"infisical-vks"}]}}')" >/dev/null \
        && state_set AUDIT_STREAM created || record AUD-02 FAIL "could not create the audit log stream"
    fi
    # Create a secret whose name exists only in this run, and look for that name: no other
    # event can match it.
    stream_key="AUDIT_STREAM_CHECK_$(rand_hex 6 | tr 'a-f' 'A-F')"
    api POST "/api/v4/secrets/${stream_key}" "$(jq -cn --arg p "${PAYMENTS_PROJECT}" '{projectId:$p, environment:"prod", secretPath:"/", secretValue:"audit-stream-check"}')" >/dev/null || true
    if wait_until 60 sh -c "kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_INFISICAL} logs audit-sink | grep -q '${stream_key}'"; then
      k -n "${NS_INFISICAL}" logs audit-sink | tail -3 > "${EVIDENCE_DIR}/audit-stream-sample.json"
      record AUD-02 PASS "audit events stream to an HTTP collector (stands in for Splunk, Datadog, Cribl)"
    else
      record AUD-02 FAIL "the audit event for ${stream_key} did not reach the collector"
    fi
    api DELETE "/api/v4/secrets/${stream_key}" "$(jq -cn --arg p "${PAYMENTS_PROJECT}" '{projectId:$p, environment:"prod", secretPath:"/"}')" >/dev/null || true
  fi
fi

# ===========================================================================
if want PSA; then
  step "PSA: Pod Security posture"
  # Every namespace the kit uses, with the level the guide documents for it. kube-system
  # (CSI driver and provider) and the cert-manager add-on namespace are platform-managed
  # and listed for the record only.
  PSA_VERSION="v$(k version -o json | jq -r '.serverVersion.minor' | tr -dc '0-9' | sed 's/^/1./')"
  CM_NS="$(k get deploy -A -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
  expected=("${NS_INFISICAL}=restricted" "${NS_OPERATOR}=restricted" "${NS_APPS}=restricted"
            "${NS_APPS_B}=restricted" "infisical-pki-issuer=restricted" "infisical-injector=$(state_get INJECTOR_PSA_LEVEL)")
  [[ "${INGRESS_MODE}" == gateway ]] && expected+=("${NS_GATEWAY}=restricted")
  [[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]] && expected+=("envoy-gateway-system=restricted")
  # cert-manager the kit installed is held to restricted; the VKS add-on is platform-managed.
  [[ "$(state_get INSTALLED_CERT_MANAGER)" == true ]] && expected+=("${CM_NS:-cert-manager}=restricted")
  default_profile || expected+=("${NS_DATA}=restricted" "cnpg-system=restricted")
  # The Infisical Gateway token reviewer, installed by configure.sh with a license.
  k get namespace infisical-k8s-gateway >/dev/null 2>&1 && expected+=("infisical-k8s-gateway=restricted")
  {
    printf 'NAMESPACE\tENFORCE\tEXPECTED\tPODS\tPODS_VIOLATING_EXPECTED\n'
    for pair in "${expected[@]}" "kube-system=platform" $([[ "$(state_get INSTALLED_CERT_MANAGER)" == true ]] || echo "${CM_NS:-cert-manager}=platform"); do
      ns="${pair%%=*}"; want_level="${pair#*=}"
      k get namespace "${ns}" >/dev/null 2>&1 || continue
      level="$(k get namespace "${ns}" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
      pods="$(k -n "${ns}" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')"
      violating="-"
      if [[ "${want_level}" != platform ]]; then
        # A server-side dry run lists running pods that would violate the expected level.
        # Admission skips the check when the policy is unchanged, so the dry run also pins
        # the policy version, which differs from the namespace's (unset = latest).
        if dry="$(k label --dry-run=server --overwrite namespace "${ns}" "pod-security.kubernetes.io/enforce=${want_level}" \
                  "pod-security.kubernetes.io/enforce-version=${PSA_VERSION}" 2>&1)"; then
          violating="$(grep -ci 'violate' <<<"${dry}" || true)"
        else
          violating="error"
        fi
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "${ns}" "${level:-unset}" "${want_level}" "${pods}" "${violating}"
    done
  } | column -t -s $'\t' | tee "${EVIDENCE_DIR}/psa-posture.txt" | sed 's/^/    /'
  problems="$(awk 'NR>1 && $3!="platform" && ($2!=$3 || $5!="0") {print $1"="$2" (expected "$3", "$5" violating)"}' "${EVIDENCE_DIR}/psa-posture.txt" | tr '\n' ' ')"
  missing=""
  for pair in "${expected[@]}"; do grep -q "^${pair%%=*} " "${EVIDENCE_DIR}/psa-posture.txt" || missing+="${pair%%=*} "; done
  if [[ -z "${problems}${missing}" ]]; then
    record PSA-01 PASS "every namespace enforces its documented Pod Security level, and no running pod violates it" "$(awk 'NR>1 && $3!="platform" {printf "%s=%s ", $1, $2}' "${EVIDENCE_DIR}/psa-posture.txt")"
  else
    record PSA-01 FAIL "Pod Security posture differs from the guide" "${problems}${missing:+missing: ${missing}}"
  fi
fi

step "Results: ${EVIDENCE_DIR}/results.tsv"
