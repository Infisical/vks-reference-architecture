#!/usr/bin/env bash
# Installs Infisical with the infisical-standalone Helm chart and bootstraps it.
# Both profiles: the infisical-secrets Secret, INFISICAL_REPLICAS pods spread across nodes,
# a PodDisruptionBudget, startup and liveness probes, and HTTPS through the cluster's
# ingress (Contour on VKS) or a Gateway, with the certificate from platform.sh. The chart's
# bundled ingress-nginx is disabled.
# default profile: the chart's bundled PostgreSQL and Redis.
# production profile: PostgreSQL over TLS (primary, read replicas, audit-log database)
# and Redis through Sentinel, from platform.sh.
# Then bootstraps the instance over the API and escrows the root encryption key.
source "$(dirname "$0")/lib/common.sh"
require kubectl helm jq openssl curl
bind_state_to_cluster

RELEASE=infisical
DB_HOST_RW="infisical-db-rw.${NS_DATA}.svc.cluster.local"
DB_HOST_RO="infisical-db-ro.${NS_DATA}.svc.cluster.local"

# Check the license before generating anything, so a failed first run leaves no key
# in the wrong format behind.
if [[ "${INFISICAL_FIPS}" == "true" && -z "${INFISICAL_LICENSE_KEY:-}" ]]; then
  die "the FIPS image refuses to start without a license that includes FIPS. Export INFISICAL_LICENSE_KEY or set INFISICAL_FIPS=false"
fi
TLS_NAMESPACE="$(state_get TLS_NAMESPACE)"
[[ -n "${TLS_NAMESPACE}" ]] && k -n "${TLS_NAMESPACE}" get secret infisical-tls >/dev/null 2>&1 \
  || die "certificate infisical-tls not found. Run platform.sh first"

step "Root secrets"
# Infisical's docs generate the key with `openssl rand -base64 32` for every image (FIPS
# mode requires it). The key cannot change once data is encrypted with it.
# Never generate a new key for an installation that already has one: that would replace
# infisical-secrets and leave the existing data unreadable.
# --ignore-not-found prints nothing only when the Secret is absent; any other error stops
# the script, so an API failure is never taken for "no installation".
if [[ -z "$(state_get ENCRYPTION_KEY)" ]]; then
  existing_secret="$(k -n "${NS_INFISICAL}" get secret infisical-secrets --ignore-not-found -o name)"
fi
if [[ -z "$(state_get ENCRYPTION_KEY)" && -n "${existing_secret:-}" ]]; then
  die "Secret infisical-secrets already exists, but ${STATE_DIR} has no ENCRYPTION_KEY. Restore the state directory of the run that installed it (or the escrowed key) before running install.sh"
