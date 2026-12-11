#!/usr/bin/env bash
# Installs the platform Infisical runs on.
# Both profiles:
#   - namespaces with Pod Security Admission levels (restricted)
#   - cert-manager (skipped when the VKS add-on is present) and an internal CA
#   - HTTPS ingress with a certificate from the internal CA: a Kubernetes Ingress through
#     the cluster's ingress controller (the VKS Contour add-on), or Gateway API
# production profile only:
#   - PostgreSQL: CloudNativePG operator and a 3-instance cluster with a separate audit-log database
#   - Redis with Sentinel: 3 nodes, password auth
#   - default-deny NetworkPolicies for the Infisical and data namespaces
source "$(dirname "$0")/lib/common.sh"
require kubectl helm jq openssl
bind_state_to_cluster

if [[ "${STORAGE_PROVISIONER}" == local-path ]]; then
  SC=local-path   # installed below
else
  SC="$(storage_class_flag)"
  [[ -n "${SC}" ]] || die "no StorageClass: set STORAGE_CLASS or mark a default class on the cluster"
fi

step "Namespaces and Pod Security levels"
ensure_namespace "${NS_INFISICAL}" restricted
for ns in ${GATEWAY_NAMESPACES[@]+"${GATEWAY_NAMESPACES[@]}"} "${NS_APPS}" "${NS_APPS_B}"; do
  ensure_namespace "${ns}" restricted
  k label namespace "${ns}" --overwrite infisical.com/client=true >/dev/null
done
if ! default_profile; then
  ensure_namespace "${NS_DATA}" restricted
  ensure_namespace cnpg-system restricted
  k label namespace kube-system --overwrite infisical.com/client=true >/dev/null
fi

if [[ "${STORAGE_PROVISIONER}" == local-path ]]; then
  step "Node-local storage (local-path provisioner ${LOCAL_PATH_VERSION})"
  # For labs where vSphere volumes can't be provisioned. Volumes live on each node's disk,
  # so they don't move with a pod to another node. Its helper pods use hostPath, which
  # needs the privileged Pod Security level in its own namespace only.
  k apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/${LOCAL_PATH_VERSION}/deploy/local-path-storage.yaml" >/dev/null
  k label namespace local-path-storage --overwrite pod-security.kubernetes.io/enforce=privileged >/dev/null
  k -n local-path-storage rollout status deploy/local-path-provisioner --timeout=180s >/dev/null
  SC=local-path
  state_set INSTALLED_LOCAL_PATH true
  warn "using node-local storage: persistent volumes are not vSphere volumes, and node drain (HA-04) is skipped"
  # Make it the default class, so every chart that asks for a volume gets one.
  k patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}' >/dev/null
fi


# ---------------------------------------------------------------------------
step "cert-manager"
if k get crd certificates.cert-manager.io >/dev/null 2>&1; then
  info "using the cert-manager already on the cluster"
else
  ensure_namespace cert-manager restricted
  h repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
  h upgrade --install cert-manager jetstack/cert-manager --namespace cert-manager \
    --version "${CERT_MANAGER_VERSION}" --set crds.enabled=true \
    --set image.repository="$(image_repo quay.io/jetstack/cert-manager-controller)" \
    --set webhook.image.repository="$(image_repo quay.io/jetstack/cert-manager-webhook)" \
    --set cainjector.image.repository="$(image_repo quay.io/jetstack/cert-manager-cainjector)" \
    --set startupapicheck.image.repository="$(image_repo quay.io/jetstack/cert-manager-startupapicheck)" \
    --wait --timeout 5m >/dev/null
  state_set INSTALLED_CERT_MANAGER true
  info "installed cert-manager ${CERT_MANAGER_VERSION}"
fi
CM_NS="$(k get deploy -A -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].metadata.namespace}')"

