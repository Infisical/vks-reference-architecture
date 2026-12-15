#!/usr/bin/env bash
# Configures Infisical the way an enterprise platform team would, entirely over the API:
#   - two tenant projects (payments, checkout) with prod secrets
#   - one machine identity per team, using Kubernetes Auth: workloads present an
#     audience-bound service account token, which Infisical checks with a TokenReview
#   - per-team service accounts and RBAC in the team namespaces
#   - a private PKI: root CA, intermediate CA, policy, profile, and an application
#     that cert-manager can request certificates from
# Every created ID is saved to the state file, so the script is safe to re-run.
source "$(dirname "$0")/lib/common.sh"
require kubectl jq curl
bind_state_to_cluster
api_connect
ORG_ID="$(state_get ORG_ID)"; [[ -n "${ORG_ID}" ]] || die "ORG_ID missing. Run install.sh first"

# Runs the API call only when KEY is not yet in state; saves the jq-extracted id.
# Usage: once KEY JQ_PATH METHOD PATH BODY
once() {
  local key="$1" path="$2"; shift 2
  local existing; existing="$(state_get "${key}")"
  if [[ -n "${existing}" ]]; then echo "${existing}"; return; fi
  local id; id="$(api "$@" | jq -r "${path}")" || die "could not create ${key}"
  [[ -n "${id}" && "${id}" != null ]] || die "could not create ${key}"
  state_set "${key}" "${id}"; echo "${id}"
}

K8S_HOST="https://kubernetes.default.svc.cluster.local"
K8S_CA="$(k -n default get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}')"

# ---------------------------------------------------------------------------
step "Tenant projects and secrets"
seed_project() {
  local team="$1" key="PROJECT_${2}"
  local pid; pid="$(once "${key}" .project.id POST /api/v1/projects \
    "$(jq -cn --arg n "${team}" '{projectName:$n, slug:$n, type:"secret-manager"}')")"
  if [[ -n "$(state_get "SEEDED_${2}")" ]]; then info "project ${team} (${pid}) already seeded" >&2; echo "${pid}"; return; fi
  # Each step is recorded, so a re-run after a partial failure resumes where it stopped.
  if [[ -z "$(state_get "SEEDED_${2}_FOLDER")" ]]; then
    api POST /api/v2/folders "$(jq -cn --arg p "${pid}" '{projectId:$p, environment:"prod", name:"database"}')" >/dev/null || return 1
    state_set "SEEDED_${2}_FOLDER" "done"
  fi
  local name value path
  while IFS='|' read -r path name value; do
    [[ -n "$(state_get "SEEDED_${2}_${name}")" ]] && continue
    api POST "/api/v4/secrets/${name}" "$(jq -cn --arg p "${pid}" --arg v "${value}" --arg sp "${path}" \
      '{projectId:$p, environment:"prod", secretPath:$sp, secretValue:$v}')" >/dev/null || return 1
    state_set "SEEDED_${2}_${name}" "done"
  done <<EOF
/|API_KEY|${team}-api-$(rand_hex 8)
/|FEATURE_FLAGS|{"newCheckout":true}
/database|DB_USER|${team}_app
/database|DB_PASSWORD|$(rand_hex 16)
EOF
  state_set "SEEDED_${2}" "done"
  info "project ${team} (${pid}): 4 secrets in prod" >&2
  echo "${pid}"
}
PAYMENTS_PROJECT="$(seed_project payments PAYMENTS | tail -1)" || die "seeding the payments project failed"
CHECKOUT_PROJECT="$(seed_project checkout CHECKOUT | tail -1)" || die "seeding the checkout project failed"

# ---------------------------------------------------------------------------
step "Workload service accounts and token reviewer"
for pair in "${NS_APPS}:payments-app" "${NS_APPS_B}:checkout-app" "${NS_APPS}:payments-cert-issuer"; do
  ns="${pair%%:*}"; sa="${pair##*:}"
  k -n "${ns}" create serviceaccount "${sa}" --dry-run=client -o yaml | k apply -f - >/dev/null
  info "${ns}/${sa} (no cluster-level permissions)"
