#!/usr/bin/env bash
# Enterprise operations tests. Each test records PASS/FAIL/SKIP to the evidence file.
#   ROT  secret rotation reaches workloads through the Operator, CSI, and Agent Injector
#   ISO  tenant isolation (identity scope) and network isolation (NetworkPolicy)
#   HA   availability while Infisical pods, the Postgres primary, the Redis master, and a node fail
#   UPG  rolling upgrade of Infisical with no failed reads
#   DR   backup, restore into a fresh database, and decrypt with the escrowed root key
#   AUD  audit events land in the separate audit database; optional SIEM stream
#   PSA  Pod Security posture of every namespace the kit uses
# Run all tests, or name groups: ./validate.sh ROT ISO
source "$(dirname "$0")/lib/common.sh"
require kubectl jq openssl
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
probe_start() {
  local name="$1"
  k -n "${NS_APPS}" delete pod "${name}" --ignore-not-found --wait=true >/dev/null
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: ${name}, namespace: ${NS_APPS}, labels: {app: read-probe}}
spec:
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
          url="${INTERNAL_URL}"
          login() {
            jwt=\$(cat /var/run/secrets/infisical/token)
            curl -s --max-time 5 -X POST "\$url/api/v1/auth/kubernetes-auth/login" -H 'Content-Type: application/json' \
              -d "{\"identityId\":\"${PAYMENTS_ID}\",\"jwt\":\"\$jwt\"}" | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p'
          }
          token=""
          while true; do
            [ -z "\$token" ] && token=\$(login)
            code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 -H "Authorization: Bearer \$token" \
              "\$url/api/v4/secrets/API_KEY?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/")
            [ "\$code" = 401 ] && token=""
            echo "\$(date +%s) \$code"
            sleep 0.5
          done
      volumeMounts: [{name: token, mountPath: /var/run/secrets/infisical, readOnly: true}]
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
  volumes:
    - name: token
      projected:
        sources: [{serviceAccountToken: {audience: infisical, expirationSeconds: 3600, path: token}}]
EOF
  k -n "${NS_APPS}" wait pod/"${name}" --for=condition=Ready --timeout=120s >/dev/null
  sleep 5
}
# Prints "<total> <failed> <longest-failure-seconds>" for the probe's log since it started.
probe_stop() {
  local name="$1"
  k -n "${NS_APPS}" logs "${name}" > "${EVIDENCE_DIR}/${name}.log"
  k -n "${NS_APPS}" delete pod "${name}" --wait=false >/dev/null
  awk 'NF==2 { total++; if ($2 != "200") { failed++; if (!start) start=$1; last=$1 } else if (start) { gap=last-start+1; if (gap>max) max=gap; start=0 } }
       END { if (start) { gap=last-start+1; if (gap>max) max=gap }; printf "%d %d %d\n", total, failed+0, max+0 }' "${EVIDENCE_DIR}/${name}.log"
}
# Records an HA test from probe output. Usage: ha_result ID "description" "<total> <failed> <gap>" MAX_GAP_SECONDS
ha_result() {
  local id="$1" desc="$2" total failed gap; read -r total failed gap <<<"$3"
  local detail="${total} reads, ${failed} failed, longest outage ${gap}s"
  if (( total > 0 && gap <= $4 )); then record "${id}" PASS "${desc}" "${detail}"; else record "${id}" FAIL "${desc}" "${detail}"; fi
}

