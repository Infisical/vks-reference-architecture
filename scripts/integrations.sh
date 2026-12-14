#!/usr/bin/env bash
# Installs the four ways workloads consume Infisical on VKS and proves each one works:
#   1. Secrets Operator  -> payments-api reads synced Kubernetes Secrets (team-payments)
#   2. Agent Injector    -> checkout-web gets a rendered file from a sidecar, no Secret object (team-checkout)
#   3. CSI provider      -> payments-worker mounts secrets as files, no Secret object (team-payments)
#   4. PKI Issuer        -> cert-manager issues payments-api TLS from Infisical's private CA
# All workloads authenticate with Kubernetes Auth and run under the "restricted" Pod Security profile.
source "$(dirname "$0")/lib/common.sh"
require kubectl helm jq openssl
bind_state_to_cluster
api_connect

PAYMENTS_ID="$(k -n "${NS_APPS}" get secret infisical-identity-payments-app -o jsonpath='{.data.identityId}' | base64 -d)"
CHECKOUT_ID="$(k -n "${NS_APPS_B}" get secret infisical-identity-checkout-app -o jsonpath='{.data.identityId}' | base64 -d)"
PAYMENTS_PROJECT="$(state_get PROJECT_PAYMENTS)"
BUSYBOX="$(image_repo docker.io/library/busybox):1.37"

# Restricted-profile security context shared by the demo workloads.
POD_SC='{runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}'
CTR_SC='{allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}'

# Reads a secret's current value from Infisical as the admin, for comparison.
infisical_value() { # project env path name
  api GET "/api/v4/secrets/$4?projectId=$1&environment=$2&secretPath=$3" | jq -r '.secret.secretValue'
}

h repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/ >/dev/null 2>&1 || true

# ===========================================================================
step "1. Secrets Operator ${CHART_OPERATOR_VERSION}"
ensure_namespace "${NS_OPERATOR}" restricted
k label namespace "${NS_OPERATOR}" --overwrite infisical.com/client=true >/dev/null
h upgrade --install infisical-operator infisical-helm-charts/secrets-operator --version "${CHART_OPERATOR_VERSION}" \
  --namespace "${NS_OPERATOR}" \
  --set controllerManager.manager.image.repository="$(image_repo docker.io/infisical/kubernetes-operator)" \
  --set hostAPI="${INFISICAL_INTERNAL_URL}/api" \
  --set namespaceIsolation=true \
  --set "scopedNamespaces={${NS_APPS}}" --set scopedRBAC=true \
  --set controllerManager.replicas=2 \
  --wait --timeout 5m >/dev/null
info "operator running with 2 replicas (leader election), scoped to ${NS_APPS} with namespaced RBAC"

k apply -f - >/dev/null <<EOF
apiVersion: secrets.infisical.com/v1beta1
kind: InfisicalConnection
metadata: {name: infisical, namespace: ${NS_APPS}}
spec:
  address: "${INFISICAL_INTERNAL_URL}"
  tls:
    caCertificate: {name: lab-root-ca, namespace: ${NS_APPS}, key: ca.crt}
---
apiVersion: secrets.infisical.com/v1beta1
kind: InfisicalAuth
metadata: {name: payments, namespace: ${NS_APPS}}
spec:
  infisicalConnectionRef: {name: infisical, namespace: ${NS_APPS}}
  method: kubernetes
  kubernetes:
    identityIdRef: {name: infisical-identity-payments-app, namespace: ${NS_APPS}, key: identityId}
    serviceAccountRef: {name: payments-app, namespace: ${NS_APPS}}
    serviceAccountTokenAudiences: [infisical]
---
apiVersion: secrets.infisical.com/v1beta1
kind: InfisicalStaticSecret
metadata: {name: payments-api, namespace: ${NS_APPS}}
spec:
  infisicalAuthRef: {name: payments, namespace: ${NS_APPS}}
  sources:
    - {projectSlug: payments, environmentSlug: prod, secretPath: /}
    - {projectSlug: payments, environmentSlug: prod, secretPath: /database}
  syncOptions: {refreshInterval: 30s}
  targets:
    - {name: payments-api-env, namespace: ${NS_APPS}, kind: Secret, creationPolicy: Owner}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: payments-api
  namespace: ${NS_APPS}
  annotations: {secrets.infisical.com/auto-reload: "true"}
