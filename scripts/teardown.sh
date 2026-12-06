#!/usr/bin/env bash
# Removes everything the kit installed from the cluster. Keeps the local state
# directory (credentials, escrowed keys, evidence) unless --purge-state is passed.
source "$(dirname "$0")/lib/common.sh"

echo "This deletes Infisical, its databases, and all test workloads from context '${KUBE_CONTEXT:-$(kubectl config current-context)}'."
read -r -p "Type 'delete' to continue: " answer
[[ "${answer}" == delete ]] || die "cancelled"

step "Helm releases"
for rel in "infisical-pki-issuer:infisical-pki-issuer" "infisical-csi-provider:kube-system" "csi:kube-system" \
           "infisical-agent-injector:infisical-injector" "infisical-operator:${NS_OPERATOR}" "infisical:${NS_INFISICAL}" \
           "redis:${NS_DATA}" "cnpg:cnpg-system" "envoy-gateway:envoy-gateway-system"; do
  h uninstall "${rel%%:*}" -n "${rel##*:}" --wait >/dev/null 2>&1 && info "uninstalled ${rel%%:*}" || true
done

step "Cluster-scoped objects"
k delete clusterrolebinding infisical-token-reviewer infisical-issuer-approver --ignore-not-found >/dev/null
k delete clusterrole infisical-issuer-approver --ignore-not-found >/dev/null
k delete clusterissuer lab-ca lab-selfsigned --ignore-not-found >/dev/null
k delete gatewayclass envoy --ignore-not-found >/dev/null

step "Namespaces"
for ns in "${NS_APPS}" "${NS_APPS_B}" "${NS_INFISICAL}" "${NS_DATA}" "${NS_GATEWAY}" "${NS_OPERATOR}" \
          infisical-injector infisical-pki-issuer cnpg-system envoy-gateway-system dr-restore untrusted; do
  k delete namespace "${ns}" --ignore-not-found --wait=false >/dev/null && info "deleting ${ns}"
done
info "cert-manager is left in place (VKS installs it as an add-on)"

if [[ "${1:-}" == "--purge-state" ]]; then
  rm -rf "${STATE_DIR}"; info "removed ${STATE_DIR}"
else
  info "local state kept in ${STATE_DIR}"
fi