fi
ENCRYPTION_KEY="$(state_get_or_create ENCRYPTION_KEY 'rand_b64 32')"
# New keys are 256-bit base64 (44 characters). Earlier versions of this kit generated a
# 32-character hex key for the standard image; keep accepting it, because the key cannot
# change once data is encrypted with it. The FIPS image needs the base64 form.
if [[ ${#ENCRYPTION_KEY} -ne 44 ]]; then
  [[ "${INFISICAL_FIPS}" != true && "${ENCRYPTION_KEY}" =~ ^[0-9a-f]{32}$ ]] \
    || die "stored ENCRYPTION_KEY is neither a 256-bit base64 key nor (standard image only) a 32-character hex key. Check ${STATE_DIR}/credentials.env"
fi
# Until the first admin exists, anyone who can reach the instance could claim it; the setup
# token closes that window (docs: Protect the initial admin setup).
SETUP_TOKEN="$(state_get_or_create INSTANCE_SETUP_TOKEN 'rand_hex 16')"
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

# Settings from Infisical's production-hardening guide. With a license, Kubernetes Auth
# reviews tokens through the Infisical Gateway, so the instance never connects to private
# addresses itself and ALLOW_INTERNAL_IP_CONNECTIONS stays off. Without one, the API
# reviewer mode has to reach kubernetes.default.svc, which needs it on.
secret_env() {
  printf 'ENCRYPTION_KEY=%s\nAUTH_SECRET=%s\nSITE_URL=https://%s\n' "${ENCRYPTION_KEY}" "${AUTH_SECRET}" "${INFISICAL_HOSTNAME}"
  printf 'HTTPS_ENABLED=true\nINSTANCE_SETUP_TOKEN=%s\n' "${SETUP_TOKEN}"
  printf 'CORS_ALLOWED_ORIGINS=["https://%s"]\n' "${INFISICAL_HOSTNAME}"
  printf 'JWT_AUTH_LIFETIME=15m\nJWT_REFRESH_LIFETIME=24h\nSAFE_REQUEST_FORCE_DIRECT_EGRESS=true\nTELEMETRY_ENABLED=false\n'
  if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
    printf 'ALLOW_INTERNAL_IP_CONNECTIONS=false\n'
  else
    printf 'ALLOW_INTERNAL_IP_CONNECTIONS=true\n'
  fi
  if ! default_profile; then
    local sentinels="" i
    for i in $(seq 0 $((REDIS_REPLICAS - 1))); do
      sentinels="${sentinels:+${sentinels},}redis-node-${i}.redis-headless.${NS_DATA}.svc.cluster.local:26379"
    done
    printf 'DB_CONNECTION_URI=postgresql://infisical:%s@%s:5432/infisical?sslmode=verify-full\n' "${DB_PASSWORD}" "${DB_HOST_RW}"
    printf 'DB_ROOT_CERT=%s\n' "${DB_CA_B64}"
    printf 'DB_READ_REPLICAS=%s\n' "$(jq -cn --arg uri "postgresql://infisical:${DB_PASSWORD}@${DB_HOST_RO}:5432/infisical?sslmode=verify-full" --arg ca "${DB_CA_B64}" '[{DB_CONNECTION_URI:$uri, DB_ROOT_CERT:$ca}]')"
    printf 'AUDIT_LOGS_DB_CONNECTION_URI=postgresql://infisical:%s@%s:5432/infisical_audit?sslmode=verify-full\n' "${DB_PASSWORD}" "${DB_HOST_RW}"
    printf 'AUDIT_LOGS_DB_ROOT_CERT=%s\n' "${DB_CA_B64}"
    printf 'REDIS_SENTINEL_HOSTS=%s\nREDIS_SENTINEL_MASTER_NAME=mymaster\n' "${sentinels}"
    printf 'REDIS_PASSWORD=%s\nREDIS_SENTINEL_PASSWORD=%s\n' "${REDIS_PASSWORD}" "${REDIS_PASSWORD}"
    if [[ "${REDIS_TLS}" == true ]]; then printf 'REDIS_SENTINEL_ENABLE_TLS=true\n'; fi
  fi
  if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
    printf 'LICENSE_KEY=%s\n' "${INFISICAL_LICENSE_KEY}"
    # Per-feature setting, as the docs recommend: only the audit-streaming test (AUD-02)
    # sends to an in-cluster collector.
    printf 'AUDIT_LOG_STREAM_ALLOW_INTERNAL_IP=true\n'
  fi
}
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then info "enterprise license key loaded from INFISICAL_LICENSE_KEY"
else warn "INFISICAL_LICENSE_KEY not set: enterprise-only tests are skipped, and Kubernetes Auth uses the API reviewer, which needs ALLOW_INTERNAL_IP_CONNECTIONS=true"; fi
secret_env | secret_apply "${NS_INFISICAL}" infisical-secrets
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
automountServiceAccountToken: false
EOF
# Infisical reads the Secret only at startup; a checksum on the pod template restarts the
# pods when its contents change (for example, a license added to an existing install).
SECRET_CHECKSUM="$(secret_env | openssl dgst -sha256 | awk '{print $NF}')"
info "Kubernetes Secret ${NS_INFISICAL}/infisical-secrets written"

step "Helm install infisical-standalone ${CHART_INFISICAL_VERSION}"
image="infisical/infisical"; [[ "${INFISICAL_FIPS}" == "true" ]] && image="infisical/infisical-fips"
SC="$(storage_class_flag)"
values="${STATE_DIR}/infisical-values.yaml"
# Values shared by both profiles. The chart's bundled ingress-nginx (controller v1.1.0)
# is disabled; install.sh publishes Infisical through the cluster's own proxy after
# bootstrap.
# nodeTaintsPolicy Honor keeps tainted control-plane nodes out of the skew count;
# matchLabelKeys spreads each rollout revision on its own so surge pods can schedule.
cat > "${values}" <<EOF
infisical:
  replicaCount: ${INFISICAL_REPLICAS}
  rolloutOnEveryRender: false
  image:
    repository: $(image_repo "${image}")
    tag: "${INFISICAL_IMAGE_TAG}"
  kubeSecretRef: infisical-secrets
  # Infisical reads its Secret only at startup; this checksum restarts the pods when the
  # Secret changes (for example, a license added to an existing install).
  podAnnotations: {infisical.com/secret-checksum: "${SECRET_CHECKSUM}"}
  # Docs (Kubernetes hardening): a dedicated service account that doesn't mount its
  # token, and a read-only root filesystem with a writable /tmp.
  serviceAccount: {create: false, name: infisical}
  containerSecurityContext:
    readOnlyRootFilesystem: true
    allowPrivilegeEscalation: false
    runAsNonRoot: true
    capabilities: {drop: [ALL]}
    seccompProfile: {type: RuntimeDefault}
  resources:
    requests: {cpu: 350m, memory: 768Mi}
    limits: {memory: 1500Mi}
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
    - name: tmp
      emptyDir: {}
  extraVolumeMounts:
    - name: lab-root-ca
      mountPath: /etc/infisical/ca
      readOnly: true
    - name: tmp
      mountPath: /tmp
ingress:
  enabled: false
  nginx: {enabled: false}
EOF
chmod 600 "${values}"
if default_profile; then
  # The chart's bundled PostgreSQL and Redis, with generated passwords in place of the
  # chart's samples and the configured StorageClass.
  cat >> "${values}" <<EOF
# The subcharts' own NetworkPolicies admit every source (allowExternal), and policies
# add up, so they are turned off: bundled-data-stores (platform.sh) admits only Infisical.
postgresql:
  image: {registry: "${MIRROR_REGISTRY:-mirror.gcr.io}"}
  auth: {password: "${DB_PASSWORD}"}
  primary:
    persistence: {enabled: true, storageClass: "${SC}"}
    networkPolicy: {enabled: false}
redis:
  image: {registry: "${MIRROR_REGISTRY:-mirror.gcr.io}"}
  auth: {password: "${REDIS_PASSWORD}"}
  master:
    persistence: {enabled: true, storageClass: "${SC}"}
  networkPolicy: {enabled: false}
EOF
else
  cat >> "${values}" <<EOF
postgresql: {enabled: false}
redis: {enabled: false}
EOF
fi
h repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/ >/dev/null 2>&1 || true
h repo update infisical-helm-charts >/dev/null || warn "helm repo update failed; using the cached index"
# The upgrade test (UPG-01) moves the running image past the chart's appVersion. When no
# tag is configured, keep the running one, so a re-run never downgrades a migrated database.
running_tag="$(k -n "${NS_INFISICAL}" get deploy infisical-infisical-standalone-infisical -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed 's/.*://' || true)"
if [[ -z "${INFISICAL_IMAGE_TAG}" && -n "${running_tag}" ]]; then
  sed -i.bak "s|^    tag: \"\"|    tag: \"${running_tag}\"|" "${values}" && rm -f "${values}.bak"
  info "keeping the running image tag ${running_tag}"
fi
h upgrade --install "${RELEASE}" infisical-helm-charts/infisical-standalone --version "${CHART_INFISICAL_VERSION}" \
  --namespace "${NS_INFISICAL}" -f "${values}" --timeout 10m >/dev/null
info "values saved to ${values}"
wait_infisical() {
  if ! k -n "${NS_INFISICAL}" rollout status deploy/infisical-infisical-standalone-infisical --timeout=900s; then
    k -n "${NS_INFISICAL}" logs -l component=infisical --tail=200 2>&1 | grep -E '"severity":"ERROR"' | jq -r '.err.message // .msg' 2>/dev/null | sort -u | head -5 | sed 's/^/    /'
    die "Infisical pods did not become ready"
  fi
}
# Let the first rollout finish before changing the Deployment again: a pod replaced while
# it runs the database migrations leaves the migration lock held, and every pod after it
# then fails with "Migration table is already locked".
wait_infisical
# The chart defines only a readiness probe, so a pod that hangs during startup is never
# restarted. Add a startup probe (up to 10 minutes), a liveness probe, and a preStop delay
# that keeps a terminating pod serving until it has left the Service endpoints. One patch,
# so one rolling update; reapplying the same patch changes nothing.
k -n "${NS_INFISICAL}" patch deploy infisical-infisical-standalone-infisical --type=json --patch-file "${REPO_ROOT}/manifests/infisical-probes-patch.yaml" >/dev/null
info "added startup and liveness probes and a preStop delay"
wait_infisical

step "PodDisruptionBudget"
k apply -f - >/dev/null <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
spec:
  maxUnavailable: 1
  selector: {matchLabels: {component: infisical}}
EOF
capture infisical-pods -- k -n "${NS_INFISICAL}" get pods -o wide -l component=infisical

step "Bootstrap"
api_connect
if [[ -z "$(state_get ADMIN_TOKEN)" ]]; then
  ADMIN_PASSWORD="$(state_get_or_create ADMIN_PASSWORD 'rand_b64 24')"
  # Bootstrap over the port-forward, so the password never crosses the network.
  export ADMIN_PASSWORD SETUP_TOKEN
  resp="$(jq -cn --arg e "${INFISICAL_ADMIN_EMAIL}" --arg o "${INFISICAL_ORG_NAME}" '{email:$e,password:env.ADMIN_PASSWORD,organization:$o,setupToken:env.SETUP_TOKEN}' \
    | curl -sf -X POST "${API_URL}/api/v1/admin/bootstrap" -H 'Content-Type: application/json' --data-binary @-)" \
    || die "bootstrap failed. If the instance was already set up, put ADMIN_TOKEN and ORG_ID in ${STATE_DIR}/credentials.env"
  state_set ADMIN_TOKEN "$(jq -r .identity.credentials.token <<<"${resp}")"
  state_set ORG_ID "$(jq -r .organization.id <<<"${resp}")"
  info "bootstrapped org ${INFISICAL_ORG_NAME}; admin login ${INFISICAL_ADMIN_EMAIL}, password in ${STATE_DIR}/credentials.env"
else
  api GET "/api/v2/organizations/$(state_get ORG_ID)/identity-memberships" >/dev/null 2>&1 \
    || die "the saved admin token does not work against this instance (it was reinstalled or its data was lost). Remove the old install, move ${STATE_DIR} aside, and install again"
  info "already bootstrapped"
fi
ORG_ID="$(state_get ORG_ID)"

# Publish Infisical only after the first administrator exists, so nobody else can
# bootstrap the instance through the proxy.
internal_host="${INFISICAL_INTERNAL_URL#https://}"; internal_host="${internal_host%%/*}"
SVC=infisical-infisical-standalone-infisical
if [[ "${INGRESS_MODE}" == ingress ]]; then
  step "Ingress"
  k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
spec:
  ingressClassName: ${INGRESS_CLASS}
  tls: [{hosts: ["${INFISICAL_HOSTNAME}", "${internal_host}"], secretName: infisical-tls}]
  rules:
    - host: ${INFISICAL_HOSTNAME}
      http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: ${SVC}, port: {number: 8080}}}}]}
    - host: ${internal_host}
      http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: ${SVC}, port: {number: 8080}}}}]}