spec:
  replicas: 2
  selector: {matchLabels: {app: payments-api}}
  template:
    metadata: {labels: {app: payments-api}}
    spec:
      serviceAccountName: payments-app
      securityContext: ${POD_SC}
      containers:
        - name: app
          image: ${BUSYBOX}
          command: [sh, -c, 'echo "started with DB_USER=\$DB_USER"; sleep 1000000']
          envFrom: [{secretRef: {name: payments-api-env}}]
          securityContext: ${CTR_SC}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
EOF
if wait_until 300 k -n "${NS_APPS}" get secret payments-api-env; then
  keys="$(k -n "${NS_APPS}" get secret payments-api-env -o json | jq -r '.data | keys | join(",")')"
  record OP-01 PASS "Operator synced payments/prod into Secret payments-api-env" "${keys}"
else
  record OP-01 FAIL "Operator did not create payments-api-env"
  k -n "${NS_APPS}" get infisicalstaticsecret payments-api -o jsonpath='{.status.conditions}' | jq . | sed 's/^/    /'
fi
k -n "${NS_APPS}" rollout status deploy/payments-api --timeout=180s >/dev/null && \
  record OP-02 PASS "payments-api pods started with synced env under restricted PSA" || record OP-02 FAIL "payments-api did not start"

# ===========================================================================
step "2. Agent Injector ${CHART_INJECTOR_VERSION}"
ensure_namespace infisical-injector baseline
h upgrade --install infisical-agent-injector infisical-helm-charts/infisical-agent-injector --version "${CHART_INJECTOR_VERSION}" ${HELM_FORCE} \
  --namespace infisical-injector --set image.repository="$(image_repo docker.io/infisical/infisical-agent-injector)" \
  --wait --timeout 3m >/dev/null
# The controller writes its CA bundle into the webhook only at startup, and a Helm
# upgrade resets it. Restart so the webhook is trusted again; otherwise pods are
# admitted without injection because the webhook's failurePolicy is Ignore.
k -n infisical-injector rollout restart deploy >/dev/null
k -n infisical-injector rollout status deploy --timeout=120s >/dev/null
sleep 5
# INJ-00 records the lowest Pod Security level the injector controller runs at.
psa_warnings="$(k label --dry-run=server --overwrite namespace infisical-injector pod-security.kubernetes.io/enforce=restricted 2>&1 | grep -i 'violate' || true)"
if [[ -n "${psa_warnings}" ]]; then
  echo "${psa_warnings}" > "${EVIDENCE_DIR}/injector-psa.txt"
  state_set INJECTOR_PSA_LEVEL baseline
  inj_level=baseline
  delta DLT-03 "namespace infisical-injector runs at Pod Security baseline" "the injector chart sets no security context, so restricted rejects it"
else
  ensure_namespace infisical-injector restricted
  state_set INJECTOR_PSA_LEVEL restricted
  inj_level=restricted
fi
if k -n infisical-injector rollout status deploy --timeout=120s >/dev/null; then
  record INJ-00 PASS "Agent Injector controller is ready at Pod Security ${inj_level}" "${psa_warnings:+restricted would reject it; see injector-psa.txt}"
else
  record INJ-00 FAIL "Agent Injector controller is not ready at Pod Security ${inj_level}"
fi
info "injector webhook running"

k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: checkout-agent, namespace: ${NS_APPS_B}}
data:
  config.yaml: |
    infisical:
      address: "${INFISICAL_INTERNAL_URL}"
      auth:
        type: kubernetes
        config:
          identity-id: "${CHECKOUT_ID}"
    templates:
      - destination-path: /infisical/secrets
        template-content: |
          {{- with listSecretsByProjectSlug "checkout" "prod" "/" }}{{ range . }}{{ .Key }}={{ .Value }}
          {{ end }}{{ end }}
          {{- with listSecretsByProjectSlug "checkout" "prod" "/database" }}{{ range . }}{{ .Key }}={{ .Value }}
          {{ end }}{{ end }}
        config:
          polling-interval: 60s
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: checkout-web, namespace: ${NS_APPS_B}}
spec:
  replicas: 1
  selector: {matchLabels: {app: checkout-web}}
  template:
    metadata:
      labels: {app: checkout-web}
      annotations:
        org.infisical.com/inject: "true"
        org.infisical.com/inject-mode: sidecar-init
        org.infisical.com/agent-config-map: checkout-agent
        org.infisical.com/agent-image: $(image_repo docker.io/infisical/cli):${INFISICAL_CLI_TAG}
        org.infisical.com/agent-set-security-context: "true"
        org.infisical.com/agent-revoke-on-shutdown: "true"
    spec:
      serviceAccountName: checkout-app
      securityContext: ${POD_SC}
      containers:
        - name: app
          image: ${BUSYBOX}
          command: [sh, -c, 'echo "secrets file has \$(wc -l < /infisical/secrets) lines"; sleep 1000000']
          securityContext: ${CTR_SC}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
