# Infisical on vSphere Kubernetes Service (VKS)

Install Infisical on VMware vSphere Kubernetes Service (VKS) by following Infisical's documented steps, connect workloads to it, and validate the result. The changes VKS needs to the documented steps are called out as **VKS deltas**.

The repository has two parts:

1. **The documented install** (Option 1), written as commands you can run by hand. This is the reference architecture's install path.
2. **Validation scripts** that automate the same install, connect four kinds of workloads, run the validation tests, and produce the evidence tables for the reference architecture.

This documentation and all accompanying scripts and manifests are provided **"AS IS" WITHOUT WARRANTY OF ANY KIND**, express or implied. Test in a non-production environment first.

## Test environment

| Component | Version |
|---|---|
| vSphere Kubernetes Service | Recorded by `00-preflight.sh` in `evidence/vks-packages.txt` |
| Kubernetes | Recorded in `evidence/node-facts.txt` |
| Infisical (`infisical-standalone` chart) | 1.12.6 (app v0.167.16) |
| Infisical Secrets Operator | 0.11.19 |
| Infisical Agent Injector | 0.1.13 |
| Infisical CSI provider / Secrets Store CSI driver | 0.2.4 / 1.6.2 |
| Infisical PKI Issuer | 1.1.0 (image v1.1.0) |
| cert-manager | The VKS-provided version, or 1.18 when none is installed |

## Prerequisites

- A VKS workload cluster and a kubeconfig context for it.
- `kubectl`, `helm` 3.14 or later, `jq`, `openssl`, `curl`.
- cert-manager on the cluster, for the PKI Issuer. On VKS, install the cert-manager add-on that your environment provides.
- A load balancer for `type: LoadBalancer` services (NSX or Avi on VKS).
- Optional: an Infisical Enterprise license key, for audit logs, audit log streaming, and the FIPS image.

## Option 1: documented install

These are the steps from Infisical's [Kubernetes Helm self-hosting guide](https://infisical.com/docs/self-hosting/deployment-options/kubernetes-helm), with the VKS deltas inline.

### 1. Namespace

```bash
kubectl create namespace infisical
```

> **VKS delta DLT-01.** VKS enforces the `restricted` Pod Security level by default. The chart's bundled ingress-nginx runs an admission Job and a controller that `restricted` rejects, so `helm install` waits on the Job until it times out. Label the namespace `baseline` before installing:
>
> ```bash
> kubectl label namespace infisical pod-security.kubernetes.io/enforce=baseline --overwrite
> ```
>
> Infisical's own pods meet `restricted`. Only the bundled ingress-nginx needs `baseline`. To keep the namespace at `restricted`, disable the bundled ingress (`ingress.nginx.enabled=false`) and expose Infisical through a `LoadBalancer` Service or your own ingress.

### 2. Root secrets

```bash
kubectl -n infisical create secret generic infisical-secrets \
  --from-literal=ENCRYPTION_KEY="$(openssl rand -hex 16)" \
  --from-literal=AUTH_SECRET="$(openssl rand -base64 32)" \
  --from-literal=SITE_URL="http://infisical.example.com"
```

Store `ENCRYPTION_KEY` outside the cluster as well. A database backup cannot be decrypted without it.

> For the FIPS image (`infisical/infisical-fips`, Enterprise), generate `ENCRYPTION_KEY` with `openssl rand -base64 32`. FIPS mode requires a 256-bit key. Add `LICENSE_KEY` to the Secret; the FIPS image does not start without a license that includes FIPS.

### 3. Install the chart

```bash
helm repo add infisical-helm-charts https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/
helm repo update
```

Create `values.yaml`:

```yaml
infisical:
  image:
    repository: infisical/infisical
    tag: "v0.167.16"
  kubeSecretRef: infisical-secrets
ingress:
  enabled: true
  hostName: infisical.example.com
postgresql:
  auth:
    password: "<generate a password>"
redis:
  auth:
    password: "<generate a password>"
```

