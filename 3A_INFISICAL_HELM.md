# Infisical Deployment - Option A - Helm with bundled PostgreSQL and Redis

Install Infisical with the `infisical-standalone` Helm chart, following [Infisical's Kubernetes Helm guide](https://infisical.com/docs/self-hosting/deployment-options/kubernetes-helm) and its production-hardening guidance, with these choices for VKS:

* The chart's bundled ingress-nginx is disabled. It ships controller v1.1.0 (2021), and the ingress-nginx project is retired. Infisical is served over HTTPS through the VKS Contour add-on from [Step 2](2_VKS_DEPLOYMENT.md), with a certificate from cert-manager. TLS ends at Envoy.
* Infisical runs three replicas, one per node, with a PodDisruptionBudget, startup and liveness probes, and a preStop delay for clean rolling upgrades.
* NetworkPolicies admit only the ingress namespace (Contour's Envoy) to the Infisical API, and only Infisical to its data stores.

The chart deploys PostgreSQL and Redis as single instances. For highly available data stores, see [Option B](3B_INFISICAL_PRODUCTION.md).

## Versions
* `infisical-standalone` Helm chart 1.12.14 (Infisical v0.167.24)
* Contour 1.33.7 and cert-manager 1.21.2, both VKS add-ons

## Requirements
* The VKS cluster from [Step 2](2_VKS_DEPLOYMENT.md), with the cert-manager and Contour add-ons
* A DNS name for Infisical, for example `infisical.example.com`
* A cert-manager `ClusterIssuer` for the Infisical certificate, for example one backed by your enterprise CA, and that CA's certificate in `ca.crt`
* Optional: an Infisical Enterprise license key

## Deployment Procedure

### 1. Create the namespaces

```bash
kubectl apply -f manifests/infisical-namespace.yaml
kubectl apply -f manifests/tenants.yaml
```

Every namespace enforces the `restricted` Pod Security level. Infisical, PostgreSQL, and Redis meet it.

### 2. Publish the CA certificate

Infisical and its in-cluster clients verify Infisical's certificate against the CA that issued it:

```bash
kubectl -n infisical create configmap infisical-ca --from-file=ca.crt
kubectl -n team-payments create secret generic infisical-ca --from-file=ca.crt
```

### 3. Create the root secrets and service account

```bash
umask 077
dir="$(mktemp -d)"
cat > "${dir}/infisical-secrets.env" <<ENV
ENCRYPTION_KEY=$(openssl rand -base64 32)
AUTH_SECRET=$(openssl rand -base64 32)
SITE_URL=https://infisical.example.com
HTTPS_ENABLED=true
INSTANCE_SETUP_TOKEN=$(openssl rand -hex 16)
CORS_ALLOWED_ORIGINS=["https://infisical.example.com"]
JWT_AUTH_LIFETIME=15m
JWT_REFRESH_LIFETIME=24h
SAFE_REQUEST_FORCE_DIRECT_EGRESS=true
TELEMETRY_ENABLED=false
ALLOW_INTERNAL_IP_CONNECTIONS=false
ENV
# Enterprise license: append LICENSE_KEY=<license-key>
kubectl -n infisical create secret generic infisical-secrets --from-env-file="${dir}/infisical-secrets.env"
kubectl -n infisical create serviceaccount infisical
kubectl -n infisical patch serviceaccount infisical -p '{"automountServiceAccountToken": false}'
```

Store a copy of `ENCRYPTION_KEY` in a secrets manager, then delete the directory (`rm -r "${dir}"`). A database backup cannot be decrypted without the key. For the FIPS 140-3 image (Enterprise, license must include FIPS), set `infisical.image.repository: infisical/infisical-fips` in the values file in Step 4.

`INSTANCE_SETUP_TOKEN` closes the window before the first administrator exists: bootstrap requires it (Step 6). `ALLOW_INTERNAL_IP_CONNECTIONS=false` keeps Infisical from connecting to private addresses. With an Enterprise license, Kubernetes Auth reviews tokens through the Infisical Gateway ([Step 4](4_WORKLOAD_INTEGRATIONS.md)), so the setting stays off. Without a license, Kubernetes Auth calls the TokenReview API at `kubernetes.default.svc`, which needs `ALLOW_INTERNAL_IP_CONNECTIONS=true`.

### 4. Install the chart

Edit `manifests/infisical-values.yaml`: set the storage class and generate the PostgreSQL and Redis passwords with `openssl rand -hex 24`. Use hex: the chart builds the database URL without escaping, so `/`, `+`, or `@` in a password breaks it.

```bash
helm repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/
helm repo update
helm upgrade --install infisical infisical-helm-charts/infisical-standalone \
  --version 1.12.14 --namespace infisical -f manifests/infisical-values.yaml
kubectl apply -f manifests/infisical-network-policy.yaml
```

The values also turn off the bundled PostgreSQL and Redis charts' own NetworkPolicies. Those admit connections from any pod, and NetworkPolicies add up, so they would cancel `infisical-network-policy.yaml`, which admits only Infisical.

The chart puts the PostgreSQL and Redis passwords in the Infisical Deployment's environment as plain values. Limit `get` on Deployments and Pods in the `infisical` namespace to administrators.

### 5. Add probes and a preStop delay

The chart defines a readiness probe only. Add startup and liveness probes so Kubernetes restarts a pod that stops responding, and a 10-second `preStop` delay so a terminating pod keeps serving until it has left the Service endpoints. Without the delay, some requests fail during a rolling upgrade. Wait for the first rollout, which runs the database migrations, before patching.

```bash
kubectl -n infisical rollout status deploy/infisical-infisical-standalone-infisical
kubectl -n infisical patch deploy infisical-infisical-standalone-infisical \
  --type=json --patch-file manifests/infisical-probes-patch.yaml
kubectl -n infisical rollout status deploy/infisical-infisical-standalone-infisical
```

### 6. Create the first administrator

Bootstrap before Infisical is reachable through the ingress, through a port-forward so the password stays on your machine:

```bash
kubectl -n infisical port-forward svc/infisical-infisical-standalone-infisical 8080:8080 >/dev/null &
until curl -sf http://127.0.0.1:8080/api/status >/dev/null; do sleep 1; done
curl -s -X POST http://127.0.0.1:8080/api/v1/admin/bootstrap -H 'Content-Type: application/json' --data-binary @- <<'JSON'
{"email":"admin@example.com","password":"<password>","organization":"example-org","setupToken":"<INSTANCE_SETUP_TOKEN>"}
JSON
kill %1
```

The response contains an instance-admin token. Store it in a secrets manager, and revoke it once setup is complete.

### 7. Expose Infisical over HTTPS

Edit `manifests/infisical-ingress.yaml`: set the hostname and your `ClusterIssuer`. The certificate also covers Envoy's in-cluster name, `envoy.tanzu-system-ingress.svc.cluster.local`, which the workload integrations use.

```bash
kubectl apply -f manifests/infisical-ingress.yaml
kubectl -n infisical wait certificate/infisical-tls --for=condition=Ready
kubectl -n infisical get ingress infisical
```

The Ingress reports the address of Envoy's load balancer. Create a DNS record for `infisical.example.com` that points to it.

### 8. Verify

```bash
kubectl -n infisical get pods -o wide
curl -s https://infisical.example.com/api/status
```

Expected: three `infisical-infisical-standalone-infisical` pods on three different nodes, `postgresql-0` and `redis-master-0` `Running`, and `/api/status` answering over HTTPS with the certificate from your issuer.

Continue with [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md).