done
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
  # Infisical's Kubernetes Auth docs, "Gateway as Reviewer": an Infisical Gateway in the
  # cluster reviews workload tokens with its own service account (system:auth-delegator).
  # The instance never calls the Kubernetes API itself, so ALLOW_INTERNAL_IP_CONNECTIONS stays
  # off, and no long-lived reviewer token exists. The Gateway is an Enterprise feature.
  REVIEW_MODE=gateway
  GW_NS=infisical-k8s-gateway
  GW_NAME=vks-token-reviewer
  ensure_namespace "${GW_NS}" restricted
  GATEWAY_ID="$(state_get INFISICAL_GATEWAY_ID)"
  if [[ -z "${GATEWAY_ID}" ]]; then
    # With read replicas (production profile), Infisical can create the Gateway and then
    # fail its own read-back ("Auth method missing after create") because the replica
    # has not caught up. The Gateway exists then, so look it up by name.
    GATEWAY_ID="$(api POST /api/v3/gateways "$(jq -cn --arg n "${GW_NAME}" '{name:$n, authMethod:{method:"token"}}')" 2>/dev/null \
      | jq -r '.id // empty' || true)"
    if [[ -z "${GATEWAY_ID}" ]]; then
      sleep 3
      GATEWAY_ID="$(api GET /api/v2/gateways | jq -r --arg n "${GW_NAME}" '.[] | select(.name == $n) | .id' | head -1)"
    fi
    [[ -n "${GATEWAY_ID}" ]] || die "could not create the Infisical Gateway ${GW_NAME}"
    state_set INFISICAL_GATEWAY_ID "${GATEWAY_ID}"
  fi
  # Direct-listen gateways report directHeartbeat; relay gateways report heartbeat. A
  # heartbeat means the Gateway has enrolled.
  gw_ok() { [[ -n "$(api GET "/api/v3/gateways/${GATEWAY_ID}" | jq -r '.directHeartbeat // .heartbeat // empty')" ]]; }
  # Issue a new one-time enrollment token (valid 1 hour) whenever the Gateway has not
  # enrolled, including after an earlier run installed it and its token expired. Once
  # enrolled, the Gateway keeps its own credentials on its volume.
  reenroll=""
  if ! gw_ok; then
    api POST "/api/v3/gateways/${GATEWAY_ID}/token-auth/generate-enrollment-token" '{}' | jq -r '"enrollment-token=" + .token' \
      | secret_apply "${GW_NS}" gateway-enrollment-token
    h status infisical-gateway -n "${GW_NS}" >/dev/null 2>&1 && reenroll=true
  fi
  h upgrade --install infisical-gateway infisical-helm-charts/infisical-gateway --version "${CHART_INFISICAL_GATEWAY_VERSION}" \
    --namespace "${GW_NS}" \
    --set image.repository="$(image_repo docker.io/infisical/cli)" --set image.tag="${INFISICAL_CLI_TAG}" \
    --set gateway.name="${GW_NAME}" --set gateway.domain="${INFISICAL_INTERNAL_URL}" \
    --set gateway.enrollment.method=token --set gateway.enrollment.token.existingSecretRef=gateway-enrollment-token \
    --set gateway.listenAddress="infisical-gateway.${GW_NS}.svc.cluster.local:8443" \
    --set persistence.enabled=true --set persistence.storageClass="$(storage_class_flag)" --set persistence.size=1Gi \
    --set 'extraEnv[0].name=SSL_CERT_FILE' --set 'extraEnv[0].value=/etc/infisical/ca/ca.crt' \
    --set 'extraVolumes[0].name=lab-root-ca' --set 'extraVolumes[0].configMap.name=lab-root-ca' \
    --set 'extraVolumeMounts[0].name=lab-root-ca' --set 'extraVolumeMounts[0].mountPath=/etc/infisical/ca' --set 'extraVolumeMounts[0].readOnly=true' \
    --set podSecurityContext.seccompProfile.type=RuntimeDefault \
    --set securityContext.allowPrivilegeEscalation=false --set 'securityContext.capabilities.drop={ALL}' \
    --set securityContext.seccompProfile.type=RuntimeDefault \
    --wait --timeout 5m >/dev/null
  # An existing Gateway pod read the old token at start; restart it to read the new one.
  if [[ -n "${reenroll}" ]]; then
    k -n "${GW_NS}" delete pod -l app.kubernetes.io/instance=infisical-gateway --wait=true >/dev/null 2>&1 || true
  fi
  wait_until 120 gw_ok || warn "the Infisical Gateway has not reported a heartbeat yet"
  info "Infisical Gateway ${GW_NAME} (${GATEWAY_ID}) reviews Kubernetes tokens; ALLOW_INTERNAL_IP_CONNECTIONS is off"
else
  # Without a license, Kubernetes Auth uses the API reviewer: one reviewer account calls
  # TokenReview for every identity, and the instance needs ALLOW_INTERNAL_IP_CONNECTIONS.
  REVIEW_MODE=api
# One reviewer account calls TokenReview for every identity. Workload tokens can then be
# audience-bound to Infisical, which they cannot be when each workload reviews its own token.
k -n "${NS_INFISICAL}" create serviceaccount infisical-token-reviewer --dry-run=client -o yaml | k apply -f - >/dev/null
k create clusterrolebinding infisical-token-reviewer --clusterrole=system:auth-delegator \
  --serviceaccount="${NS_INFISICAL}:infisical-token-reviewer" --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: infisical-token-reviewer
  namespace: ${NS_INFISICAL}
  annotations: {kubernetes.io/service-account.name: infisical-token-reviewer}