EOF
# The agent reads its ConfigMap only at start, so restart to pick up config changes.
k -n "${NS_APPS_B}" rollout restart deploy/checkout-web >/dev/null
if k -n "${NS_APPS_B}" rollout status deploy/checkout-web --timeout=180s >/dev/null 2>&1; then
  pod="$(newest_pod "${NS_APPS_B}" app=checkout-web)"
  containers="$(k -n "${NS_APPS_B}" get pod "${pod}" -o jsonpath='{.spec.initContainers[*].name} {.spec.containers[*].name}')"
  if k -n "${NS_APPS_B}" exec "${pod}" -c app -- grep -q '^DB_PASSWORD=' /infisical/secrets; then
    record INJ-01 PASS "Agent sidecar rendered checkout/prod to /infisical/secrets" "containers: ${containers}"
  else
    record INJ-01 FAIL "pod started but /infisical/secrets is missing DB_PASSWORD" "containers: ${containers}"
  fi
  # Compare values, not key names: no Secret in the namespace may contain any value
  # the agent rendered.
  # The values go through a private file, not jq's command-line arguments.
  vals_file="$(mktemp "${STATE_DIR}/rendered.XXXXXX")"
  k -n "${NS_APPS_B}" exec "${pod}" -c app -- cat /infisical/secrets | sed -n 's/^[A-Z_]*=//p' \
    | jq -Rsc 'split("\n") | map(select(length > 6))' > "${vals_file}"
  n_vals="$(jq length "${vals_file}")"
  leaked="$(k -n "${NS_APPS_B}" get secrets -o json | jq -r --slurpfile vals "${vals_file}" \
    '[.items[] | select((.data // {}) | to_entries | map(.value | @base64d) | any(. as $v | $vals[0] | index($v))) | .metadata.name] | join(",")')"
  rm -f "${vals_file}"
  if [[ "${n_vals}" == 0 ]]; then
    record INJ-02 FAIL "agent rendered no secret values to compare"
  elif [[ -n "${leaked}" ]]; then
    record INJ-02 FAIL "Kubernetes Secret(s) in ${NS_APPS_B} hold checkout secret values" "${leaked}"
  else
    record INJ-02 PASS "no Kubernetes Secret in ${NS_APPS_B} holds any value the agent rendered" "${n_vals} values checked"
  fi
else
  # The agent has no setting for a CA bundle; it trusts the CAs in its image. With a
  # certificate from a private CA (as in the validation lab), it cannot verify Infisical.
  # Read every checkout-web pod's agent containers: during a rollout the newest pod may
  # not have run its agent yet.
  untrusted=""
  for p in $(k -n "${NS_APPS_B}" get pods -l app=checkout-web -o jsonpath='{.items[*].metadata.name}'); do
    for c in infisical-agent-init infisical-agent; do
      # Capture first: grep -q closes the pipe early, and with pipefail that reads as no match.
      logs="$(k -n "${NS_APPS_B}" logs "${p}" -c "${c}" 2>/dev/null || true)"
      [[ "${logs}" == *"x509: certificate signed by unknown"* ]] && untrusted=1
    done
  done
  if [[ -n "${untrusted}" ]]; then
    state_set INJECTOR_UNTRUSTED_CA true
    for t in INJ-01 INJ-02; do
      record "${t}" SKIP "not run here: Infisical's certificate is from a private CA, which the agent image does not trust"
    done
  else
    state_set INJECTOR_UNTRUSTED_CA ""
    record INJ-01 FAIL "checkout-web did not start"
    k -n "${NS_APPS_B}" get events --sort-by=.lastTimestamp | tail -5 | sed 's/^/    /'
  fi
