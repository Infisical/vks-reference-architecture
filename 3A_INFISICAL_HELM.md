# Infisical Deployment - Option A - Helm with bundled PostgreSQL and Redis

Install Infisical with the `infisical-standalone` Helm chart, following [Infisical's Kubernetes Helm guide](https://infisical.com/docs/self-hosting/deployment-options/kubernetes-helm). The chart deploys Infisical, PostgreSQL, Redis, and an ingress-nginx controller. For a production layout with highly available data stores, see [Option B](3B_INFISICAL_PRODUCTION.md).

## Versions
* `infisical-standalone` Helm chart 1.12.6 (Infisical v0.167.16)

## Requirements
* The VKS cluster from [Step 2](2_VKS_DEPLOYMENT.md)
* A DNS name for Infisical, for example `infisical.example.com`
* Optional: an Infisical Enterprise license key

## Deployment Procedure

### 1. Create the namespace

```bash
kubectl apply -f manifests/infisical-namespace.yaml
```

The namespace enforces the `baseline` Pod Security level, which is also the VKS default. The chart's bundled ingress-nginx controller and its admission job require `baseline`. If you enforce `restricted`, they are rejected and `helm install` stops while waiting for the admission job. Infisical, PostgreSQL, and Redis meet `restricted`. To enforce `restricted`, set `ingress.nginx.enabled: false` in the values file and expose Infisical through a `LoadBalancer` Service or an existing ingress controller, such as the Contour add-on.

### 2. Create the root secrets

```bash
kubectl -n infisical create secret generic infisical-secrets \
  --from-literal=ENCRYPTION_KEY="$(openssl rand -hex 16)" \
  --from-literal=AUTH_SECRET="$(openssl rand -base64 32)" \
  --from-literal=SITE_URL="http://infisical.example.com"
```

Keep a copy of `ENCRYPTION_KEY` outside the cluster. A database backup cannot be decrypted without it.

For an Enterprise license, add `--from-literal=LICENSE_KEY=<license-key>`.

For the FIPS 140-3 image (Enterprise), generate the key with `openssl rand -base64 32` (FIPS mode requires a 256-bit key) and set `infisical.image.repository: infisical/infisical-fips`. The FIPS image requires a license that includes FIPS.

### 3. Install the chart

Edit `manifests/infisical-values.yaml`: set `ingress.hostName` and generate the PostgreSQL and Redis passwords.

```bash
helm repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/
helm repo update
helm upgrade --install infisical infisical-helm-charts/infisical-standalone \
  --version 1.12.6 --namespace infisical -f manifests/infisical-values.yaml
```

### 4. Add startup and liveness probes

The chart defines a readiness probe only. Add startup and liveness probes so Kubernetes restarts a pod that stops responding:

```bash
kubectl -n infisical patch deploy infisical-infisical-standalone-infisical \
  --type=json --patch-file manifests/infisical-probes-patch.yaml
kubectl -n infisical rollout status deploy/infisical-infisical-standalone-infisical
```

### 5. Verify

```bash
kubectl -n infisical get pods
kubectl -n infisical get svc -l app.kubernetes.io/name=ingress-nginx
```

Expected: three `infisical-infisical-standalone-infisical` pods, `postgresql-0`, `redis-master-0`, and the ingress-nginx controller are `Running`. The controller Service has an `EXTERNAL-IP` from the VKS load balancer.

Create a DNS record for `infisical.example.com` that points to the `EXTERNAL-IP`, then check the API:

```bash
curl -s http://infisical.example.com/api/status
```

### 6. Create the first administrator

Open `http://infisical.example.com` and create the administrator account, or bootstrap over the API:

```bash
curl -s -X POST http://infisical.example.com/api/v1/admin/bootstrap \
  -H 'Content-Type: application/json' \
  -d '{"email":"admin@example.com","password":"<password>","organization":"example-org"}'
```

The response contains an instance-admin token. Store it in a secrets manager, and revoke it once setup is complete.

Continue with [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md).