info "creating the lab root CA (stands in for an enterprise CA such as AD CS)"
k apply -f - >/dev/null <<EOF
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: lab-selfsigned}
spec: {selfSigned: {}}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: lab-root-ca, namespace: ${CM_NS}}
spec:
  isCA: true
  commonName: VKS Lab Root CA
  secretName: lab-root-ca
  duration: 87600h
  privateKey: {algorithm: ECDSA, size: 384}
  issuerRef: {name: lab-selfsigned, kind: ClusterIssuer}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: lab-ca}
spec: {ca: {secretName: lab-root-ca}}
EOF
k -n "${CM_NS}" wait certificate/lab-root-ca --for=condition=Ready --timeout=120s >/dev/null
k -n "${CM_NS}" get secret lab-root-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "${STATE_DIR}/lab-root-ca.pem"
# Infisical and its clients trust the lab CA through this ConfigMap.
for ns in "${NS_INFISICAL}" ${GATEWAY_NAMESPACES[@]+"${GATEWAY_NAMESPACES[@]}"} "${NS_APPS}" "${NS_APPS_B}" kube-system; do
  k -n "${ns}" create configmap lab-root-ca --from-file=ca.crt="${STATE_DIR}/lab-root-ca.pem" --dry-run=client -o yaml | k apply -f - >/dev/null
done
info "root CA saved to ${STATE_DIR}/lab-root-ca.pem"

# ---------------------------------------------------------------------------
internal_host="${INFISICAL_INTERNAL_URL#https://}"; internal_host="${internal_host%%/*}"
if [[ "${INGRESS_MODE}" == ingress ]]; then
  step "Ingress controller"
  # On VKS the Contour add-on provides the controller. The Ingress itself is created by
  # install.sh after the first administrator exists.
  k -n "${PROXY_NAMESPACE}" get svc "${INGRESS_SERVICE##*/}" >/dev/null 2>&1 \
    || die "ingress controller Service ${INGRESS_SERVICE} not found. On VKS, install the Contour add-on: vcf addon install create contour --cluster-name <cluster> -n <namespace>"
  TLS_NAMESPACE="${NS_INFISICAL}"
  info "using IngressClass ${INGRESS_CLASS}, proxy Service ${INGRESS_SERVICE}"
else
step "Gateway API ingress"
if [[ -z "${GATEWAY_CLASS}" ]]; then
  ensure_namespace envoy-gateway-system restricted
  if k get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    # VKS ships the Gateway API CRDs as a standard package (gateway-api 1.5.1 on VKS 3.8)
    # and owns them. Install only Envoy Gateway's own CRDs, and keep the chart's copy of
    # the Gateway API CRDs out.
    gwapi="$(k get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}')"
    info "using the cluster's Gateway API CRDs (${gwapi:-unknown version})"
    # The CRD chart is larger than a Helm release can store, so render and apply it.
    h template envoy-gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm --version "${CHART_ENVOY_GATEWAY_VERSION}" \
      --set crds.gatewayAPI.enabled=false --set crds.envoyGateway.enabled=true 2>/dev/null \
      | k apply --server-side -f - >/dev/null
    h upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version "${CHART_ENVOY_GATEWAY_VERSION}" \
      --namespace envoy-gateway-system --skip-crds --wait --timeout 5m >/dev/null
  else
    h upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version "${CHART_ENVOY_GATEWAY_VERSION}" \
      --namespace envoy-gateway-system --wait --timeout 5m >/dev/null
  fi
  k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: envoy}
spec: {controllerName: gateway.envoyproxy.io/gatewayclass-controller}
EOF
  GATEWAY_CLASS=envoy
  state_set INSTALLED_ENVOY_GATEWAY true
  info "installed Envoy Gateway ${CHART_ENVOY_GATEWAY_VERSION}, GatewayClass envoy"
