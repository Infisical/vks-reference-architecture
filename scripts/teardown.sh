#!/usr/bin/env bash
# Removes what the kit installed from the cluster. Components that were already on the
# cluster (cert-manager, an existing GatewayClass and its controller) are left in place,
# and so are CustomResourceDefinitions, which other workloads may use. Keeps the local
# state directory (credentials, escrowed keys, evidence) unless --purge-state is passed.
source "$(dirname "$0")/lib/common.sh"

echo "This deletes Infisical, its databases, and all test workloads from context '${KUBE_CONTEXT:-$(kubectl config current-context)}'."
read -r -p "Type 'delete' to continue: " answer
[[ "${answer}" == delete ]] || die "cancelled"

# Workloads first, while the CSI driver and the operators that own their finalizers
# still run. Uninstalling the CSI driver first leaves pods that cannot unmount, and
# their namespaces stay in Terminating.
step "Test workloads"
for ns in "${NS_APPS}" "${NS_APPS_B}" dr-restore untrusted; do
  k delete namespace "${ns}" --ignore-not-found --wait=false >/dev/null && info "deleting ${ns}"
done
for ns in "${NS_APPS}" "${NS_APPS_B}" dr-restore untrusted; do
  k wait --for=delete "namespace/${ns}" --timeout=300s >/dev/null 2>&1 || warn "namespace ${ns} is still terminating"
done

step "Helm releases"
rels=("infisical-pki-issuer:infisical-pki-issuer" "infisical-csi-provider:kube-system" "csi:kube-system"
      "infisical-agent-injector:infisical-injector" "infisical-operator:${NS_OPERATOR}" "infisical:${NS_INFISICAL}")
default_profile || rels+=("redis:${NS_DATA}" "cnpg:cnpg-system")
[[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]] && rels+=("envoy-gateway:envoy-gateway-system" "envoy-gateway-crds:envoy-gateway-system")
[[ "$(state_get INSTALLED_CERT_MANAGER)" == true ]] && rels+=("cert-manager:cert-manager")
for rel in "${rels[@]}"; do
  h uninstall "${rel%%:*}" -n "${rel##*:}" --wait --timeout 5m >/dev/null 2>&1 && info "uninstalled ${rel%%:*}" || true
done

step "Cluster-scoped objects"
k delete clusterrolebinding infisical-token-reviewer infisical-issuer-approver --ignore-not-found >/dev/null
k delete clusterrole infisical-issuer-approver --ignore-not-found >/dev/null
k delete clusterissuer lab-ca lab-selfsigned --ignore-not-found >/dev/null
[[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]] && k delete gatewayclass envoy --ignore-not-found >/dev/null
CM_NS="$(k get deploy -A -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null || true)"
if [[ -n "${CM_NS}" ]]; then
  k -n "${CM_NS}" delete certificate lab-root-ca --ignore-not-found >/dev/null 2>&1 || true
  k -n "${CM_NS}" delete secret lab-root-ca --ignore-not-found >/dev/null
fi
k -n kube-system delete configmap lab-root-ca --ignore-not-found >/dev/null
k label namespace kube-system infisical.com/client- >/dev/null 2>&1 || true

step "Namespaces"
nss=("${NS_INFISICAL}" "${NS_GATEWAY}" "${NS_OPERATOR}" infisical-injector infisical-pki-issuer)
default_profile || nss+=("${NS_DATA}" cnpg-system)
[[ "$(state_get INSTALLED_ENVOY_GATEWAY)" == true ]] && nss+=(envoy-gateway-system)
for ns in "${nss[@]}"; do
  k delete namespace "${ns}" --ignore-not-found --wait=false >/dev/null && info "deleting ${ns}"
done
for ns in "${nss[@]}"; do
  k wait --for=delete "namespace/${ns}" --timeout=300s >/dev/null 2>&1 || warn "namespace ${ns} is still terminating"
done
info "left in place: CustomResourceDefinitions, and cert-manager unless the kit installed it"

if [[ "${1:-}" == "--purge-state" ]]; then
  rm -rf "${STATE_DIR}"; info "removed ${STATE_DIR}"
else
  # The instance and its data are gone, so its tokens and IDs are useless. Keep only the
  # escrowed keys and evidence.
  [[ -f "${STATE_DIR}/credentials.env" ]] && mv "${STATE_DIR}/credentials.env" "${STATE_DIR}/credentials.env.$(date -u +%Y%m%dT%H%M%SZ).old"
  info "local state kept in ${STATE_DIR}; the old instance's credentials were moved aside"
fi