# ===========================================================================
if want ROT; then
  step "ROT: rotation reaches workloads"
  new="rotated-$(rand_hex 8)"
  before_rs="$(k -n "${NS_APPS}" get deploy payments-api -o jsonpath='{.status.observedGeneration}')"
  set_secret /database DB_PASSWORD "${new}"
  info "DB_PASSWORD rotated in Infisical at $(date -u +%H:%M:%S)"

  op_secs="$(seconds_until_equal 180 "${new}" sh -c "kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_APPS} get secret payments-api-env -o jsonpath='{.data.DB_PASSWORD}' | base64 -d")"
  (( op_secs >= 0 )) && record ROT-01 PASS "Operator updated the Kubernetes Secret" "${op_secs}s" || record ROT-01 FAIL "Operator did not update the Secret within 180s"
  if wait_until 180 sh -c "[ \"\$(kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_APPS} get deploy payments-api -o jsonpath='{.status.observedGeneration}')\" != '${before_rs}' ]"; then
    k -n "${NS_APPS}" rollout status deploy/payments-api --timeout=120s >/dev/null
    pod="$(newest_pod "${NS_APPS}" app=payments-api)"
    [[ "$(k -n "${NS_APPS}" exec "${pod}" -- printenv DB_PASSWORD)" == "${new}" ]] \
      && record ROT-02 PASS "auto-reload rolled payments-api; new pods have the rotated value" \
      || record ROT-02 FAIL "payments-api rolled but env is stale"
  else
    record ROT-02 FAIL "payments-api did not roll after the Secret changed"
  fi

  csi_pod="$(newest_pod "${NS_APPS}" app=payments-worker)"
  if [[ -n "${csi_pod}" ]]; then
    csi_secs="$(seconds_until_equal 240 "${new}" sh -c "kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_APPS} exec ${csi_pod} -- cat /mnt/secrets/db-password")"
    (( csi_secs >= 0 )) && record ROT-03 PASS "CSI volume updated in place without a restart" "${csi_secs}s" || record ROT-03 FAIL "CSI file not updated within 240s"
  else
    record ROT-03 SKIP "payments-worker not running"
  fi

  # The checkout project is separate, so rotate its own DB_PASSWORD for the injector test.
  checkout_project="$(state_get PROJECT_CHECKOUT)"
  inj_new="rotated-$(rand_hex 8)"
  api PATCH /api/v4/secrets/DB_PASSWORD "$(jq -cn --arg p "${checkout_project}" --arg v "${inj_new}" '{projectId:$p, environment:"prod", secretPath:"/database", secretValue:$v}')" >/dev/null
  inj_pod="$(newest_pod "${NS_APPS_B}" app=checkout-web)"
  if [[ -n "${inj_pod}" ]]; then
    inj_secs="$(seconds_until_equal 240 "DB_PASSWORD=${inj_new}" sh -c "kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_APPS_B} exec ${inj_pod} -c app -- grep '^DB_PASSWORD=' /infisical/secrets")"
    (( inj_secs >= 0 )) && record ROT-04 PASS "Agent sidecar re-rendered the file without a restart" "${inj_secs}s" || record ROT-04 FAIL "agent file not updated within 240s"
  else
    record ROT-04 SKIP "checkout-web not running"
  fi
fi

# ===========================================================================
if want ISO; then
  step "ISO: tenant and network isolation"
  login_code() { # identityId namespace serviceaccount audience
    local jwt; jwt="$(k -n "$2" create token "$3" ${4:+--audience "$4"} --duration=10m)"
    curl -s -o /dev/null -w '%{http_code}' -X POST "${API_URL}/api/v1/auth/kubernetes-auth/login" \
      -H 'Content-Type: application/json' -d "$(jq -cn --arg i "$1" --arg j "${jwt}" '{identityId:$i, jwt:$j}')"
  }
  code="$(login_code "${PAYMENTS_ID}" "${NS_APPS_B}" checkout-app infisical)"
  [[ "${code}" == 401 || "${code}" == 403 ]] && record ISO-01 PASS "checkout's service account cannot log in as the payments identity" "HTTP ${code}" \
    || record ISO-01 FAIL "cross-tenant login returned HTTP ${code}"
  code="$(login_code "${PAYMENTS_ID}" "${NS_APPS}" payments-app "")"
  [[ "${code}" == 401 || "${code}" == 403 ]] && record ISO-02 PASS "payments token without the infisical audience is rejected" "HTTP ${code}" \
    || record ISO-02 FAIL "token with the wrong audience returned HTTP ${code}"

  jwt="$(k -n "${NS_APPS_B}" create token checkout-app --duration=10m)"
  tok="$(curl -s -X POST "${API_URL}/api/v1/auth/kubernetes-auth/login" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg i "${CHECKOUT_ID}" --arg j "${jwt}" '{identityId:$i, jwt:$j}')" | jq -r .accessToken)"
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${tok}" \
    "${API_URL}/api/v4/secrets/DB_PASSWORD?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/database")"
  [[ "${code}" == 403 || "${code}" == 404 ]] && record ISO-03 PASS "checkout identity cannot read payments secrets" "HTTP ${code}" \
    || record ISO-03 FAIL "checkout identity read payments secrets: HTTP ${code}"
  code="$(curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "Authorization: Bearer ${tok}" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg p "$(state_get PROJECT_CHECKOUT)" '{projectId:$p, environment:"prod", secretPath:"/", secretValue:"x"}')" "${API_URL}/api/v4/secrets/API_KEY")"
  [[ "${code}" == 403 ]] && record ISO-04 PASS "viewer role cannot modify its own project's secrets" "HTTP ${code}" \
    || record ISO-04 FAIL "viewer write returned HTTP ${code}"

  if default_profile; then
    record ISO-05 SKIP "the documented install creates no NetworkPolicies (the production profile covers this)"
    record ISO-06 SKIP "the documented install creates no NetworkPolicies (the production profile covers this)"
  else
  ensure_namespace untrusted restricted
  net_probe() { # namespace -> http code or 000
    k -n "$1" run "net-probe-$RANDOM" --rm -i --restart=Never --quiet --image="${CURL_IMAGE}" \
      --overrides="{\"spec\":{\"securityContext\":${POD_SC},\"containers\":[{\"name\":\"c\",\"image\":\"${CURL_IMAGE}\",\"args\":[\"-s\",\"-o\",\"/dev/null\",\"-w\",\"%{http_code}\",\"--max-time\",\"5\",\"${INTERNAL_URL}/api/status\"],\"securityContext\":${CTR_SC}}]}}" 2>/dev/null || true
  }
  code="$(net_probe untrusted)"
  [[ "${code}" != 200* ]] && record ISO-05 PASS "pods in an unlabeled namespace cannot reach the Infisical API" "got ${code:-timeout}" \
    || record ISO-05 FAIL "unlabeled namespace reached Infisical (NetworkPolicy not enforced?)"
  code="$(net_probe "${NS_APPS}")"
  [[ "${code}" == 200* ]] && record ISO-06 PASS "labeled tenant namespace reaches the Infisical API" || record ISO-06 FAIL "tenant namespace blocked: ${code}"
  k delete namespace untrusted --wait=false >/dev/null
  fi
