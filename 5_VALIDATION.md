# Validation

`make validate` runs the tests below against a deployment created by `make install`, `make configure`, and `make integrations` (it reads the IDs those scripts save). Each test records PASS, FAIL, or SKIP with details in `$STATE_DIR/evidence/results.tsv`, `make report` turns the current run's results into `$STATE_DIR/evidence/ra-evidence.md`, and `make validate` exits non-zero if any test fails.

```bash
make validate                 # all tests
make validate TESTS="ROT ISO" # selected groups
make report
```

## Tests

### Deployment

| ID | Check |
|---|---|
| SRV-01 | FIPS mode reported by the server (when the FIPS image is used) |
| SRV-02 | All Infisical replicas ready |
| SRV-03 | One replica per node, up to the number of schedulable workers |
| SRV-04 | Enterprise license active (when a license is set) |
| SRV-05 | UI and API served over HTTPS through the ingress (Contour), certificate verified against the issuing CA |
| PSA-01 | Every namespace the guide creates enforces its documented Pod Security level, and no running pod violates it |

### Workload integrations

| ID | Check |
|---|---|
| OP-01, OP-02 | The Secrets Operator syncs the project into a Kubernetes Secret, and the workload starts with it under `restricted` |
| INJ-00 | The Agent Injector controller is ready, and the lowest Pod Security level it runs at |
| INJ-01, INJ-02 | The agent sidecar renders the secrets to a file, and no Kubernetes Secret in the namespace holds any of the rendered values |
| CSI-01 | The CSI-mounted file matches the value stored in Infisical |
| PKI-01 | cert-manager issues a certificate from Infisical's private CA |

### Secret rotation

A secret is changed in Infisical, and every delivery path is polled together. Each time is measured from the change. The times depend on polling intervals (Operator resync, CSI remount, agent polling), so they are samples, not guarantees.

| ID | Check |
|---|---|
| ROT-01 | The Operator updates the Kubernetes Secret |
| ROT-02 | The Deployment restarts and its new pods have the new value |
| ROT-03 | The CSI-mounted file updates in the same pod |
| ROT-04 | The agent-rendered file updates in the same pod |

### Access control and isolation

Each check runs only after a control request that must succeed.

| ID | Check |
|---|---|
| ISO-01 | A service account from another namespace cannot log in as a team's identity |
| ISO-02 | A token without the `infisical` audience is refused |
| ISO-03 | One team's identity cannot read another team's project |
| ISO-04 | A Viewer identity cannot change its own project's secrets |
| ISO-06 | Control: a tenant pod reaches Infisical through the ingress over HTTPS, certificate verified |
| ISO-05 | No pod reaches the Infisical pods directly, from a tenant namespace or an unrelated one; only the ingress does (NetworkPolicy) |

### Availability and lifecycle

A probe pod reads a secret twice a second with Kubernetes Auth during each test and reports failed reads and the longest outage. Every test needs successful reads before and after the fault.

| ID | Check |
|---|---|
| HA-01 | A ready Infisical pod is deleted: no failed reads |
| HA-02, HA-02b | The PostgreSQL primary is deleted: reads recover, and writes succeed on the new primary (Option B) |
| HA-03, HA-03b | The Redis master is deleted: reads continue through the Sentinel failover, and writes succeed afterwards (Option B) |
| HA-04 | A worker node is drained, and no Infisical pod remains on it (Option B) |
| UPG-01 | Rolling upgrade to a newer version: every pod runs the new image, no failed reads |
| DR-01 | A database backup restored into a new PostgreSQL cluster, with the original `ENCRYPTION_KEY`, returns the same secrets and identities (Option B) |

### Audit

| ID | Check |
|---|---|
| AUD-01 | A secret read by a machine identity appears in the audit log, attributed to that identity (Enterprise license) |
| AUD-02 | Audit events stream to an external HTTP collector, which stands in for a SIEM (Enterprise license) |

## Results

Validated on December 13, 2026 in the Broadcom VKS validation lab with an Enterprise license: Option A (`INSTALL_PROFILE="default"`), then, after removing it, Option B (`INSTALL_PROFILE="production"`) on the same cluster.

### Environment

| Component | Version |
|---|---|
| VMware Cloud Foundation | 9.1.1 |
| vSphere Kubernetes Service | 3.8 (cluster class `builtin-generic-v3.8.0`) |
| Kubernetes | v1.36.4+vmware.2 |
| Cluster | 1 control plane node (`best-effort-medium`), 3 workers (`best-effort-large`), default Pod Security level `baseline` |
| VKS add-ons | cert-manager 1.21.2, Contour 1.33.7 (Envoy as a `LoadBalancer` Service) |
| Infisical | `infisical-standalone` chart 1.12.14, Infisical v0.167.24, upgraded to v0.167.25 by UPG-01 |
| Token review | Infisical Gateway (chart 1.6.1); `ALLOW_INTERNAL_IP_CONNECTIONS=false` |
| Integrations | Secrets Operator 0.11.22, Agent Injector 0.1.13, CSI provider 0.2.4 with Secrets Store CSI driver 1.6.2, PKI Issuer 1.2.0 |
| Option B data tier | CloudNativePG 1.31.0 (chart 0.30.0) with PostgreSQL 17.12, 3 instances; Redis 8.2.1 with Sentinel, 3 nodes (Bitnami chart 28.3.20) |

