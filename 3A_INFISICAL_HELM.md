# Infisical Deployment - Option A - Helm with bundled PostgreSQL and Redis

Install Infisical with the `infisical-standalone` Helm chart, following [Infisical's Kubernetes Helm guide](https://infisical.com/docs/self-hosting/deployment-options/kubernetes-helm), with two changes for production use on VKS:

* The chart's bundled ingress-nginx is disabled. It ships controller v1.1.0 (2021), and the ingress-nginx project is retired. Infisical is served over HTTPS through a Gateway API controller instead, with a certificate from cert-manager.
* Infisical runs three replicas, one per node, with a PodDisruptionBudget, startup and liveness probes, and a preStop delay for clean rolling upgrades.

The chart deploys PostgreSQL and Redis as single instances. For highly available data stores, see [Option B](3B_INFISICAL_PRODUCTION.md).

## Versions
* `infisical-standalone` Helm chart 1.12.14 (Infisical v0.167.24)
* Envoy Gateway 1.8.6 (Gateway API controller, built for Gateway API v1.5.1)
* Gateway API v1.5.1 and cert-manager 1.21.2, both from VKS packages

## Requirements
* The VKS cluster from [Step 2](2_VKS_DEPLOYMENT.md), with cert-manager
* A DNS name for Infisical, for example `infisical.example.com`
* A cert-manager `ClusterIssuer` for the Infisical certificate, for example one backed by your enterprise CA
* Optional: an Infisical Enterprise license key

## Deployment Procedure

### 1. Create the namespaces

```bash
kubectl apply -f manifests/infisical-namespace.yaml
kubectl apply -f manifests/tenants.yaml
```

Every namespace enforces the `restricted` Pod Security level. Infisical, PostgreSQL, and Redis meet it.

### 2. Install a Gateway API controller

VKS installs the Gateway API CRDs (v1.5.1 on VKS 3.8) as a standard package and manages them. Apply only Envoy Gateway's own CRDs (the CRD chart is too large to install as a Helm release), then install the controller without its copy of the Gateway API CRDs:

```bash
kubectl create namespace envoy-gateway-system
kubectl label namespace envoy-gateway-system pod-security.kubernetes.io/enforce=restricted
helm template envoy-gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm --version 1.8.6 \
  --set crds.gatewayAPI.enabled=false --set crds.envoyGateway.enabled=true | kubectl apply --server-side -f -
helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version 1.8.6 \
  --namespace envoy-gateway-system --skip-crds --wait
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: envoy}
spec: {controllerName: gateway.envoyproxy.io/gatewayclass-controller}
YAML
```

Envoy Gateway 1.8 is the release built against Gateway API v1.5.1; later releases expect a newer Gateway API. The controller must run inside the workload cluster. A Gateway API controller installed as a Supervisor Service is not available to Gateways in a VKS cluster. To use another controller in the cluster, set its class in `gatewayClassName` in `manifests/infisical-gateway.yaml`.

### 3. Create the root secrets

Choose the image first. For the FIPS 140-3 image (Enterprise), the encryption key must be 256 bits, base64-encoded, and the license must include FIPS; set `infisical.image.repository: infisical/infisical-fips` in the values file in Step 4. For the standard image, use a 128-bit hex key.

```bash
umask 077
dir="$(mktemp -d)"
cat > "${dir}/infisical-secrets.env" <<ENV
ENCRYPTION_KEY=$(openssl rand -hex 16)
AUTH_SECRET=$(openssl rand -base64 32)
SITE_URL=https://infisical.example.com
ALLOW_INTERNAL_IP_CONNECTIONS=true
ENV
# FIPS image: replace the ENCRYPTION_KEY line with ENCRYPTION_KEY=$(openssl rand -base64 32)
# Enterprise license: append LICENSE_KEY=<license-key>
kubectl -n infisical create secret generic infisical-secrets --from-env-file="${dir}/infisical-secrets.env"
```

Store a copy of `ENCRYPTION_KEY` in a secrets manager, then delete the directory (`rm -r "${dir}"`). A database backup cannot be decrypted without the key.

`ALLOW_INTERNAL_IP_CONNECTIONS=true` lets Infisical call the Kubernetes TokenReview API at `kubernetes.default.svc`, which Kubernetes Auth in [Step 4](4_WORKLOAD_INTEGRATIONS.md) uses. Infisical blocks connections to private addresses by default, and the setting allows them instance-wide.

### 4. Install the chart

Edit `manifests/infisical-values.yaml`: set the storage class and generate the PostgreSQL and Redis passwords with `openssl rand -hex 24`. Use hex: the chart builds the database URL without escaping, so `/`, `+`, or `@` in a password breaks it.

```bash
helm repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/
helm repo update
helm upgrade --install infisical infisical-helm-charts/infisical-standalone \
  --version 1.12.14 --namespace infisical -f manifests/infisical-values.yaml
```

The chart puts the PostgreSQL and Redis passwords in the Infisical Deployment's environment as plain values. Limit `get` on Deployments and Pods in the `infisical` namespace to administrators.

### 5. Add probes and a preStop delay

The chart defines a readiness probe only. Add startup and liveness probes so Kubernetes restarts a pod that stops responding, and a 10-second `preStop` delay so a terminating pod keeps serving until it has left the Service endpoints. Without the delay, some requests fail during a rolling upgrade.

```bash
kubectl -n infisical patch deploy infisical-infisical-standalone-infisical \
  --type=json --patch-file manifests/infisical-probes-patch.yaml
kubectl -n infisical rollout status deploy/infisical-infisical-standalone-infisical
```

### 6. Create the first administrator

Bootstrap before Infisical is reachable through the Gateway, through a port-forward so the password stays on your machine:

```bash
kubectl -n infisical port-forward svc/infisical-infisical-standalone-infisical 8080:8080 >/dev/null &
until curl -sf http://127.0.0.1:8080/api/status >/dev/null; do sleep 1; done
curl -s -X POST http://127.0.0.1:8080/api/v1/admin/bootstrap -H 'Content-Type: application/json' --data-binary @- <<'JSON'
{"email":"admin@example.com","password":"<password>","organization":"example-org"}
JSON
kill %1
```

The response contains an instance-admin token. Store it in a secrets manager, and revoke it once setup is complete.

### 7. Expose Infisical over HTTPS

Edit `manifests/infisical-gateway.yaml`: set the hostname and your `ClusterIssuer`.

```bash
kubectl apply -f manifests/infisical-gateway.yaml
kubectl -n infisical-gateway wait certificate/infisical-tls --for=condition=Ready
kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=infisical
```

The Gateway's Service has an `EXTERNAL-IP` from the VKS load balancer. Create a DNS record for `infisical.example.com` that points to it.

### 8. Verify

```bash
kubectl -n infisical get pods -o wide
curl -s https://infisical.example.com/api/status
```

Expected: three `infisical-infisical-standalone-infisical` pods on three different nodes, `postgresql-0` and `redis-master-0` `Running`, and `/api/status` answering over HTTPS with the certificate from your issuer.

Continue with [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md).