else
  # A Supervisor Service's GatewayClass is not visible inside a VKS workload cluster:
  # the class and its controller must run in this cluster.
  k get gatewayclass "${GATEWAY_CLASS}" -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null | grep -qx True \
    || die "GatewayClass ${GATEWAY_CLASS} does not exist in this cluster or is not accepted by a controller"
  info "using existing GatewayClass ${GATEWAY_CLASS}"
fi
state_set GATEWAY_CLASS_IN_USE "${GATEWAY_CLASS}"
TLS_NAMESPACE="${NS_GATEWAY}"
# The Gateway's Service gets a fixed name, so clients have a stable in-cluster address.
if [[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]]; then
  k apply -f - >/dev/null <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: infisical, namespace: ${NS_GATEWAY}}
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyService: {name: ${internal_host%%.*}}
EOF
  infra="  infrastructure: {parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: infisical}}"
else
  infra=""
fi
k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: infisical, namespace: ${NS_GATEWAY}}
spec:
  gatewayClassName: ${GATEWAY_CLASS}
${infra}
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      tls:
        mode: Terminate
        certificateRefs: [{name: infisical-tls}]
      allowedRoutes:
        namespaces:
          from: Selector
          selector: {matchLabels: {kubernetes.io/metadata.name: ${NS_INFISICAL}}}
EOF
# Post-quantum key exchange at the TLS endpoint (docs: X25519MLKEM768), TLS 1.2 minimum.
if [[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]]; then
  k apply -f - >/dev/null <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: ClientTrafficPolicy
metadata: {name: infisical-tls, namespace: ${NS_GATEWAY}}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: infisical}]
  tls:
    minVersion: "1.2"
    ecdhCurves: [X25519MLKEM768, X25519, P-256]
EOF
fi
fi
# In-cluster clients (Operator, CSI provider, PKI Issuer, Agent) reach Infisical over HTTPS
# through the same proxy as users, as Infisical's hardening guide describes: TLS ends at the
# proxy, and a NetworkPolicy admits only the proxy to the Infisical pods. The certificate
# covers the public hostname and the proxy's in-cluster name.
k apply -f - >/dev/null <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: infisical-tls, namespace: ${TLS_NAMESPACE}}
spec:
  secretName: infisical-tls
  dnsNames: ["${INFISICAL_HOSTNAME}", "${internal_host}"]
  duration: 2160h
  renewBefore: 360h
  privateKey: {algorithm: ECDSA, size: 256, rotationPolicy: Always}
  issuerRef: {name: lab-ca, kind: ClusterIssuer}
EOF
k -n "${TLS_NAMESPACE}" wait certificate/infisical-tls --for=condition=Ready --timeout=120s >/dev/null
state_set TLS_NAMESPACE "${TLS_NAMESPACE}"
info "certificate ${TLS_NAMESPACE}/infisical-tls covers ${INFISICAL_HOSTNAME} and ${internal_host}"
# Every namespace whose pods call Infisical gets the CA that signed its certificate.
for ns in "${NS_OPERATOR}" infisical-pki-issuer infisical-k8s-gateway; do
  ensure_namespace "${ns}" restricted
done
for ns in "${NS_INFISICAL}" ${GATEWAY_NAMESPACES[@]+"${GATEWAY_NAMESPACES[@]}"} "${NS_APPS}" "${NS_APPS_B}" "${NS_OPERATOR}" infisical-pki-issuer infisical-k8s-gateway kube-system; do
  k -n "${ns}" create configmap lab-root-ca --from-file=ca.crt="${STATE_DIR}/lab-root-ca.pem" --dry-run=client -o yaml | k apply -f - >/dev/null
done
for ns in "${NS_OPERATOR}" "${NS_APPS}" infisical-pki-issuer; do
  k -n "${ns}" create secret generic lab-root-ca --from-file=ca.crt="${STATE_DIR}/lab-root-ca.pem" --dry-run=client -o yaml | k apply -f - >/dev/null
done