### Outcome

| ID | Option A | Option B | Detail |
|---|---|---|---|
| SRV-02 | PASS | PASS | 3 of 3 Infisical replicas ready |
| SRV-03 | PASS | PASS | One replica on each of the 3 workers |
| SRV-04 | PASS | PASS | Enterprise license active |
| SRV-05 | PASS | PASS | UI and API over HTTPS through Envoy's load balancer address, certificate verified |
| OP-01, OP-02 | PASS | PASS | Operator synced the project into a Secret; the workload started with it under `restricted` |
| INJ-00 | PASS | PASS | Injector controller ready at `baseline` (it sets no security context, so `restricted` rejects it) |
| INJ-01 | FAIL | FAIL | The agent could not verify Infisical's certificate (see notes) |
| CSI-01 | PASS | PASS | CSI-mounted file matches the value in Infisical |
| PKI-01 | PASS | PASS | cert-manager issued `payments-api-tls` from Infisical's issuing CA (two-tier: root and workload issuing CA) |
| ROT-01 | PASS | PASS | Kubernetes Secret updated 12 s (A) and 22 s (B) after the change |
| ROT-02 | PASS | PASS | Deployment rolled; new pods had the new value. Checked after ROT-04's 300 s wait, so the recorded 301 s and 302 s are upper bounds |
| ROT-03 | PASS | PASS | CSI file updated in the same pod, 76 s (A) and by the first check (B) after the change |
| ROT-04 | FAIL | FAIL | Same cause as INJ-01 |
| ISO-01 | PASS | PASS | Service account from another namespace refused (HTTP 401) |
| ISO-02 | PASS | PASS | Token without the `infisical` audience refused (HTTP 401) |
| ISO-03 | PASS | PASS | Cross-team read refused (HTTP 403) |
| ISO-04 | PASS | PASS | Viewer write refused (HTTP 403) |
| ISO-06 | PASS | PASS | Tenant pod reached Infisical through Envoy over HTTPS, certificate verified |
| ISO-05 | PASS | PASS | Direct connections to the Infisical pods from a tenant and an unrelated namespace timed out |
| HA-01 | PASS | PASS | Ready Infisical pod deleted: 92 (A) and 90 (B) reads, 0 failed |
| HA-02, HA-02b | SKIP | PASS | PostgreSQL primary deleted (`infisical-db-1` to `infisical-db-2`): 70 reads, 0 failed; writes succeeded on the new primary |
| HA-03, HA-03b | SKIP | PASS | Redis master deleted (`redis-node-2` to `redis-node-1`): 118 reads, 0 failed; writes succeeded afterwards |
| HA-04 | SKIP | SKIP | Node drain needs vSphere volumes (see notes) |
| UPG-01 | PASS | PASS | Rolling upgrade v0.167.24 to v0.167.25: 325 (A) and 194 (B) reads, 0 failed |
| DR-01 | SKIP | PASS | Encrypted backup restored into a new CloudNativePG cluster; with the escrowed `ENCRYPTION_KEY`, all 4 secrets and the identity list match |
| AUD-01 | PASS | PASS | A secret read by the payments machine identity is in the audit log, attributed to that identity |
| AUD-02 | PASS | PASS | Audit events stream to an HTTP collector (stands in for a SIEM) |
| PSA-01 | PASS | PASS | Every namespace at its documented level, no running pod violating it |
| SRV-01 | Not run | Not run | Standard image (the FIPS image needs a FIPS license and a separate install) |

Option A: 23 PASS, 4 SKIP (Option B tests), 2 FAIL. Option B: 28 PASS, 1 SKIP, 2 FAIL. Rotation times are single samples; they depend on the Operator resync interval, the CSI driver's remount cycle, and the agent's polling interval.

### Notes from the lab

* INJ-01 and ROT-04: Infisical's certificate came from the lab's private CA, and the agent (`infisical/cli`) trusts only the CAs in its image, so it failed with `x509: certificate signed by unknown authority`. The agent has no setting for a CA bundle. An earlier run (December 6), in which clients reached Infisical over plain HTTP inside the cluster, passed INJ-01, INJ-02, and ROT-04.
* The lab's Supervisor could not provision vSphere persistent volumes, so the runs used node-local volumes (`STORAGE_PROVISIONER="local-path"`). That is why HA-04 was skipped. Use vSphere volumes in any real deployment.
* Redis TLS (Option B): Infisical v0.167 connects to Redis Sentinels without TLS, so with TLS-only Sentinels it cannot start (`All sentinels are unreachable`). Option B runs Redis with password authentication, reachable only from Infisical.
* Read replicas (Option B): creating the Infisical Gateway returned `Auth method missing after create` (HTTP 401) although the Gateway was created, because Infisical read it back from a replica that had not caught up. `make configure` handles this.
* The lab's client VM sends HTTPS through a proxy; the scripts bypass it for local checks.