type: kubernetes.io/service-account-token
EOF
reviewer_token() { k -n "${NS_INFISICAL}" get secret infisical-token-reviewer -o jsonpath='{.data.token}'; }
has_reviewer_token() { [[ -n "$(reviewer_token)" ]]; }
wait_until 30 has_reviewer_token || die "reviewer token was not issued"
REVIEWER_JWT="$(reviewer_token | base64 -d)"; export REVIEWER_JWT
info "token reviewer ${NS_INFISICAL}/infisical-token-reviewer bound to system:auth-delegator"
fi

# ---------------------------------------------------------------------------
step "Machine identities with Kubernetes Auth"
# The audience binds tokens to Infisical. Workloads that present their default
# service account token (the Agent Injector) use an empty audience instead.
make_identity() {
  local key="$1" name="$2" ns="$3" sa="$4" project="$5" role="$6" audience="$7"
  local iid; iid="$(once "IDENTITY_${key}" .identity.id POST /api/v1/identities \
    "$(jq -cn --arg n "${name}" --arg o "${ORG_ID}" '{name:$n, organizationId:$o, role:"no-access"}')")"
  local current; current="$(state_get "K8SAUTH_${key}")"
  if [[ "${current}" != "${REVIEW_MODE};aud=${audience}" ]]; then
    local method=POST; [[ -n "${current}" ]] && method=PATCH
    local body
    if [[ "${REVIEW_MODE}" == gateway ]]; then
      body="$(jq -cn --arg gw "${GATEWAY_ID}" --arg ns "${ns}" --arg sa "${sa}" --arg aud "${audience}" \
        '{tokenReviewMode:"gateway", gatewayId:$gw, allowedNamespaces:$ns, allowedNames:$sa, allowedAudience:$aud,
          accessTokenTTL:3600, accessTokenMaxTTL:86400}')"
      # Moving an existing identity off the API reviewer also removes its stored reviewer token.
      [[ "${method}" == PATCH ]] && body="$(jq -c '. + {tokenReviewerJwt: null}' <<<"${body}")"
    else
      body="$(jq -cn --arg host "${K8S_HOST}" --arg ca "${K8S_CA}" --arg ns "${ns}" --arg sa "${sa}" --arg aud "${audience}" \
        '{kubernetesHost:$host, caCert:$ca, verifyTlsCertificate:true, tokenReviewMode:"api", tokenReviewerJwt:env.REVIEWER_JWT,
          allowedNamespaces:$ns, allowedNames:$sa, allowedAudience:$aud,
          accessTokenTTL:3600, accessTokenMaxTTL:86400}')"
    fi
    api "${method}" "/api/v1/auth/kubernetes-auth/identities/${iid}" "${body}" >/dev/null
    state_set "K8SAUTH_${key}" "${REVIEW_MODE};aud=${audience}"
  fi
  if [[ -n "${project}" && -z "$(state_get "MEMBERSHIP_${key}")" ]]; then
    api POST "/api/v1/projects/${project}/memberships/identities/${iid}" \
      "$(jq -cn --arg r "${role}" '{roles:[{role:$r, isTemporary:false}]}')" >/dev/null
    state_set "MEMBERSHIP_${key}" "${role}"
  fi
  info "${name}: ${ns}/${sa} -> ${role:-no project}, audience '${audience}' (${iid})"
  printf 'identityId=%s\n' "${iid}" | secret_apply "${ns}" "infisical-identity-${sa}"
}
make_identity PAYMENTS "payments-workloads" "${NS_APPS}" payments-app "${PAYMENTS_PROJECT}" viewer infisical
make_identity CHECKOUT "checkout-workloads" "${NS_APPS_B}" checkout-app "${CHECKOUT_PROJECT}" viewer ""
make_identity PKI "payments-cert-issuer" "${NS_APPS}" payments-cert-issuer "" "" infisical

