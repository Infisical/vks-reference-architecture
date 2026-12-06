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

Results from the validation environment are published with the reference architecture.