# ---------------------------------------------------------------------------
step "NetworkPolicies for the Infisical pods"
# From Infisical's Kubernetes hardening guide: only the proxy reaches the API port, and
# egress is limited to DNS, the data stores, the Infisical Gateway, and HTTPS (license
# server and integrations). Kubelet probes and kubectl port-forward are not affected.
# Without a license, Kubernetes Auth reviews tokens through the Kubernetes API, which
# Services translate to the API server's own port (6443 on VKS and kind). With a license,
# the Infisical Gateway does the review and Infisical needs no route to the API server.
kube_api_egress=""
[[ -z "${INFISICAL_LICENSE_KEY:-}" ]] && kube_api_egress="    - ports: [{protocol: TCP, port: 6443}]"
if default_profile; then
  data_to="- podSelector: {matchLabels: {app.kubernetes.io/instance: infisical}}"
else
  data_to="- namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ${NS_DATA}}}"
fi
k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: infisical-api, namespace: ${NS_INFISICAL}}
spec:
  podSelector: {matchLabels: {component: infisical}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ${PROXY_NAMESPACE}}}
      ports: [{protocol: TCP, port: 8080}]
  egress:
    - to:
        - namespaceSelector: {}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to:
        ${data_to}
      ports: [{protocol: TCP, port: 5432}, {protocol: TCP, port: 6379}, {protocol: TCP, port: 26379}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: infisical-k8s-gateway}}
      ports: [{protocol: TCP, port: 8443}]
    - to:
        - podSelector: {matchLabels: {app: audit-sink}}
      ports: [{protocol: TCP, port: 8080}]
    - ports: [{protocol: TCP, port: 443}]
${kube_api_egress}
EOF
if default_profile; then
  k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: bundled-data-stores, namespace: ${NS_INFISICAL}}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/instance: infisical}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {matchLabels: {component: infisical}}
        - podSelector: {matchLabels: {app.kubernetes.io/instance: infisical}}
EOF
fi
info "Infisical API reachable only from ${PROXY_NAMESPACE}; data stores only from Infisical"

if default_profile; then
  info "StorageClass for the bundled PostgreSQL and Redis: ${SC}"
  step "Platform ready (default profile: the chart brings PostgreSQL and Redis)"
  exit 0
fi

# ---------------------------------------------------------------------------
step "PostgreSQL (CloudNativePG, ${POSTGRES_INSTANCES} instances)"
h repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null 2>&1 || true
h upgrade --install cnpg cnpg/cloudnative-pg --namespace cnpg-system --version "${CHART_CNPG_VERSION}" \
  --set image.repository="$(image_repo ghcr.io/cloudnative-pg/cloudnative-pg)" --wait --timeout 5m >/dev/null
info "CloudNativePG operator ready"

DB_PASSWORD="$(state_get_or_create DB_PASSWORD 'rand_hex 24')"
printf 'username=infisical\npassword=%s\n' "${DB_PASSWORD}" | secret_apply "${NS_DATA}" infisical-db-owner kubernetes.io/basic-auth

k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: infisical-db, namespace: ${NS_DATA}}
spec:
  instances: ${POSTGRES_INSTANCES}
  imageName: $(image_repo ghcr.io/cloudnative-pg/postgresql):${POSTGRES_IMAGE_TAG}
  primaryUpdateStrategy: unsupervised
  enablePDB: true
  storage:
    size: ${POSTGRES_STORAGE_SIZE}
    storageClass: ${SC}
  affinity:
    enablePodAntiAffinity: true
    podAntiAffinityType: required
    topologyKey: kubernetes.io/hostname
  postgresql:
    parameters:
      max_connections: "300"
  bootstrap:
    initdb:
      database: infisical
      owner: infisical
      secret: {name: infisical-db-owner}
  managed:
    roles: []
---
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata: {name: infisical-audit, namespace: ${NS_DATA}}
spec:
  name: infisical_audit
  owner: infisical
  cluster: {name: infisical-db}
