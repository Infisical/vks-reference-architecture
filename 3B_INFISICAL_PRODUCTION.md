# Infisical Deployment - Option B - Production layout

Option B replaces the chart's bundled data stores and ingress with components sized for production. The scripts in `scripts/` deploy this layout when `INSTALL_PROFILE="production"` is set in `config.env`.

## Architecture

| Layer | Component | Configuration |
|---|---|---|
| Ingress | Gateway API (Envoy Gateway, or an existing GatewayClass such as the Contour Supervisor Service) | HTTPS with a certificate from a cert-manager CA |
| Application | Infisical, 3 replicas | Spread across zones and nodes, PodDisruptionBudget (`maxUnavailable: 1`), startup and liveness probes |
| Database | PostgreSQL 17 on CloudNativePG, 3 instances | Verified TLS (`sslmode=verify-full`), read-replica pool, separate audit-log database |
| Cache and queues | Redis, 3 nodes with Sentinel | Password authentication |
| Network | Default-deny NetworkPolicies | The Infisical API accepts traffic only from namespaces labeled `infisical.com/client=true` |

All Infisical, database, and cache pods run under the `restricted` Pod Security level.

## Deployment Procedure

### 1. Configure

```bash
cp config.env.example config.env
```

Set `KUBE_CONTEXT`, `STORAGE_CLASS`, `INFISICAL_HOSTNAME`, and `INSTALL_PROFILE="production"`. To use the Contour Supervisor Service instead of Envoy Gateway, set `GATEWAY_CLASS` to its GatewayClass name.

### 2. Deploy the platform and Infisical

```bash
make platform
make install
```

`make platform` installs the CloudNativePG operator and a 3-instance PostgreSQL cluster, Redis with Sentinel, the Gateway, and the NetworkPolicies. `make install` creates the `infisical-secrets` Secret with the database, read-replica, audit-database, and Sentinel settings, installs `infisical-standalone` with its bundled data stores disabled, and bootstraps the instance.

### 3. Values reference

The Infisical settings this layout adds to the chart values:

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
ingress:
  enabled: false
  nginx: {enabled: false}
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
* Back up `ENCRYPTION_KEY` with the database backups. Restores were validated with `pg_dump` into a new CloudNativePG cluster and the original key (test DR-01).

Continue with [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md).