fi

# ===========================================================================
if want HA; then
  wait_healthy
  step "HA-01: delete one Infisical pod"
  probe_start ha-01-probe
  k -n "${NS_INFISICAL}" delete pod "$(k -n "${NS_INFISICAL}" get pod -l component=infisical -o jsonpath='{.items[0].metadata.name}')" --wait=false >/dev/null
  sleep 45
  ha_result HA-01 "secret reads continue while an Infisical pod is deleted" "$(probe_stop ha-01-probe)" 2

  if default_profile; then
    for t in HA-02 HA-03 HA-04; do
      record "${t}" SKIP "the documented install runs single-instance bundled Postgres and Redis; the docs recommend external HA stores for production (production profile)"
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
  ha_result HA-02 "reads recover after Postgres failover (${old_primary} -> ${new_primary})" "$(probe_stop ha-02-probe)" 60
  set_secret / FEATURE_FLAGS "{\"failoverTest\":\"$(date +%s)\"}" && record HA-02b PASS "writes succeed on the new Postgres primary" || record HA-02b FAIL "write failed after failover"

  wait_healthy
  step "HA-03: delete the Redis master"
  redis_pw="$(state_get REDIS_PASSWORD)"
  master_pod=""
  for p in $(k -n "${NS_DATA}" get pods -l app.kubernetes.io/instance=redis -o jsonpath='{.items[*].metadata.name}'); do
    if k -n "${NS_DATA}" exec "${p}" -c redis -- env REDISCLI_AUTH="${redis_pw}" redis-cli info replication 2>/dev/null | grep -q '^role:master'; then
      master_pod="${p}"; break
    fi
  done
  [[ -n "${master_pod}" ]] || die "could not find the Redis master"
  probe_start ha-03-probe
  k -n "${NS_DATA}" delete pod "${master_pod}" --wait=false >/dev/null
  sleep 60
  new_master=""
  for p in $(k -n "${NS_DATA}" get pods -l app.kubernetes.io/instance=redis -o jsonpath='{.items[*].metadata.name}'); do
    k -n "${NS_DATA}" exec "${p}" -c redis -- env REDISCLI_AUTH="${redis_pw}" redis-cli info replication 2>/dev/null | grep -q '^role:master' && new_master="${p}"
  done
  info "Redis master after failover: ${new_master:-unknown}"
  ha_result HA-03 "reads continue through Redis Sentinel failover (master ${master_pod})" "$(probe_stop ha-03-probe)" 30
  set_secret / FEATURE_FLAGS "{\"redisFailover\":\"$(date +%s)\"}" && record HA-03b PASS "writes succeed after Redis failover" || record HA-03b FAIL "write failed after Redis failover"

  wait_healthy
  step "HA-04: drain a worker node"
  primary_node="$(k -n "${NS_DATA}" get pod "$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')" -o jsonpath='{.spec.nodeName}')"
  node="$(k -n "${NS_INFISICAL}" get pod -l component=infisical -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | grep -v -x "${primary_node}" | head -1)"
  k get pods -A -o wide --field-selector "spec.nodeName=${node}" --no-headers | awk '{print $1"/"$2}' > "${EVIDENCE_DIR}/ha-04-pods-on-node.txt"
  probe_start ha-04-probe
  k drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=180s >/dev/null 2>"${EVIDENCE_DIR}/ha-04-drain.txt" || warn "drain did not finish in 180s (see ha-04-drain.txt)"
  sleep 20
  ha_result HA-04 "reads continue while node ${node} is drained (PodDisruptionBudgets respected)" "$(probe_stop ha-04-probe)" 5
  k uncordon "${node}" >/dev/null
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
  k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=600s >/dev/null || warn "upgrade rollout did not finish"
  sleep 10
  after="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.spec.template.spec.containers[0].image}')"
  ha_result UPG-01 "zero-downtime rolling upgrade ${before##*:} -> ${after##*:}" "$(probe_stop upg-01-probe)" 2
