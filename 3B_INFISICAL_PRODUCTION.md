# Infisical Deployment - Option B - Production layout

Option B replaces the chart's bundled data stores with highly available ones and adds NetworkPolicies. The scripts in `scripts/` deploy this layout when `INSTALL_PROFILE="production"` is set in `config.env`.

> **Status:** Option B has been exercised on a local kind cluster that mimics VKS (`hack/kind/`). It has not yet been run on VKS; the published results in [Step 5](5_VALIDATION.md) cover Option A.

## Architecture

| Layer | Component | Configuration |
|---|---|---|
| Ingress | Gateway API (Envoy Gateway, or another controller running in the workload cluster), as in Option A | HTTPS with a certificate from a cert-manager CA |
| Application | Infisical, 3 replicas | Spread across zones and nodes, PodDisruptionBudget (`maxUnavailable: 1`), startup and liveness probes, preStop delay |
| Database | PostgreSQL 17 on CloudNativePG, 3 instances | Verified TLS (`sslmode=verify-full`), read-replica pool, separate audit-log database |
| Cache and queues | Redis, 3 nodes with Sentinel | Password authentication |
| Network | Default-deny NetworkPolicies | The Infisical API accepts traffic only from namespaces labeled `infisical.com/client=true` |

All Infisical, database, and cache pods run under the `restricted` Pod Security level.

## Deployment Procedure

### 1. Configure

```bash
cp config.env.example config.env
```

Set `KUBE_CONTEXT`, `STORAGE_CLASS`, `INFISICAL_HOSTNAME`, and `INSTALL_PROFILE="production"`. To use a Gateway API controller already installed in the workload cluster instead of Envoy Gateway, set `GATEWAY_CLASS` to its GatewayClass and `GATEWAY_CONTROLLER_NAMESPACE` to the namespace its proxies run in (the NetworkPolicy admits traffic from there). A Gateway API controller installed as a Supervisor Service is not available inside the workload cluster.

### 2. Deploy the platform and Infisical

```bash
make platform
make install
```

`make platform` installs the CloudNativePG operator and a 3-instance PostgreSQL cluster, Redis with Sentinel, the Gateway, and the NetworkPolicies. `make install` creates the `infisical-secrets` Secret with the database, read-replica, audit-database, and Sentinel settings, installs `infisical-standalone` with its bundled data stores disabled, and bootstraps the instance.

### 3. Values reference

The settings this layout changes from Option A's values (`manifests/infisical-values.yaml`), which already disable the bundled ingress-nginx:

```yaml
infisical:
  replicaCount: 3
  topologySpreadConstraints:
    - maxSkew: 1
      topologyKey: topology.kubernetes.io/zone
      whenUnsatisfiable: ScheduleAnyway
      nodeTaintsPolicy: Honor
      matchLabelKeys: [pod-template-hash]
      labelSelector: {matchLabels: {component: infisical}}
    - maxSkew: 1
      topologyKey: kubernetes.io/hostname
      whenUnsatisfiable: DoNotSchedule
      nodeTaintsPolicy: Honor
      matchLabelKeys: [pod-template-hash]
      labelSelector: {matchLabels: {component: infisical}}
postgresql: {enabled: false}
redis: {enabled: false}
```

`nodeTaintsPolicy: Honor` keeps the tainted control-plane nodes out of the spread calculation. Without it, the surge pod of a rolling upgrade cannot be scheduled on a cluster with a tainted control plane, and the upgrade stalls.

The `infisical-secrets` Secret for this layout sets these keys in addition to those in Option A:

| Key | Value |
|---|---|
| `DB_CONNECTION_URI` | The CloudNativePG read-write service, `sslmode=verify-full` |
| `DB_ROOT_CERT` | The CloudNativePG CA, base64-encoded |
| `DB_READ_REPLICAS` | JSON list with the read-only service |
| `AUDIT_LOGS_DB_CONNECTION_URI`, `AUDIT_LOGS_DB_ROOT_CERT` | The audit-log database |
| `REDIS_SENTINEL_HOSTS`, `REDIS_SENTINEL_MASTER_NAME`, `REDIS_PASSWORD`, `REDIS_SENTINEL_PASSWORD` | The Sentinel endpoints and credentials |

## Operations notes
* After repeated failovers in a short window, a CloudNativePG replica can stop with `requested timeline is not a child of this server's history`. Delete the replica's PVC and pod; CloudNativePG re-clones it from the primary.
* Back up `ENCRYPTION_KEY` with the database backups. Test DR-01 restores a `pg_dump` backup into a new CloudNativePG cluster and checks that a new Infisical instance with the original key returns the same secrets and identities. The audit-log database (`infisical_audit`) is backed up separately.

Continue with [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md).
