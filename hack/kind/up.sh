#!/usr/bin/env bash
# Creates the local kind cluster used to dry-run the kit before the VKS lab.
set -euo pipefail
cd "$(dirname "$0")/../.."

if grep -qx vks-dryrun <<<"$(kind get clusters 2>/dev/null)"; then
  echo "kind cluster vks-dryrun already exists"
else
  kind create cluster --config hack/kind/kind-config.yaml --wait 120s
fi
kubectl config use-context kind-vks-dryrun
kubectl get nodes -L topology.kubernetes.io/zone
