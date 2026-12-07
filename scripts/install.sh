#!/usr/bin/env bash
# default profile: installs Infisical the way the self-hosting Helm docs describe: the
# infisical-secrets Secret (ENCRYPTION_KEY, AUTH_SECRET, SITE_URL), then the
# infisical-standalone chart with its bundled Postgres, Redis, and ingress-nginx.
# Changes VKS forces on the documented steps are recorded as VKS deltas.
# production profile: installs Infisical in HA mode on the platform from platform.sh:
#   - FIPS image, INFISICAL_REPLICAS pods spread across zones and nodes, PodDisruptionBudget
#   - PostgreSQL over TLS (primary for writes, read replica pool, separate audit-log database)
#   - Redis through Sentinel
#   - HTTPS through the Gateway, with the lab CA
# Then bootstraps the instance over the API and escrows the root encryption key.
source "$(dirname "$0")/lib/common.sh"
require kubectl helm jq openssl curl

RELEASE=infisical
DB_HOST_RW="infisical-db-rw.${NS_DATA}.svc.cluster.local"
DB_HOST_RO="infisical-db-ro.${NS_DATA}.svc.cluster.local"

step "Root secrets"
# FIPS mode requires a 256-bit base64 key; the standard image uses a 128-bit hex key.
if [[ "${INFISICAL_FIPS}" == "true" ]]; then
  ENCRYPTION_KEY="$(state_get_or_create ENCRYPTION_KEY 'rand_b64 32')"
else
  ENCRYPTION_KEY="$(state_get_or_create ENCRYPTION_KEY 'rand_hex 16')"
fi
AUTH_SECRET="$(state_get_or_create AUTH_SECRET 'rand_b64 32')"
if default_profile; then
  DB_PASSWORD="$(state_get_or_create DB_PASSWORD 'rand_hex 24')"
  REDIS_PASSWORD="$(state_get_or_create REDIS_PASSWORD 'rand_hex 24')"
else
  DB_PASSWORD="$(state_get DB_PASSWORD)"; [[ -n "${DB_PASSWORD}" ]] || die "DB_PASSWORD missing from state. Run platform.sh first"
  REDIS_PASSWORD="$(state_get REDIS_PASSWORD)"
  DB_CA_B64="$(k -n "${NS_DATA}" get secret infisical-db-ca -o jsonpath='{.data.ca\.crt}')"
fi

escrow="${STATE_DIR}/escrow"; mkdir -p "${escrow}"; chmod 700 "${escrow}"
printf 'ENCRYPTION_KEY=%s\nAUTH_SECRET=%s\n' "${ENCRYPTION_KEY}" "${AUTH_SECRET}" > "${escrow}/infisical-root-keys.env"
chmod 600 "${escrow}/infisical-root-keys.env"
info "root keys escrowed to ${escrow}/infisical-root-keys.env (without ENCRYPTION_KEY a database backup cannot be decrypted)"

if default_profile; then
  # The documented Secret: the chart wires DB_CONNECTION_URI and REDIS_URL to its bundled services.
  # The two *_INTERNAL_IP flags only let the test suite's in-cluster audit collector work.
  secret_args=(
    --from-literal=ENCRYPTION_KEY="${ENCRYPTION_KEY}"
    --from-literal=AUTH_SECRET="${AUTH_SECRET}"
    --from-literal=SITE_URL="http://${INFISICAL_HOSTNAME}"
    --from-literal=AUDIT_LOG_STREAM_ALLOW_INTERNAL_IP=true
    --from-literal=ALLOW_INTERNAL_IP_CONNECTIONS=true
  )
else
sentinels=""
for i in $(seq 0 $((REDIS_REPLICAS - 1))); do
  sentinels="${sentinels:+${sentinels},}redis-node-${i}.redis-headless.${NS_DATA}.svc.cluster.local:26379"
done
replicas_json="$(jq -cn --arg uri "postgresql://infisical:${DB_PASSWORD}@${DB_HOST_RO}:5432/infisical?sslmode=verify-full" --arg ca "${DB_CA_B64}" \
  '[{DB_CONNECTION_URI:$uri, DB_ROOT_CERT:$ca}]')"