EOF
info "waiting for ${POSTGRES_INSTANCES} Postgres instances (first start can take a few minutes)"
k -n "${NS_DATA}" wait cluster.postgresql.cnpg.io/infisical-db --for=condition=Ready --timeout=600s >/dev/null
k -n "${NS_DATA}" get pods -l cnpg.io/cluster=infisical-db -L role -o wide | sed 's/^/    /'

# ---------------------------------------------------------------------------
step "Redis with Sentinel (${REDIS_REPLICAS} nodes)"
REDIS_PASSWORD="$(state_get_or_create REDIS_PASSWORD 'rand_hex 24')"
printf 'redis-password=%s\n' "${REDIS_PASSWORD}" | secret_apply "${NS_DATA}" infisical-redis
redis_tls=()
if [[ "${REDIS_TLS}" == true ]]; then
  # Server certificate for every Redis node and Sentinel, issued by the internal CA.
  k apply -f - >/dev/null <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: redis-tls, namespace: ${NS_DATA}}
spec:
  secretName: redis-tls
  dnsNames:
    - "*.redis-headless.${NS_DATA}.svc.cluster.local"
    - "redis-headless.${NS_DATA}.svc.cluster.local"
    - "redis.${NS_DATA}.svc.cluster.local"
  duration: 2160h
  renewBefore: 360h
  privateKey: {algorithm: ECDSA, size: 256, rotationPolicy: Always}
  issuerRef: {name: lab-ca, kind: ClusterIssuer}
EOF
  k -n "${NS_DATA}" wait certificate/redis-tls --for=condition=Ready --timeout=120s >/dev/null
  redis_tls=(--set tls.enabled=true --set tls.authClients=false --set tls.existingSecret=redis-tls
             --set tls.certFilename=tls.crt --set tls.certKeyFilename=tls.key --set tls.certCAFilename=ca.crt)
fi
h upgrade --install redis oci://registry-1.docker.io/bitnamicharts/redis --version "${CHART_REDIS_VERSION}" \
  --namespace "${NS_DATA}" \
  --set global.security.allowInsecureImages=true \
  --set image.registry="${MIRROR_REGISTRY:-docker.io}" --set image.repository="${REDIS_IMAGE%:*}" --set image.tag="${REDIS_IMAGE##*:}" \
  --set sentinel.image.registry="${MIRROR_REGISTRY:-docker.io}" --set sentinel.image.repository="${REDIS_SENTINEL_IMAGE%:*}" --set sentinel.image.tag="${REDIS_SENTINEL_IMAGE##*:}" \
  --set architecture=replication --set sentinel.enabled=true --set sentinel.quorum=2 \
  --set replica.replicaCount="${REDIS_REPLICAS}" \
  --set auth.existingSecret=infisical-redis --set auth.existingSecretPasswordKey=redis-password \
  --set replica.persistence.storageClass="${SC}" --set replica.persistence.size=2Gi \
  --set replica.podAntiAffinityPreset=hard \
  --set networkPolicy.enabled=false ${redis_tls[@]+"${redis_tls[@]}"} \
  --wait --timeout 8m >/dev/null
k -n "${NS_DATA}" get pods -l app.kubernetes.io/instance=redis -o wide | sed 's/^/    /'

# ---------------------------------------------------------------------------
step "NetworkPolicies"
k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: ${NS_DATA}}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-infisical-and-peers, namespace: ${NS_DATA}}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector: {}
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ${NS_INFISICAL}}}
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: cnpg-system}}
EOF
# The Infisical namespace's policy (infisical-api, above) admits only the ingress proxy; remove the
# broader policy earlier versions of this kit created.
k -n "${NS_INFISICAL}" delete networkpolicy allow-api-clients default-deny-ingress --ignore-not-found >/dev/null
info "default deny in ${NS_DATA}; only Infisical and the CloudNativePG operator reach the data stores"

step "Platform ready"
