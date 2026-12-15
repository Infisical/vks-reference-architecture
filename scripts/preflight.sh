#!/usr/bin/env bash
# Checks tools and cluster access, then records the cluster facts the reference
# architecture needs: Kubernetes release, node OS and kernel, VM sizing, storage
# classes, installed VKS packages, Pod Security defaults, and outbound access.
source "$(dirname "$0")/lib/common.sh"

step "Tools"
require kubectl helm jq openssl curl column
default_profile || require gpg   # Option B backup and restore drill (DR-01)
info "kubectl $(kubectl version --client -o json | jq -r .clientVersion.gitVersion), helm $(helm version --template '{{.Version}}')"

step "Cluster access"
k get --raw /readyz >/dev/null || die "cannot reach the cluster API. Check KUBE_CONTEXT, or log in again with vcf context use (Step 2)"
bind_state_to_cluster

# Each preflight starts a new validation run; earlier results move to evidence/previous/.
if [[ -s "${EVIDENCE_DIR}/results.tsv" ]]; then
  mkdir -p "${EVIDENCE_DIR}/previous"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  for f in results.tsv deltas.tsv; do [[ -f "${EVIDENCE_DIR}/${f}" ]] && mv "${EVIDENCE_DIR}/${f}" "${EVIDENCE_DIR}/previous/${f%.tsv}-${stamp}.tsv"; done
  info "previous results moved to ${EVIDENCE_DIR}/previous/"
fi
date -u +%Y-%m-%dT%H:%M:%SZ > "${EVIDENCE_DIR}/run-started.txt"
capture cluster-version -- k version -o yaml
capture nodes -- k get nodes -o wide -L topology.kubernetes.io/zone,node.kubernetes.io/instance-type
k get nodes -o json | jq -r '.items[] | [.metadata.name, .status.nodeInfo.osImage, .status.nodeInfo.kernelVersion, .status.nodeInfo.containerRuntimeVersion, .status.capacity.cpu, .status.capacity.memory] | @tsv' \
  | (echo -e "NODE\tOS_IMAGE\tKERNEL\tRUNTIME\tCPU\tMEMORY"; cat) | column -t -s $'\t' | tee "${EVIDENCE_DIR}/node-facts.txt" | sed 's/^/    /'
k get nodes -o json | jq -r '.items[].metadata.labels | to_entries[] | select(.key|test("vmware|tanzu|run.tanzu|vm-class|instance-type")) | "\(.key)=\(.value)"' | sort -u > "${EVIDENCE_DIR}/node-labels.txt" || true

step "Storage"
capture storageclasses -- k get storageclass
sc="$(storage_class_flag)"
[[ -n "${sc}" ]] || die "no StorageClass set and no cluster default. Set STORAGE_CLASS in config.env"
info "PVCs will use StorageClass ${sc}"
k get volumesnapshotclass >/dev/null 2>&1 && capture snapshotclasses -- k get volumesnapshotclass || info "no VolumeSnapshotClass in the cluster (not needed: DR-01 uses pg_dump)"

step "VKS packages and add-ons"
if k api-resources 2>/dev/null | grep -c packageinstalls >/dev/null; then
  capture vks-packages -- k get packageinstalls -A -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,PACKAGE:.spec.packageRef.refName,VERSION:.status.version,STATUS:.status.friendlyDescription
else
  info "no Carvel PackageInstall API: not a VKS cluster, or the API is not visible to this user"
fi
if k get crd certificates.cert-manager.io >/dev/null 2>&1; then
  info "cert-manager present: $(k get deploy -A -l app.kubernetes.io/name=cert-manager -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')"
else
  info "cert-manager not installed: platform.sh will install ${CERT_MANAGER_VERSION}"
fi
if k get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  capture gatewayclasses -- k get gatewayclass
elif [[ "${INGRESS_MODE}" == gateway ]]; then
  info "Gateway API CRDs not installed: platform.sh will install them with Envoy Gateway"
fi

step "Pod Security Admission defaults"
probe_ns="psa-probe-$$"
k create namespace "${probe_ns}" >/dev/null
k get namespace "${probe_ns}" -o jsonpath='{.metadata.labels}' | jq . > "${EVIDENCE_DIR}/psa-default-labels.json"
if k -n "${probe_ns}" run psa-probe --image=busybox --restart=Never --dry-run=server \
     --overrides='{"spec":{"containers":[{"name":"psa-probe","image":"busybox","securityContext":{"privileged":true}}]}}' >/dev/null 2>"${EVIDENCE_DIR}/psa-probe.txt"; then
  warn "a privileged pod was admitted in a fresh namespace: PSA is not enforcing by default"
  echo "privileged pod admitted" >> "${EVIDENCE_DIR}/psa-probe.txt"