secret_args=(
  --from-literal=ENCRYPTION_KEY="${ENCRYPTION_KEY}"
  --from-literal=AUTH_SECRET="${AUTH_SECRET}"
  --from-literal=SITE_URL="https://${INFISICAL_HOSTNAME}"
  --from-literal=DB_CONNECTION_URI="postgresql://infisical:${DB_PASSWORD}@${DB_HOST_RW}:5432/infisical?sslmode=verify-full"
  --from-literal=DB_ROOT_CERT="${DB_CA_B64}"
  --from-literal=DB_READ_REPLICAS="${replicas_json}"
  --from-literal=AUDIT_LOGS_DB_CONNECTION_URI="postgresql://infisical:${DB_PASSWORD}@${DB_HOST_RW}:5432/infisical_audit?sslmode=verify-full"
  --from-literal=AUDIT_LOGS_DB_ROOT_CERT="${DB_CA_B64}"
  --from-literal=REDIS_SENTINEL_HOSTS="${sentinels}"
  --from-literal=REDIS_SENTINEL_MASTER_NAME=mymaster
  --from-literal=REDIS_PASSWORD="${REDIS_PASSWORD}"
  --from-literal=REDIS_SENTINEL_PASSWORD="${REDIS_PASSWORD}"
  --from-literal=TELEMETRY_ENABLED=false
  --from-literal=AUDIT_LOG_STREAM_ALLOW_INTERNAL_IP=true
  --from-literal=ALLOW_INTERNAL_IP_CONNECTIONS=true
)
fi
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
  secret_args+=(--from-literal=LICENSE_KEY="${INFISICAL_LICENSE_KEY}")
  info "enterprise license key loaded from INFISICAL_LICENSE_KEY"
else
  [[ "${INFISICAL_FIPS}" == "true" ]] && die "the FIPS image refuses to start without a license that includes FIPS. Export INFISICAL_LICENSE_KEY or set INFISICAL_FIPS=false"
  warn "INFISICAL_LICENSE_KEY not set: enterprise-only tests will be skipped"
fi
k -n "${NS_INFISICAL}" create secret generic infisical-secrets "${secret_args[@]}" --dry-run=client -o yaml | k apply -f - >/dev/null
info "Kubernetes Secret ${NS_INFISICAL}/infisical-secrets written"

step "Helm install infisical-standalone ${CHART_INFISICAL_VERSION}"
image="infisical/infisical"; [[ "${INFISICAL_FIPS}" == "true" ]] && image="infisical/infisical-fips"
values="${STATE_DIR}/infisical-values.yaml"
if default_profile; then
# The documented values: image, ingress hostname, and the bundled data stores.
# The chart's sample Postgres and Redis passwords are replaced with generated ones.
cat > "${values}" <<EOF
infisical:
  replicaCount: ${INFISICAL_REPLICAS}
  image:
    repository: $(image_repo "${image}")
    tag: "${INFISICAL_IMAGE_TAG}"
  kubeSecretRef: infisical-secrets
ingress:
  enabled: true
  hostName: ${INFISICAL_HOSTNAME}
postgresql:
  auth: {password: "${DB_PASSWORD}"}
  primary:
    persistence: {enabled: ${BUNDLED_PERSISTENCE}}
redis:
  auth: {password: "${REDIS_PASSWORD}"}
  master:
    persistence: {enabled: ${BUNDLED_PERSISTENCE}}
EOF
[[ "${BUNDLED_PERSISTENCE}" == "true" ]] || warn "bundled PostgreSQL and Redis run without persistent volumes (BUNDLED_PERSISTENCE=false)"
else
cat > "${values}" <<EOF
infisical:
  replicaCount: ${INFISICAL_REPLICAS}
  rolloutOnEveryRender: false
  image:
    repository: $(image_repo "${image}")
    tag: "${INFISICAL_IMAGE_TAG}"
  kubeSecretRef: infisical-secrets
  resources:
    requests: {cpu: 350m, memory: 768Mi}
    limits: {memory: 1500Mi}
  # nodeTaintsPolicy Honor keeps tainted control-plane nodes out of the skew count;
  # matchLabelKeys spreads each rollout revision on its own so surge pods can schedule.
  topologySpreadConstraints:
    - maxSkew: 1
      topologyKey: topology.kubernetes.io/zone
      whenUnsatisfiable: ScheduleAnyway
      nodeTaintsPolicy: Honor
      matchLabelKeys: [pod-template-hash]
      labelSelector: {matchLabels: {component: infisical}}
    - maxSkew: 1
      topologyKey: kubernetes.io/hostname
      whenUnsatisfiable: DoNotSchedule
      nodeTaintsPolicy: Honor
      matchLabelKeys: [pod-template-hash]
      labelSelector: {matchLabels: {component: infisical}}
  extraEnv:
    - name: NODE_EXTRA_CA_CERTS
      value: /etc/infisical/ca/ca.crt
  extraVolumes:
    - name: lab-root-ca
      configMap: {name: lab-root-ca}
  extraVolumeMounts:
    - name: lab-root-ca
      mountPath: /etc/infisical/ca
      readOnly: true