fi

# ===========================================================================
if want DR && default_profile; then
  record DR-01 SKIP "restore drill uses CloudNativePG; run it with the production profile"
elif want DR; then
  step "DR-01: back up, restore into a fresh cluster, decrypt with the escrowed key"
  primary="$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')"
  dump="${STATE_DIR}/backup-$(date -u +%Y%m%dT%H%M%SZ).dump"
  k -n "${NS_DATA}" exec "${primary}" -c postgres -- pg_dump -Fc -d infisical > "${dump}"
  info "logical backup $(du -h "${dump}" | cut -f1) -> ${dump}"
  expected="$(api GET "/api/v4/secrets/API_KEY?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/" | jq -r .secret.secretValue)"

  ensure_namespace dr-restore restricted
  source "${STATE_DIR}/escrow/infisical-root-keys.env"
  DR_PW="$(rand_hex 16)"
  k -n dr-restore create secret generic dr-db-owner --type=kubernetes.io/basic-auth --from-literal=username=infisical --from-literal=password="${DR_PW}" --dry-run=client -o yaml | k apply -f - >/dev/null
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
  k -n dr-restore exec -i dr-db-1 -c postgres -- pg_restore --no-owner --role=infisical -d infisical < "${dump}" 2>"${EVIDENCE_DIR}/dr-restore.txt" || true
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
      env:
        - {name: ENCRYPTION_KEY, value: "${ENCRYPTION_KEY}"}
        - {name: AUTH_SECRET, value: "${AUTH_SECRET}"}
        - {name: SITE_URL, value: "http://localhost:8080"}
        - {name: DB_CONNECTION_URI, value: "postgresql://infisical:${DR_PW}@dr-db-rw.dr-restore.svc:5432/infisical"}
        - {name: REDIS_URL, value: "redis://dr-redis.dr-restore.svc:6379"}
        - {name: TELEMETRY_ENABLED, value: "false"}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      readinessProbe: {httpGet: {path: /api/status, port: 8080}, periodSeconds: 5}