EOF
else
  step "HTTPRoute"
  k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: infisical, namespace: ${NS_INFISICAL}}
spec:
  parentRefs: [{name: infisical, namespace: ${NS_GATEWAY}, sectionName: https}]
  hostnames: ["${INFISICAL_HOSTNAME}", "${internal_host}"]
  rules:
    - backendRefs: [{name: ${SVC}, port: 8080}]
EOF
fi
info "https://${INFISICAL_HOSTNAME} and ${INFISICAL_INTERNAL_URL} routed to Infisical"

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
workers="$(k get nodes -o json | jq '[.items[] | select(.spec.unschedulable != true and ([.spec.taints[]?.effect] | index("NoSchedule") | not))] | length')"
want=$(( INFISICAL_REPLICAS < workers ? INFISICAL_REPLICAS : workers ))
[[ "${nodes}" -ge "${want}" ]] && record SRV-03 PASS "replicas spread across ${nodes} nodes" "topology spread constraint, ${workers} schedulable workers" \
  || record SRV-03 FAIL "replicas on ${nodes} nodes, expected ${want}"
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
  plan="$(api GET "/api/v1/organizations/${ORG_ID}/plan?refreshCache=true")"
  jq '.plan | {tier, auditLogStreams, oidcSSO, samlSSO, hsm, rbac, secretApproval, pkiEst: .pkiEst}' <<<"${plan}" > "${EVIDENCE_DIR}/license-plan.json"
  [[ "$(jq -r .plan.auditLogStreams <<<"${plan}")" == "true" ]] && record SRV-04 PASS "enterprise license active" \
    || record SRV-04 FAIL "license key set but plan has no enterprise features"