ingress:
  enabled: false
  nginx: {enabled: false}
postgresql: {enabled: false}
redis: {enabled: false}
EOF
fi
h repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/ >/dev/null 2>&1 || true
h repo update infisical-helm-charts >/dev/null || warn "helm repo update failed; using the cached index"
helm_install() {
  h upgrade --install "${RELEASE}" infisical-helm-charts/infisical-standalone --version "${CHART_INFISICAL_VERSION}" \
    --namespace "${NS_INFISICAL}" -f "${values}" --timeout "$1" >/dev/null
}
if default_profile; then
  # The documented install runs ingress-nginx's admission Job as a pre-install hook.
  # When Pod Security rejects it, Helm waits for the hook until it times out.
  if ! helm_install 4m 2>"${EVIDENCE_DIR}/helm-install-first-attempt.txt"; then
    relax_if_rejected "${NS_INFISICAL}" DLT-01
    h uninstall "${RELEASE}" -n "${NS_INFISICAL}" --wait >/dev/null 2>&1 || true
    helm_install 10m
  fi
  sleep 20
  relax_if_rejected "${NS_INFISICAL}" DLT-01
else
  helm_install 10m
fi
info "values saved to ${values}"
# The chart defines only a readiness probe, so a pod that hangs during startup is never
# restarted. Add a startup probe (up to 10 minutes) and a liveness probe.
k -n "${NS_INFISICAL}" patch deploy infisical-infisical-standalone-infisical --type=json -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/startupProbe","value":{"httpGet":{"path":"/api/status","port":8080},"periodSeconds":10,"failureThreshold":60,"timeoutSeconds":5}},
  {"op":"add","path":"/spec/template/spec/containers/0/livenessProbe","value":{"httpGet":{"path":"/api/status","port":8080},"periodSeconds":20,"failureThreshold":6,"timeoutSeconds":5}}
]' >/dev/null
info "added startup and liveness probes"
default_profile && delta DLT-02 "added a startup probe and a liveness probe to the Infisical Deployment" \
  "the chart has only a readiness probe, so a pod that hangs at startup is never restarted"
if ! k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=900s; then
  k -n "${NS_INFISICAL}" logs -l component=infisical --tail=200 2>&1 | grep -E '"severity":"ERROR"' | jq -r '.err.message // .msg' 2>/dev/null | sort -u | head -5 | sed 's/^/    /'
  die "Infisical pods did not become ready"
fi