else
  info "privileged pod rejected in a fresh namespace: $(grep -o 'violates PodSecurity "[a-z]*:[a-z]*"' "${EVIDENCE_DIR}/psa-probe.txt" | head -1)"
fi
k delete namespace "${probe_ns}" --wait=false >/dev/null

step "Outbound access from pods"
probe_ns="egress-probe-$$"
k create namespace "${probe_ns}" >/dev/null
: > "${EVIDENCE_DIR}/egress.txt"
for url in https://dl.cloudsmith.io https://registry-1.docker.io/v2/ https://ghcr.io/v2/ https://registry.k8s.io/v2/ https://mirror.gcr.io/v2/ https://app.infisical.com/api/status; do
  if k -n "${probe_ns}" run "egress-$RANDOM" --rm -i --restart=Never --quiet --image="$(image_repo curlimages/curl):8.14.1" \
       --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":100,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"c","image":"'"$(image_repo curlimages/curl)"':8.14.1","args":["-s","-o","/dev/null","-w","%{http_code}","--max-time","8","'"${url}"'"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' \
       2>/dev/null | grep -qE '^[1-4][0-9][0-9]'; then
    info "reachable:   ${url}"; echo "reachable ${url}" >> "${EVIDENCE_DIR}/egress.txt"
  else
    warn "unreachable: ${url} (set MIRROR_REGISTRY to a registry that holds the images)"; echo "unreachable ${url}" >> "${EVIDENCE_DIR}/egress.txt"
  fi
done
k delete namespace "${probe_ns}" --wait=false >/dev/null

if [[ -n "${SUPERVISOR_CONTEXT}" && -n "${VKS_CLUSTER_NAME}" ]]; then
  step "Supervisor: cluster definition"
  # Cluster names are unique only within a vSphere Namespace: use VKS_CLUSTER_NAMESPACE
  # when set, and refuse to guess when the name matches more than one cluster.
  scope=(-A); [[ -n "${VKS_CLUSTER_NAMESPACE}" ]] && scope=(-n "${VKS_CLUSTER_NAMESPACE}")
  clusters="$(kubectl --context "${SUPERVISOR_CONTEXT}" get cluster "${scope[@]}" -o json \
    | jq --arg n "${VKS_CLUSTER_NAME}" '[.items[] | select(.metadata.name==$n)]')"
  case "$(jq length <<<"${clusters}")" in
    1) jq '.[0] | del(.metadata.managedFields, .metadata.uid, .metadata.resourceVersion, .metadata.generation, .metadata.creationTimestamp, .status)' \
         <<<"${clusters}" > "${EVIDENCE_DIR}/vks-cluster.json" ;;
    0) warn "no cluster named ${VKS_CLUSTER_NAME} on the Supervisor"; rm -f "${EVIDENCE_DIR}/vks-cluster.json" ;;
    *) warn "more than one cluster named ${VKS_CLUSTER_NAME}; set VKS_CLUSTER_NAMESPACE"; rm -f "${EVIDENCE_DIR}/vks-cluster.json" ;;
  esac
  rm -f "${EVIDENCE_DIR}/vks-cluster.yaml"
  # Convert to YAML for the reference architecture when PyYAML is available.
  if [[ -f "${EVIDENCE_DIR}/vks-cluster.json" ]] && python3 -c 'import yaml' 2>/dev/null; then
    python3 -c 'import sys, json, yaml; print(yaml.safe_dump(json.load(sys.stdin), sort_keys=False), end="")' \
      < "${EVIDENCE_DIR}/vks-cluster.json" > "${EVIDENCE_DIR}/vks-cluster.yaml"
    info "saved ${EVIDENCE_DIR}/vks-cluster.yaml"
  elif [[ -f "${EVIDENCE_DIR}/vks-cluster.json" ]]; then
    info "saved ${EVIDENCE_DIR}/vks-cluster.json"
  fi
  kubectl --context "${SUPERVISOR_CONTEXT}" get virtualmachineclass -o wide > "${EVIDENCE_DIR}/vm-classes.txt" 2>/dev/null || true
fi

step "Preflight done. Evidence in ${EVIDENCE_DIR}"