fi

# Both profiles: HTTPS through the proxy, verified against the internal CA. The address
# comes from the Ingress or Gateway status, which the controller sets from its load
# balancer. Without one, the check port-forwards to the proxy's Service: INGRESS_SERVICE,
# GATEWAY_SERVICE, or the Service Envoy Gateway labels for the infisical Gateway.
if [[ "${INGRESS_MODE}" == ingress ]]; then
  addr_cmd="kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_INFISICAL} get ingress infisical -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}'"
else
  addr_cmd="kubectl ${KUBE_CONTEXT:+--context ${KUBE_CONTEXT}} -n ${NS_GATEWAY} get gateway infisical -o jsonpath='{.status.addresses[0].value}'"
fi
info "waiting up to 2 minutes for the proxy to get a load balancer address"
wait_until 120 sh -c "[ -n \"\$(${addr_cmd})\" ]" || true
gw_addr="$(sh -c "${addr_cmd}" 2>/dev/null || true)"
pf=""; target=""
if [[ -n "${gw_addr}" ]]; then
  target="${gw_addr}"; tport=443; via="through the load balancer address ${gw_addr}"
else
  if [[ "${INGRESS_MODE}" == ingress ]]; then
    gw_ns="${INGRESS_SERVICE%%/*}"; gw_svc="${INGRESS_SERVICE##*/}"
  elif [[ -n "${GATEWAY_SERVICE:-}" ]]; then
    gw_ns="${GATEWAY_SERVICE%%/*}"; gw_svc="${GATEWAY_SERVICE##*/}"
  else
    gw_ns="${GATEWAY_CONTROLLER_NAMESPACE}"
    gw_svc="$(k -n "${gw_ns}" get svc -l gateway.envoyproxy.io/owning-gateway-name=infisical -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  fi
  if [[ -n "${gw_svc}" ]] && k -n "${gw_ns}" get svc "${gw_svc}" >/dev/null 2>&1; then
    pf="$(port_forward "${gw_ns}" "svc/${gw_svc}" 18443:443)"; sleep 3
    target=127.0.0.1; tport=18443; via="through a port-forward to ${gw_ns}/${gw_svc} (no load balancer address)"
  fi