if ! default_profile; then
step "PodDisruptionBudget and HTTPRoute"
k apply -f - >/dev/null <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
spec:
  maxUnavailable: 1
  selector: {matchLabels: {component: infisical}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
spec:
  parentRefs: [{name: infisical, namespace: ${NS_GATEWAY}, sectionName: https}]
  hostnames: ["${INFISICAL_HOSTNAME}"]
  rules:
    - backendRefs: [{name: infisical-infisical-standalone-infisical, port: 8080}]
EOF
fi
capture infisical-pods -- k -n "${NS_INFISICAL}" get pods -o wide -l component=infisical

step "Bootstrap"
api_connect
if [[ -z "$(state_get ADMIN_TOKEN)" ]]; then
  ADMIN_PASSWORD="$(state_get_or_create ADMIN_PASSWORD 'rand_b64 24')"
  body="$(jq -cn --arg e "${INFISICAL_ADMIN_EMAIL}" --arg p "${ADMIN_PASSWORD}" --arg o "${INFISICAL_ORG_NAME}" '{email:$e,password:$p,organization:$o}')"
  resp="$(curl -sf -X POST "${API_URL}/api/v1/admin/bootstrap" -H 'Content-Type: application/json' -d "${body}")" \
    || die "bootstrap failed. If the instance was already set up, put ADMIN_TOKEN and ORG_ID in ${STATE_DIR}/credentials.env"
  state_set ADMIN_TOKEN "$(jq -r .identity.credentials.token <<<"${resp}")"
  state_set ORG_ID "$(jq -r .organization.id <<<"${resp}")"
  info "bootstrapped org ${INFISICAL_ORG_NAME}; admin login ${INFISICAL_ADMIN_EMAIL}, password in ${STATE_DIR}/credentials.env"
else
  info "already bootstrapped"
fi
ORG_ID="$(state_get ORG_ID)"

step "Verify"
cfg="$(api GET /api/v1/admin/config)"
jq '.config | {initialized, fipsEnabled, allowSignUp, isClickhouseAuditLogEnabled}' <<<"${cfg}" | tee "${EVIDENCE_DIR}/admin-config.json" | sed 's/^/    /'
if [[ "${INFISICAL_FIPS}" == "true" ]]; then
  [[ "$(jq -r .config.fipsEnabled <<<"${cfg}")" == "true" ]] && record SRV-01 PASS "FIPS mode reported enabled by the server" \
    || record SRV-01 FAIL "FIPS image deployed but server reports fipsEnabled=false"
fi
ready="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.status.readyReplicas}')"
[[ "${ready}" == "${INFISICAL_REPLICAS}" ]] && record SRV-02 PASS "${ready}/${INFISICAL_REPLICAS} Infisical replicas ready" \
  || record SRV-02 FAIL "only ${ready:-0}/${INFISICAL_REPLICAS} replicas ready"
nodes="$(k -n "${NS_INFISICAL}" get pods -l component=infisical -o jsonpath='{.items[*].spec.nodeName}' | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')"
[[ "${nodes}" -ge 2 ]] && record SRV-03 PASS "replicas spread across ${nodes} nodes" || record SRV-03 FAIL "all replicas on one node"
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
  plan="$(api GET "/api/v1/organizations/${ORG_ID}/plan?refreshCache=true")"
  jq '.plan | {tier, auditLogStreams, oidcSSO, samlSSO, hsm, rbac, secretApproval, pkiEst: .pkiEst}' <<<"${plan}" > "${EVIDENCE_DIR}/license-plan.json"
  [[ "$(jq -r .plan.auditLogStreams <<<"${plan}")" == "true" ]] && record SRV-04 PASS "enterprise license active" \
    || record SRV-04 FAIL "license key set but plan has no enterprise features"
fi

# default profile: through the bundled ingress-nginx, by hostname.
if default_profile; then
  ing_svc="$(k -n "${NS_INFISICAL}" get svc -l app.kubernetes.io/component=controller,app.kubernetes.io/name=ingress-nginx -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${ing_svc}" ]]; then
    lb_ip="$(k -n "${NS_INFISICAL}" get svc "${ing_svc}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
    if [[ -n "${lb_ip}" ]]; then target="${lb_ip}:80"
    else k -n "${NS_INFISICAL}" port-forward "svc/${ing_svc}" 18081:80 >/dev/null 2>&1 & pf=$!; sleep 3; target="127.0.0.1:18081"; fi
    if curl -sf -H "Host: ${INFISICAL_HOSTNAME}" "http://${target}/api/status" -o "${EVIDENCE_DIR}/status-via-ingress.json"; then
      record SRV-05 PASS "UI and API reachable through the bundled ingress-nginx at ${INFISICAL_HOSTNAME}" "${lb_ip:+via LoadBalancer ${lb_ip}}${lb_ip:-via port-forward; LoadBalancer address pending}"
    else
      record SRV-05 FAIL "ingress-nginx did not route ${INFISICAL_HOSTNAME} to Infisical"
    fi
    [[ -n "${pf:-}" ]] && kill "${pf}" 2>/dev/null || true
    [[ -n "${lb_ip}" ]] && info "UI: http://${INFISICAL_HOSTNAME} (point DNS or /etc/hosts at ${lb_ip})"
  else
    record SRV-05 FAIL "bundled ingress-nginx controller service not found"
  fi
fi

# production profile: through the Gateway, with TLS verified against the lab CA.
gw_svc="$(k -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=infisical -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -n "${gw_svc}" ]]; then
  lb_ip="$(k -n envoy-gateway-system get svc "${gw_svc}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  if [[ -n "${lb_ip}" ]]; then target_ip="${lb_ip}"; port=443
  else
    k -n envoy-gateway-system port-forward "svc/${gw_svc}" 18443:443 >/dev/null 2>&1 & pf=$!; sleep 3; target_ip=127.0.0.1; port=18443
  fi
  if curl -sf --cacert "${STATE_DIR}/lab-root-ca.pem" --resolve "${INFISICAL_HOSTNAME}:${port}:${target_ip}" \
       "https://${INFISICAL_HOSTNAME}:${port}/api/status" -o "${EVIDENCE_DIR}/status-via-gateway.json"; then
    record SRV-05 PASS "HTTPS through the Gateway with a certificate from the internal CA"
  else
    record SRV-05 FAIL "Gateway HTTPS check failed"
  fi
  [[ -n "${pf:-}" ]] && kill "${pf}" 2>/dev/null || true
  [[ -n "${lb_ip}" ]] && info "UI: https://${INFISICAL_HOSTNAME} (point DNS or /etc/hosts at ${lb_ip})"
fi
step "Infisical ready"
