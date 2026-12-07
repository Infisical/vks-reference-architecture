#!/usr/bin/env bash
# Lists every image the kit deploys and, when MIRROR_REGISTRY is set, copies them
# into that registry (for example the Harbor Supervisor Service) for air-gapped clusters.
# Uses crane, skopeo, or docker, whichever is installed.
source "$(dirname "$0")/lib/common.sh"

images=(
  "docker.io/infisical/infisical:${INFISICAL_IMAGE_TAG:-v0.167.16}"
  "docker.io/infisical/infisical-fips:${INFISICAL_IMAGE_TAG:-v0.167.16}"
  "docker.io/infisical/infisical:${INFISICAL_UPGRADE_TAG}"
  "docker.io/infisical/infisical-fips:${INFISICAL_UPGRADE_TAG}"
  "docker.io/infisical/kubernetes-operator:v${CHART_OPERATOR_VERSION}"
  "docker.io/infisical/infisical-agent-injector:v${CHART_INJECTOR_VERSION}"
  "docker.io/infisical/infisical-csi-provider:v0.0.10"
  "docker.io/infisical/pki-issuer:${PKI_ISSUER_IMAGE_TAG}"
  "docker.io/infisical/cli:${INFISICAL_CLI_TAG}"
  "ghcr.io/cloudnative-pg/postgresql:${POSTGRES_IMAGE_TAG}"
  "docker.io/${REDIS_IMAGE}"
  "docker.io/${REDIS_SENTINEL_IMAGE}"
  "docker.io/curlimages/curl:8.14.1"
  "docker.io/library/busybox:1.37"
  "docker.io/library/python:3.13-alpine"
  "docker.io/valkey/valkey:8.1-alpine"
)
# Images that come from charts, read from their rendered manifests. The chart repos must
# be added first (platform.sh, install.sh, and integrations.sh add them).
for repo in "infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/" "cnpg https://cloudnative-pg.github.io/charts" \
            "secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts" "jetstack https://charts.jetstack.io"; do
  h repo add ${repo} >/dev/null 2>&1 || true
done
render_images() { grep -E '^\s*(- )?image:' | sed -E 's/.*image: *"?([^"]+)"?.*/\1/'; }
while read -r img; do [[ -n "${img}" ]] && images+=("${img}"); done < <(
  { h template infisical infisical-helm-charts/infisical-standalone --version "${CHART_INFISICAL_VERSION}" --set ingress.nginx.enabled=false 2>/dev/null
    h template cnpg cnpg/cloudnative-pg --version "${CHART_CNPG_VERSION}" 2>/dev/null
    h template csi secrets-store-csi-driver/secrets-store-csi-driver --version "${CHART_CSI_DRIVER_VERSION}" 2>/dev/null
    h template cm jetstack/cert-manager --version "${CERT_MANAGER_VERSION}" 2>/dev/null
    h template eg oci://docker.io/envoyproxy/gateway-helm --version "${CHART_ENVOY_GATEWAY_VERSION}" 2>/dev/null
  } | render_images | sort -u)

printf '%s\n' "${images[@]}" | sort -u > "${EVIDENCE_DIR}/images.txt"
step "$(wc -l < "${EVIDENCE_DIR}/images.txt" | tr -d ' ') images (list in ${EVIDENCE_DIR}/images.txt)"
sed 's/^/    /' "${EVIDENCE_DIR}/images.txt"
warn "Envoy Gateway also pulls its proxy image (docker.io/envoyproxy/envoy) at runtime; set it in the EnvoyProxy resource when mirroring"

[[ -n "${MIRROR_REGISTRY}" ]] || { info "MIRROR_REGISTRY not set: listing only"; exit 0; }
step "Copying to ${MIRROR_REGISTRY}"
while read -r src; do
  dst="$(image_repo "${src%:*}"):${src##*:}"
  if command -v crane >/dev/null; then crane copy "${src}" "${dst}"
  elif command -v skopeo >/dev/null; then skopeo copy --all "docker://${src}" "docker://${dst}"
  else docker pull "${src}" && docker tag "${src}" "${dst}" && docker push "${dst}"; fi
  info "${src} -> ${dst}"
done < "${EVIDENCE_DIR}/images.txt"
