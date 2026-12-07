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
| SRV-05 | UI and API served over HTTPS through the Gateway, certificate verified against the issuing CA |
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
| ISO-05, ISO-06 | NetworkPolicies block namespaces that are not Infisical clients (Option B) |

### Availability and lifecycle

A probe pod reads a secret twice a second with Kubernetes Auth during each test and reports failed reads and the longest outage. Every test needs successful reads before and after the fault.

| ID | Check |
|---|---|
| HA-01 | A ready Infisical pod is deleted: no failed reads |
| HA-02 | The PostgreSQL primary is deleted (Option B) |
| HA-03 | The Redis master is deleted (Option B) |
| HA-04 | A worker node is drained, and no Infisical pod remains on it (Option B) |
| UPG-01 | Rolling upgrade to a newer version: every pod runs the new image, no failed reads |
| DR-01 | A database backup restored into a new PostgreSQL cluster, with the original `ENCRYPTION_KEY`, returns the same secrets and identities (Option B) |

### Audit

| ID | Check |
|---|---|
| AUD-01 | A secret read by a machine identity appears in the audit log, attributed to that identity (Enterprise license) |
| AUD-02 | Audit events stream to an external HTTP collector, which stands in for a SIEM (Enterprise license) |

## Results

Results from the validation environment are being re-run with this version of the kit and will be published here.