# ---------------------------------------------------------------------------
step "Private PKI"
PKI_PROJECT="$(once PROJECT_PKI .project.id POST /api/v1/projects '{"projectName":"platform-pki","slug":"platform-pki","type":"cert-manager"}')"
not_after() { date -u -v+"$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "+${1/y/ years}" +%Y-%m-%dT%H:%M:%SZ; }
ROOT_CA="$(once PKI_ROOT_CA .id POST /api/v1/cert-manager/ca/internal "$(jq -cn --arg p "${PKI_PROJECT}" --arg na "$(not_after 10y)" \
  '{projectId:$p, name:"vks-lab-root", status:"active", configuration:{type:"root", keyAlgorithm:"EC_secp384r1", commonName:"VKS Lab Infisical Root CA", organization:"VKS Validation", notAfter:$na, maxPathLength:-1}}')")"
# Two-tier hierarchy with a license; the free plan allows one CA, so it issues from the root.
if [[ -n "${INFISICAL_LICENSE_KEY:-}" ]]; then
  ISSUING_CA="$(once PKI_INT_CA .id POST /api/v1/cert-manager/ca/internal "$(jq -cn --arg p "${PKI_PROJECT}" \
    '{projectId:$p, name:"vks-lab-workloads", status:"active", configuration:{type:"intermediate", keyAlgorithm:"EC_prime256v1", commonName:"VKS Lab Workload Issuing CA", organization:"VKS Validation"}}')")"
  if [[ -z "$(state_get PKI_INT_SIGNED)" ]]; then
    # The intermediate cannot start before the root. Take the root's start time from its
    # certificate, so a client clock behind the server's does not matter.
    nb="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    root_nb="$(api GET "/api/v1/cert-manager/ca/internal/${ROOT_CA}/certificate" | jq -r .certificate \
      | openssl x509 -noout -startdate 2>/dev/null | cut -d= -f2 | tr -s ' ' \
      | jq -Rr 'strptime("%b %d %H:%M:%S %Y GMT") | mktime | todate' 2>/dev/null || true)"
    if [[ -z "${root_nb}" ]]; then sleep 5; nb="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    elif [[ "${root_nb}" > "${nb}" ]]; then nb="${root_nb}"; fi
    api POST "/api/v1/cert-manager/ca/internal/${ISSUING_CA}/certificate" "$(jq -cn --arg parent "${ROOT_CA}" \
      --arg nb "${nb}" --arg na "$(not_after 5y)" \
      '{parentCaId:$parent, notBefore:$nb, notAfter:$na, maxPathLength:0}')" | jq -r .certificateChain > "${STATE_DIR}/infisical-pki-chain.pem"
    state_set PKI_INT_SIGNED "done"
  fi
else
  warn "no license: issuing directly from the root CA (free plan allows one CA)"
  ISSUING_CA="${ROOT_CA}"
fi
info "root CA ${ROOT_CA}, issuing CA ${ISSUING_CA}"
POLICY="$(once PKI_POLICY .certificatePolicy.id POST "/api/v1/cert-manager/certificate-policies?projectId=${PKI_PROJECT}" \
  '{"name":"internal-tls","description":"Service TLS for in-cluster workloads","extendedKeyUsages":{"allowed":["server_auth","client_auth"]},"validity":{"max":"90d"}}')"
PROFILE="$(once PKI_PROFILE .certificateProfile.id POST "/api/v1/cert-manager/certificate-profiles?projectId=${PKI_PROJECT}" "$(jq -cn --arg pol "${POLICY}" --arg ca "${ISSUING_CA}" \
  '{certificatePolicyId:$pol, slug:"internal-tls", caId:$ca, issuerType:"ca", description:"30-day service certificates", defaults:{ttlDays:30}}')")"
if [[ -z "$(state_get PKI_ACTIVE)" ]]; then
  api POST /api/v1/cert-manager/instance/active-project "$(jq -cn --arg p "${PKI_PROJECT}" '{projectId:$p}')" >/dev/null
  state_set PKI_ACTIVE "done"
fi
APP="$(once PKI_APP .application.id POST "/api/v1/cert-manager/applications?projectId=${PKI_PROJECT}" "$(jq -cn --arg pr "${PROFILE}" '{name:"payments-services", description:"Payments team services", profileIds:[$pr]}')")"
if [[ -z "$(state_get PKI_ENROLLMENT_API)" ]]; then
  api PUT "/api/v1/cert-manager/applications/${APP}/profiles/${PROFILE}/enrollment/api" '{"autoRenew":false}' >/dev/null
  state_set PKI_ENROLLMENT_API "done"
fi
if [[ -z "$(state_get PKI_ENROLLMENT_MEMBER)" ]]; then
  api POST "/api/v1/cert-manager/access/identities/$(state_get IDENTITY_PKI)" '{"roles":[{"role":"member","isTemporary":false}]}' >/dev/null
  state_set PKI_ENROLLMENT_MEMBER "done"
fi
if [[ -z "$(state_get PKI_ENROLLMENT_OPERATOR)" ]]; then
  api POST "/api/v1/cert-manager/applications/${APP}/identities/$(state_get IDENTITY_PKI)" '{"role":"operator"}' >/dev/null
  state_set PKI_ENROLLMENT_OPERATOR "done"
fi
info "application payments-services issues from profile internal-tls via cert-manager"

step "Configuration done"
