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

Validated on December 6, 2026 in the Broadcom VKS validation lab with Option A (`make all`, default profile), then with an Enterprise license added to the same deployment for the license and audit tests.

### Environment

| Component | Version |
|---|---|
| VMware Cloud Foundation | 9.1.1 |
| vSphere Kubernetes Service | 3.8 (cluster class `builtin-generic-v3.8.0`) |
| Kubernetes | v1.36.4+vmware.2 |
| Cluster | 1 control plane node, 3 workers (`best-effort-medium`), storage class `wcp-storage`, default Pod Security level `baseline` |
| VKS packages | cert-manager 1.21.2, Gateway API 1.5.1 |
| Gateway | Envoy Gateway 1.8.6 |
| Infisical | `infisical-standalone` chart 1.12.6, Infisical v0.167.16 |
| Integrations | Secrets Operator 0.11.19, Agent Injector 0.1.13, CSI provider 0.2.4 with Secrets Store CSI driver 1.6.2, PKI Issuer 1.1.0 |

### Outcome

| ID | Result | Detail |
|---|---|---|
| SRV-02 | PASS | 3 of 3 Infisical replicas ready |
| SRV-03 | PASS | One replica on each of the 3 workers |
| SRV-04 | PASS | Enterprise license active |
| SRV-05 | PASS | UI and API over HTTPS through the Gateway, certificate verified; reached through a port-forward to the Gateway Service (see notes) |
| OP-01, OP-02 | PASS | Operator synced the project into a Secret; the workload started with it under `restricted` |
| INJ-00 | PASS | Injector controller ready at `baseline` (it sets no security context, so `restricted` rejects it) |
| INJ-01, INJ-02 | PASS | Sidecar rendered the secrets to `/infisical/secrets`; no Kubernetes Secret holds any rendered value |
| CSI-01 | PASS | CSI-mounted file matches the value in Infisical |
| PKI-01 | PASS | cert-manager issued `payments-api-tls` from Infisical's private CA |
| ROT-01 | PASS | Kubernetes Secret updated 28 s after the change |
| ROT-02 | PASS | Deployment rolled; new pods had the new value 63 s after the change |
| ROT-03 | PASS | CSI file updated in the same pod 63 s after the change |
| ROT-04 | PASS | Agent file updated in the same pod 31 s after the change |
| ISO-01 | PASS | Service account from another namespace refused (HTTP 401) |
| ISO-02 | PASS | Token without the `infisical` audience refused (HTTP 401) |
| ISO-03 | PASS | Cross-team read refused (HTTP 403) |
| ISO-04 | PASS | Viewer write refused (HTTP 403) |
| HA-01 | PASS | Ready Infisical pod deleted: 94 reads, 0 failed |
| UPG-01 | PASS | Rolling upgrades v0.167.17 to v0.167.18 (275 reads, 0 failed) and v0.167.18 to v0.167.19 (278 reads, 0 failed). See notes |
| PSA-01 | PASS | Every namespace at its documented level, no running pod violating it: `infisical`, `infisical-gateway`, `envoy-gateway-system`, `infisical-operator`, `infisical-pki-issuer`, and both tenant namespaces at `restricted`; `infisical-injector` at `baseline` |
| AUD-01 | PASS | A secret read by the payments machine identity is in the audit log, attributed to that identity |
| AUD-02 | PASS | Audit events stream to an HTTP collector (stands in for a SIEM) |
| SRV-01 | Not run | Standard image (the FIPS image needs a separate install) |
| ISO-05, ISO-06, HA-02 to HA-04, DR-01 | Not run | Option B tests |

Rotation times are single samples. They depend on the Operator resync interval, the CSI driver's remount cycle, and the agent's 60-second polling interval.

### Notes from the lab

* The lab's Supervisor could not provision persistent volumes (provisioning through `csi.vsphere.vmware.com` failed with an internal error, with or without an explicit storage class), so PostgreSQL and Redis ran without volumes (`BUNDLED_PERSISTENCE="false"`). Use persistent volumes in any real deployment.
* The lab's Supervisor assigned no load balancer address (`failed to ensure load balancer: conversion webhook for vmoperator.vmware.com`), so SRV-05 reached the Gateway through a port-forward to its Service. The Gateway reports `Programmed=False, AddressNotAssigned` for the same reason.
* The lab's client VM sends HTTPS through a proxy; the scripts bypass it for local checks.
* The first upgrade run (v0.167.16 to v0.167.17) failed 2 of 184 reads: a terminating pod received requests before it left the Service endpoints. The guide now adds a 10-second `preStop` delay (Step 3, probes patch). With it, two further upgrades on the same cluster had no failed reads.