```bash
helm upgrade --install infisical infisical-helm-charts/infisical-standalone \
  --version 1.12.6 --namespace infisical -f values.yaml
```

> **VKS delta DLT-02.** The chart defines only a readiness probe, so a pod that hangs at startup is never restarted. Add startup and liveness probes:
>
> ```bash
> kubectl -n infisical patch deploy infisical-infisical-standalone-infisical --type=json -p='[
>   {"op":"add","path":"/spec/template/spec/containers/0/startupProbe","value":{"httpGet":{"path":"/api/status","port":8080},"periodSeconds":10,"failureThreshold":60,"timeoutSeconds":5}},
>   {"op":"add","path":"/spec/template/spec/containers/0/livenessProbe","value":{"httpGet":{"path":"/api/status","port":8080},"periodSeconds":20,"failureThreshold":6,"timeoutSeconds":5}}
> ]'
> ```

### 4. Reach the UI

```bash
kubectl -n infisical rollout status deploy/infisical-infisical-standalone-infisical
kubectl -n infisical get svc -l app.kubernetes.io/name=ingress-nginx
```

Point `infisical.example.com` at the `EXTERNAL-IP` of the ingress-nginx controller and open it in a browser to create the first admin account. Alternatively, bootstrap over the API:

```bash
curl -X POST http://infisical.example.com/api/v1/admin/bootstrap \
  -H 'Content-Type: application/json' \
  -d '{"email":"admin@example.com","password":"<password>","organization":"example-org"}'
```

### 5. Connect workloads

Each integration follows its own documentation page. `40-integrations.sh` runs every one of them end to end.