fi

# ===========================================================================
step "3. Secrets Store CSI driver ${CHART_CSI_DRIVER_VERSION} and Infisical provider ${CHART_CSI_PROVIDER_VERSION}"
h repo add secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts >/dev/null 2>&1 || true
h upgrade --install csi secrets-store-csi-driver/secrets-store-csi-driver --version "${CHART_CSI_DRIVER_VERSION}" \
  --namespace kube-system --set "tokenRequests[0].audience=infisical" \
  --set enableSecretRotation=true --set rotationPollInterval=30s --set syncSecret.enabled=false \
  --set linux.image.repository="$(image_repo registry.k8s.io/csi-secrets-store/driver)" \
  --set linux.crds.image.repository="$(image_repo registry.k8s.io/csi-secrets-store/driver-crds)" \
  --set linux.registrarImage.repository="$(image_repo registry.k8s.io/sig-storage/csi-node-driver-registrar)" \
  --set linux.livenessProbeImage.repository="$(image_repo registry.k8s.io/sig-storage/livenessprobe)" \
  --wait --timeout 10m >/dev/null
h upgrade --install infisical-csi-provider infisical-helm-charts/infisical-csi-provider --version "${CHART_CSI_PROVIDER_VERSION}" \
  --namespace kube-system --set image.repository="$(image_repo docker.io/infisical/infisical-csi-provider)" \
  --wait --timeout 3m >/dev/null
info "driver and provider run in kube-system (they need hostPath, so they cannot run under restricted)"

k apply -f - >/dev/null <<EOF
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata: {name: payments-worker, namespace: ${NS_APPS}}
spec:
  provider: infisical
  parameters:
    infisicalUrl: "${INFISICAL_INTERNAL_URL}"
    caCertificate: |
$(sed 's/^/      /' "${STATE_DIR}/lab-root-ca.pem")
    authMethod: kubernetes
    identityId: "${PAYMENTS_ID}"
    projectId: "${PAYMENTS_PROJECT}"
    envSlug: prod
    audience: infisical
    secrets: |
      - secretPath: /database
        secretKey: DB_PASSWORD
        fileName: db-password
      - secretPath: /
        secretKey: API_KEY
        fileName: api-key
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: payments-worker, namespace: ${NS_APPS}}
spec:
  replicas: 1
  selector: {matchLabels: {app: payments-worker}}
  template:
    metadata: {labels: {app: payments-worker}}
    spec:
      serviceAccountName: payments-app
      securityContext: ${POD_SC}
      containers:
        - name: worker
          image: ${BUSYBOX}
          command: [sh, -c, 'ls /mnt/secrets; sleep 1000000']
          securityContext: ${CTR_SC}
          volumeMounts: [{name: secrets, mountPath: /mnt/secrets, readOnly: true}]
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
      volumes:
        - name: secrets
          csi: {driver: secrets-store.csi.k8s.io, readOnly: true, volumeAttributes: {secretProviderClass: payments-worker}}
EOF
if k -n "${NS_APPS}" rollout status deploy/payments-worker --timeout=180s >/dev/null 2>&1; then
  pod="$(newest_pod "${NS_APPS}" app=payments-worker)"
  mounted="$(k -n "${NS_APPS}" exec "${pod}" -- cat /mnt/secrets/db-password)"
  expected="$(infisical_value "${PAYMENTS_PROJECT}" prod /database DB_PASSWORD)"
  [[ -n "${mounted}" && "${mounted}" == "${expected}" ]] && record CSI-01 PASS "CSI volume holds the current DB_PASSWORD from Infisical" \
    || record CSI-01 FAIL "CSI file does not match Infisical"
else
  record CSI-01 FAIL "payments-worker did not start"
  k -n "${NS_APPS}" get events --sort-by=.lastTimestamp | grep -i -E 'mount|secret' | tail -5 | sed 's/^/    /'
fi

# ===========================================================================
step "4. Infisical PKI Issuer for cert-manager ${CHART_PKI_ISSUER_VERSION}"
# The issuer guide installs cert-manager first. VKS offers it as an add-on; use that when present.
if k get crd certificates.cert-manager.io >/dev/null 2>&1; then
  info "using the cert-manager already on the cluster"