fi
if [[ -z "${target}" ]]; then
  record SRV-05 FAIL "the proxy has no address and its Service was not found; set INGRESS_SERVICE or GATEWAY_SERVICE=<namespace>/<name>"
else
  # --connect-to takes an IP address or a hostname (controllers may report either) and
  # keeps the Infisical hostname for TLS verification and the Host header.
  tls=(--cacert "${STATE_DIR}/lab-root-ca.pem" --connect-to "${INFISICAL_HOSTNAME}:443:${target}:${tport}")
  # The proxy needs a few seconds to program a new route.
  if wait_until 90 curl -sf "${tls[@]}" "https://${INFISICAL_HOSTNAME}/api/status" -o "${EVIDENCE_DIR}/status-via-gateway.json" \
     && curl -sf "${tls[@]}" "https://${INFISICAL_HOSTNAME}/" -o "${EVIDENCE_DIR}/ui-via-gateway.html" \
     && grep -qi '<html' "${EVIDENCE_DIR}/ui-via-gateway.html"; then
    record SRV-05 PASS "UI and API served over HTTPS through the ${INGRESS_MODE}, certificate verified against the internal CA" "${via}"
  else
    record SRV-05 FAIL "HTTPS through the ${INGRESS_MODE} failed" "${via}"
  fi
  [[ -n "${pf}" ]] && kill "${pf}" 2>/dev/null || true
  [[ -n "${gw_addr}" ]] && info "UI: https://${INFISICAL_HOSTNAME} (point DNS at ${gw_addr}; trust ${STATE_DIR}/lab-root-ca.pem)"
fi
step "Infisical ready"