| Integration | Docs | VKS notes |
|---|---|---|
| Kubernetes Auth (machine identities) | [Kubernetes Auth](https://infisical.com/docs/documentation/platform/identities/kubernetes-auth) | Use a dedicated token-reviewer service account bound to `system:auth-delegator`. Workload service accounts then need no cluster permissions, and their tokens can be bound to the `infisical` audience. |
| Secrets Operator | [Operator](https://infisical.com/docs/integrations/platforms/kubernetes/overview) | Runs under `restricted` |
| Agent Injector | [Injector](https://infisical.com/docs/integrations/platforms/kubernetes-injector) | **VKS delta DLT-03.** The injector controller needs a `baseline` namespace. Set the annotation `org.infisical.com/agent-set-security-context: "true"` so injected containers meet `restricted`. The agent's polling interval minimum is 60s. |
| Secrets Store CSI | [CSI](https://infisical.com/docs/integrations/platforms/kubernetes-csi) | The driver and provider use hostPath and run in `kube-system`. Consuming pods run under `restricted`. |
| PKI Issuer for cert-manager | [Issuer](https://infisical.com/docs/documentation/platform/pki/guides/applications/k8s-cert-manager-issuer) | **VKS delta DLT-04.** Pin the image tag (the chart defaults to `latest`) and set `controllerManager.podSecurityContext.seccompProfile.type=RuntimeDefault` to run under `restricted`. |

## Option 2: production layout

Set `INSTALL_PROFILE="enterprise"` to replace the bundled data stores and ingress with a production layout:

- PostgreSQL: CloudNativePG, 3 instances, verified TLS, a read-replica pool, and a separate audit-log database.
- Redis: 3 nodes with Sentinel.
- Ingress: Gateway API (Envoy Gateway, or an existing GatewayClass), with TLS from a cert-manager CA.
- Default-deny NetworkPolicies.
- Infisical spread across zones, with a PodDisruptionBudget. The spread uses `nodeTaintsPolicy: Honor` so the tainted control plane doesn't block rolling upgrades.

The production profile also runs the failover and restore tests (HA-02 to HA-04, DR-01).

## Automated validation

```bash
git clone https://github.com/Infisical/vks-reference-architecture.git
cd vks-reference-architecture
cp config.env.example config.env    # set KUBE_CONTEXT, STORAGE_CLASS, INFISICAL_HOSTNAME
export INFISICAL_LICENSE_KEY=...    # optional; never written to disk by the scripts
./run-all.sh
```

| Stage | Script | What it does |
|---|---|---|
| Preflight | `00-preflight.sh` | Records the Kubernetes release, node OS and kernel, storage classes, VKS packages, Pod Security defaults, and outbound access. With `SUPERVISOR_CONTEXT` set, saves the Cluster API manifest. |
| Mirror | `05-mirror.sh` | Lists every image, and copies them to `MIRROR_REGISTRY` for air-gapped clusters |
| Platform | `10-platform.sh` | Option 1: namespaces. Option 2: the production data tier and ingress |
| Infisical | `20-infisical.sh` | Installs and bootstraps Infisical, recording VKS deltas |
| Configure | `30-configure.sh` | Two tenant projects, Kubernetes Auth identities, and a private CA, all through the API |
| Integrations | `40-integrations.sh` | Secrets Operator, Agent Injector, CSI provider, PKI Issuer |
| Tests | `50-tests.sh` | Rotation, isolation, availability, upgrade, audit, Pod Security posture |
| Report | `90-report.sh` | Writes `evidence/ra-evidence.md` with the reference architecture tables |

Each stage can be re-run. Resume from a stage with `./run-all.sh 30-configure`.

### Test matrix

| ID | What it checks |
|---|---|
| SRV-01..05 | FIPS mode (when enabled), replicas ready, replica spread, license active, reachable through ingress |
| OP-01..02 | Operator syncs secrets; the app starts with them under `restricted` |
| INJ-00..02 | Injector controller's Pod Security level; sidecar renders secrets to a file; no Kubernetes Secret created |
| CSI-01 | Mounted file matches the value in Infisical |
| PKI-01 | cert-manager issues a certificate from Infisical's private CA |
| ROT-01..04 | A rotated secret reaches the Secret, a restarted Deployment, the CSI file, and the agent file, with timings |
| ISO-01..06 | Cross-tenant login, wrong token audience, cross-project read, and viewer write are all refused; NetworkPolicies (Option 2) |
| HA-01..04 | Continuous authenticated reads while an Infisical pod, the Postgres primary, the Redis master, and a node fail (Postgres, Redis, and node failures need Option 2) |
| UPG-01 | Rolling upgrade with no failed reads |
| DR-01 | A backup restored into a new cluster decrypts with the stored `ENCRYPTION_KEY` (Option 2) |
| AUD-01..02 | Reads by machine identities are in the audit log; events stream to an HTTP collector (Enterprise license) |
| PSA-01 | Pod Security level of every namespace used |

### Local dry run

`kind/` builds a local cluster that behaves like VKS: `restricted` Pod Security by default, a tainted control plane, and three workers in three zones.

```bash
./kind/up.sh
# config.env: KUBE_CONTEXT="kind-vks-dryrun", PLATFORM="kind", INFISICAL_REPLICAS="2"
./run-all.sh
./kind/down.sh
```

## Teardown

```bash
./99-teardown.sh                 # removes everything the scripts installed; keeps STATE_DIR
./99-teardown.sh --purge-state   # also deletes generated credentials, the stored keys, and evidence
```

## Security notes

- `STATE_DIR` (default `~/.vks-validation`, mode 700) holds the generated admin password, the bootstrap token, and a copy of `ENCRYPTION_KEY`. Move the key into a secrets store and delete the directory when you're done.
- The scripts set `ALLOW_INTERNAL_IP_CONNECTIONS` and `AUDIT_LOG_STREAM_ALLOW_INTERNAL_IP` so the in-cluster audit collector used in testing works. Leave them unset in production unless your SIEM or identity provider uses private addresses.
- The bootstrap token belongs to an instance-admin identity. Revoke it once setup is complete.
