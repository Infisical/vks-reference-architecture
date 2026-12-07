# Validation

`make validate` runs the tests below against the deployment from Steps 3 and 4. Each test records PASS, FAIL, or SKIP with details in `evidence/results.tsv`, and `make report` turns the results into `evidence/ra-evidence.md`.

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
| SRV-03 | Replicas spread across nodes |
| SRV-04 | Enterprise license active (when a license is set) |
| SRV-05 | UI and API reachable through the ingress |
| PSA-01 | Pod Security level of every namespace in use |

### Workload integrations

| ID | Check |
|---|---|
| OP-01, OP-02 | The Secrets Operator syncs the project into a Kubernetes Secret, and the workload starts with it under `restricted` |
| INJ-00 | Pod Security level the Agent Injector controller needs |
| INJ-01, INJ-02 | The agent sidecar renders the secrets to a file, and no Kubernetes Secret holds them |
| CSI-01 | The CSI-mounted file matches the value stored in Infisical |
| PKI-01 | cert-manager issues a certificate from Infisical's private CA |

### Secret rotation

A secret is changed in Infisical, and the time until each delivery path reflects it is recorded.

| ID | Check |
|---|---|
| ROT-01 | The Operator updates the Kubernetes Secret |
| ROT-02 | The Deployment restarts and its new pods have the new value |
| ROT-03 | The CSI-mounted file updates without a pod restart |
| ROT-04 | The agent-rendered file updates without a pod restart |

### Access control and isolation

| ID | Check |
|---|---|
| ISO-01 | A service account from another namespace cannot log in as a team's identity |
| ISO-02 | A token without the `infisical` audience is refused |
| ISO-03 | One team's identity cannot read another team's project |
| ISO-04 | A Viewer identity cannot change its own project's secrets |
| ISO-05, ISO-06 | NetworkPolicies block namespaces that are not Infisical clients (Option B) |

### Availability and lifecycle

A probe pod reads a secret twice a second with Kubernetes Auth during each test and reports failed reads and the longest outage.

| ID | Check |
|---|---|
| HA-01 | An Infisical pod is deleted |
| HA-02 | The PostgreSQL primary is deleted (Option B) |
| HA-03 | The Redis master is deleted (Option B) |
| HA-04 | A worker node is drained (Option B) |
| UPG-01 | Rolling upgrade of Infisical to a newer version |
| DR-01 | A database backup restored into a new PostgreSQL cluster decrypts with the original `ENCRYPTION_KEY` (Option B) |

### Audit

| ID | Check |
|---|---|
| AUD-01 | Secret reads by machine identities appear in the audit log, with the Kubernetes namespace and service account of the caller (Enterprise license) |
| AUD-02 | Audit events stream to an external HTTP collector, which stands in for a SIEM (Enterprise license) |

## Results

Validated on December 6, 2026 in the Broadcom VKS validation lab with Option A (`make all`, default profile, no license).

### Environment

| Component | Version |
|---|---|
| VMware Cloud Foundation | 9.1.1 |
| vSphere Kubernetes Service | 3.8 (cluster class `builtin-generic-v3.8.0`) |
| Kubernetes | v1.36.4+vmware.2 |
| Cluster | 1 control plane node, 3 workers (`best-effort-medium`), storage class `wcp-storage` |
| cert-manager | VKS add-on |
| Infisical | `infisical-standalone` chart 1.12.6, Infisical v0.167.16, upgraded to v0.167.17 in UPG-01 |
| Integrations | Secrets Operator 0.11.19, Agent Injector 0.1.13, CSI provider 0.2.4 with Secrets Store CSI driver 1.6.2, PKI Issuer 1.1.0 |

### Outcome

| ID | Result | Detail |
|---|---|---|
| SRV-01 | Not run | Standard image used |
| SRV-02 | PASS | 3 of 3 Infisical replicas ready |
| SRV-03 | PASS | Replicas on 3 different nodes |
| SRV-04 | Not run | No license set |
| SRV-05 | PASS | UI and API reachable through the bundled ingress-nginx |
| OP-01, OP-02 | PASS | Operator synced the project into a Secret; the workload started with it under `restricted` |
| INJ-00 | PASS | Injector controller runs at `baseline`, as documented |
| INJ-01, INJ-02 | PASS | Sidecar rendered the secrets to `/infisical/secrets`; no Kubernetes Secret holds them |
| CSI-01 | PASS | CSI-mounted file matches the value in Infisical |
| PKI-01 | PASS | cert-manager issued `payments-api-tls` from Infisical's private CA |
| ROT-01 | PASS | Kubernetes Secret updated in 29 s |
| ROT-02 | PASS | Deployment restarted; new pods have the new value |
| ROT-03 | PASS | CSI file updated in place in 41 s |
| ROT-04 | PASS | Agent file updated in place in 2 s |
| ISO-01 | PASS | Service account from another namespace refused (HTTP 401) |
| ISO-02 | PASS | Token without the `infisical` audience refused (HTTP 401) |
| ISO-03 | PASS | Cross-team read refused (HTTP 403) |
| ISO-04 | PASS | Viewer write refused (HTTP 403) |
| HA-01 | PASS | Infisical pod deleted: 95 reads, 0 failed |
| UPG-01 | PASS | Rolling upgrade v0.167.16 to v0.167.17: 268 reads, 0 failed |
| PSA-01 | PASS | `infisical` and `infisical-injector` at `baseline`; Operator, PKI Issuer, and workload namespaces at `restricted` |
| ISO-05, ISO-06, HA-02 to HA-04, DR-01 | Not run | Option B tests |
| AUD-01, AUD-02 | Not run | Require an Enterprise license |

PSA-01 and INJ-00 are shown with the current check. The lab run used an earlier version that reported the documented `baseline` namespaces as failures.

### Notes from the lab

* The lab's Supervisor could not provision persistent volumes in the workload cluster (its storage quota webhook was unavailable), so PostgreSQL and Redis ran without volumes (`BUNDLED_PERSISTENCE="false"`). Use persistent volumes in any real deployment.
* The lab assigned no external address to the ingress-nginx `LoadBalancer` Service, so SRV-05 reached the ingress controller through a port-forward.