else
  ensure_namespace cert-manager restricted
  h repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
  h upgrade --install cert-manager jetstack/cert-manager --namespace cert-manager --version "${CERT_MANAGER_VERSION}" \
    --set crds.enabled=true --wait --timeout 10m >/dev/null
  info "installed cert-manager ${CERT_MANAGER_VERSION}"
fi
ensure_namespace infisical-pki-issuer restricted
k label namespace infisical-pki-issuer --overwrite infisical.com/client=true >/dev/null
h upgrade --install infisical-pki-issuer infisical-helm-charts/infisical-pki-issuer --version "${CHART_PKI_ISSUER_VERSION}" \
  --namespace infisical-pki-issuer \
  --set controllerManager.manager.image.repository="$(image_repo docker.io/infisical/pki-issuer)" \
  --set controllerManager.manager.image.tag="${PKI_ISSUER_IMAGE_TAG}" \
  --set controllerManager.podSecurityContext.runAsNonRoot=true \
  --set controllerManager.podSecurityContext.seccompProfile.type=RuntimeDefault \
  --wait --timeout 3m >/dev/null
delta DLT-04 "pinned the PKI Issuer image to ${PKI_ISSUER_IMAGE_TAG} and added seccompProfile RuntimeDefault" \
  "the chart defaults to :latest and sets no seccomp profile, which restricted Pod Security rejects"
CM_NS="$(k get deploy -A -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].metadata.namespace}')"
CM_SA="$(k -n "${CM_NS}" get deploy -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].spec.template.spec.serviceAccountName}')"
k apply -f - >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: infisical-issuer-approver}
rules:
  - apiGroups: [cert-manager.io]
    resources: [signers]
    verbs: [approve]
    resourceNames: ["issuers.infisical-issuer.infisical.com/*", "clusterissuers.infisical-issuer.infisical.com/*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: infisical-issuer-approver}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: infisical-issuer-approver}
subjects: [{kind: ServiceAccount, name: ${CM_SA}, namespace: ${CM_NS}}]
---
apiVersion: infisical-issuer.infisical.com/v1alpha1
kind: Issuer
metadata: {name: infisical, namespace: ${NS_APPS}}
spec:
  url: "${INFISICAL_INTERNAL_URL}"
  tls:
    caCertificate: {name: lab-root-ca, namespace: ${NS_APPS}, key: ca.crt}
  application: payments-services
  profile: internal-tls
  authentication:
    method: kubernetes
    kubernetes:
      identityIdRef: {name: infisical-identity-payments-cert-issuer, namespace: ${NS_APPS}, key: identityId}
      serviceAccountRef: {name: payments-cert-issuer, namespace: ${NS_APPS}}
      serviceAccountTokenAudiences: [infisical]
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: payments-api-tls, namespace: ${NS_APPS}}
spec:
  secretName: payments-api-tls
  commonName: payments-api.${NS_APPS}.svc
  dnsNames: [payments-api.${NS_APPS}.svc, payments-api.${NS_APPS}.svc.cluster.local]
  duration: 720h
  renewBefore: 240h
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {name: infisical, kind: Issuer, group: infisical-issuer.infisical.com}
EOF
if k -n "${NS_APPS}" wait certificate/payments-api-tls --for=condition=Ready --timeout=180s >/dev/null 2>&1; then
  k -n "${NS_APPS}" get secret payments-api-tls -o jsonpath='{.data.tls\.crt}' | base64 -d > "${EVIDENCE_DIR}/payments-api-tls.pem"
  issuer="$(openssl x509 -in "${EVIDENCE_DIR}/payments-api-tls.pem" -noout -issuer)"
  openssl x509 -in "${EVIDENCE_DIR}/payments-api-tls.pem" -noout -text > "${EVIDENCE_DIR}/payments-api-tls.txt" 2>&1 || true
  record PKI-01 PASS "cert-manager issued payments-api-tls from Infisical" "${issuer}"
else
  record PKI-01 FAIL "certificate not issued"
  k -n "${NS_APPS}" get certificaterequest -o json | jq -r '.items[-1].status.conditions[]? | "\(.type)=\(.status) \(.message)"' | sed 's/^/    /'
fi

step "Integrations done"