EOF
  if k -n dr-restore wait pod/dr-infisical --for=condition=Ready --timeout=420s >/dev/null 2>&1; then
    k -n dr-restore port-forward pod/dr-infisical 18090:8080 >/dev/null 2>&1 & pf=$!; sleep 4
    restored="$(curl -s -H "Authorization: Bearer $(state_get ADMIN_TOKEN)" \
      "http://127.0.0.1:18090/api/v4/secrets/API_KEY?projectId=${PAYMENTS_PROJECT}&environment=prod&secretPath=/" | jq -r '.secret.secretValue // empty')"
    kill "${pf}" 2>/dev/null || true
    [[ -n "${restored}" && "${restored}" == "${expected}" ]] \
      && record DR-01 PASS "restored database decrypts with the escrowed ENCRYPTION_KEY; secret values match" "backup ${dump##*/}" \
      || record DR-01 FAIL "restored instance did not return the expected secret"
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
    if default_profile; then
      k -n "${NS_INFISICAL}" exec postgresql-0 -- env PGPASSWORD="$(state_get DB_PASSWORD)" psql -U infisical -d infisicalDB -At -F $'\t' -c \
        "select \"eventType\", count(*) from audit_logs group by 1 order by 2 desc limit 15" > "${EVIDENCE_DIR}/audit-summary.tsv" 2>&1 || true
      if grep -q -i 'secret' "${EVIDENCE_DIR}/audit-summary.tsv"; then
        record AUD-01 PASS "secret reads by machine identities are recorded in the audit log" "$(wc -l < "${EVIDENCE_DIR}/audit-summary.tsv" | tr -d ' ') event types"
      else
        record AUD-01 FAIL "no secret events in audit_logs" "$(head -3 "${EVIDENCE_DIR}/audit-summary.tsv" | tr '\n' ' ')"
      fi
    else
    primary="$(k -n "${NS_DATA}" get cluster.postgresql.cnpg.io infisical-db -o jsonpath='{.status.currentPrimary}')"
    k -n "${NS_DATA}" exec "${primary}" -c postgres -- psql -d infisical_audit -At -F $'\t' -c \
      "select \"eventType\", count(*) from audit_logs group by 1 order by 2 desc limit 15" > "${EVIDENCE_DIR}/audit-summary.tsv" 2>&1 || true
    main_rows="$(k -n "${NS_DATA}" exec "${primary}" -c postgres -- psql -d infisical -At -c 'select count(*) from audit_logs' 2>/dev/null || echo "?")"
    if grep -q -i 'secret' "${EVIDENCE_DIR}/audit-summary.tsv"; then
      record AUD-01 PASS "secret events land in the separate audit database" "$(wc -l < "${EVIDENCE_DIR}/audit-summary.tsv" | tr -d ' ') event types; main database audit rows: ${main_rows}"
    else
      record AUD-01 FAIL "no secret events in infisical_audit.audit_logs" "$(head -3 "${EVIDENCE_DIR}/audit-summary.tsv" | tr '\n' ' ')"
    fi
    fi
  fi
  if [[ -z "${INFISICAL_LICENSE_KEY:-}" ]]; then
    record AUD-02 SKIP "audit log streaming to a SIEM needs an enterprise license"
  else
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
    api POST /api/v1/audit-log-streams/custom "$(jq -cn --arg u "http://audit-sink.${NS_INFISICAL}.svc.cluster.local:8080/" '{credentials:{url:$u, headers:[{key:"X-Source",value:"infisical-vks"}]}}')" >/dev/null \
      || record AUD-02 FAIL "could not create the audit log stream"
    set_secret / FEATURE_FLAGS "{\"auditStream\":\"$(date +%s)\"}"
    if wait_until 60 sh -c "kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_INFISICAL} logs audit-sink | grep -q -i secret"; then
      k -n "${NS_INFISICAL}" logs audit-sink | tail -3 > "${EVIDENCE_DIR}/audit-stream-sample.json"
      record AUD-02 PASS "audit events stream to an HTTP collector (stands in for Splunk, Datadog, Cribl)"
    else
      record AUD-02 FAIL "no audit events reached the collector"
    fi
  fi
fi

# ===========================================================================
if want PSA; then
  step "PSA: Pod Security posture"
  {
    printf 'NAMESPACE\tENFORCE\tPODS\n'
    for ns in "${NS_INFISICAL}" "${NS_DATA}" "${NS_GATEWAY}" "${NS_OPERATOR}" "${NS_APPS}" "${NS_APPS_B}" cnpg-system cert-manager envoy-gateway-system infisical-injector infisical-pki-issuer kube-system; do
      k get namespace "${ns}" >/dev/null 2>&1 || continue
      level="$(k get namespace "${ns}" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
      printf '%s\t%s\t%s\n' "${ns}" "${level:-unset}" "$(k -n "${ns}" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    done
  } | column -t -s $'\t' | tee "${EVIDENCE_DIR}/psa-posture.txt" | sed 's/^/    /'
  # Each namespace must enforce the level the guide documents for it. kube-system (CSI
  # driver and provider) and cert-manager (VKS add-on) are managed by the platform.
  # Option A runs the infisical namespace at baseline for the bundled ingress-nginx.
  server_level="restricted"; default_profile && server_level="baseline"
  mismatched="$(awk -v srv="${NS_INFISICAL}" -v srvlvl="${server_level}" '
    NR==1 || $1=="kube-system" || $1=="cert-manager" {next}
    {want = ($1==srv) ? srvlvl : ($1=="infisical-injector" ? "baseline" : "restricted")}
    $2!=want {print $1"="$2" (expected "want")"}' "${EVIDENCE_DIR}/psa-posture.txt" | tr '\n' ' ')"
  [[ -z "${mismatched}" ]] && record PSA-01 PASS "every namespace enforces its documented Pod Security level" "${NS_INFISICAL}=${server_level}, infisical-injector=baseline, others restricted" \
    || record PSA-01 FAIL "namespaces not at their documented level: ${mismatched}"
fi

step "Results: ${EVIDENCE_DIR}/results.tsv"
