# Scripts

Automation for Steps 3 to 5 of the deployment guide. Run them through the `Makefile` at the repository root. Each script can be run again after a failure and resumes where it stopped. State is tied to one cluster: the scripts refuse to reuse a state directory against a different cluster.

## Configuration

```bash
cp config.env.example config.env
```

| Setting | Purpose |
|---|---|
| `KUBE_CONTEXT` | kubectl context of the VKS cluster |
| `STORAGE_CLASS` | StorageClass for persistent volumes (empty uses the cluster default) |
| `INFISICAL_HOSTNAME` | Hostname for the Infisical UI and API |
| `INSTALL_PROFILE` | `default` (Option A) or `production` (Option B) |
| `INFISICAL_FIPS` | `true` to use the FIPS image (Enterprise license with FIPS required). Default `false` |
| `BUNDLED_PERSISTENCE` | Option A: `false` runs the bundled PostgreSQL and Redis without volumes (data lost on restart). Default `true` |
| `INGRESS_MODE`, `INGRESS_CLASS`, `INGRESS_SERVICE` | How Infisical is published. Default: a Kubernetes Ingress through the VKS Contour add-on (`tanzu-system-ingress/envoy`). `INGRESS_MODE="gateway"` uses Gateway API instead (`GATEWAY_CLASS`, or an Envoy Gateway the kit installs) |
| `STORAGE_PROVISIONER` | `vsphere` (default) or `local-path`, for clusters where vSphere volumes cannot be provisioned |
| `REDIS_TLS` | Option B: TLS to Redis. Default `false`; see the Redis note in Option B |
| `SUPERVISOR_CONTEXT`, `VKS_CLUSTER_NAME`, `VKS_CLUSTER_NAMESPACE` | Optional. Lets `preflight.sh` save the cluster's Cluster API manifest |
| `MIRROR_REGISTRY` | Optional private registry that holds the images, for example Harbor |

Set the license in the environment, or point `INFISICAL_LICENSE_KEY_FILE` at a private file (mode 600) that holds it. Never write the key in `config.env`:

```bash
export INFISICAL_LICENSE_KEY=<license-key>
```

## Scripts

| Script | Make target | What it does |
|---|---|---|
| `preflight.sh` | `make preflight` | Records the Kubernetes release, node OS and kernel, storage classes, VKS add-ons, the default Pod Security level, and outbound access |
| `platform.sh` | `make platform` | Both: namespaces, lab CA, Infisical's certificate, NetworkPolicies, and local-path storage when set. Option B also: CloudNativePG, Redis Sentinel |
| `install.sh` | `make install` | Creates `infisical-secrets`, installs the chart, adds probes and a PodDisruptionBudget, bootstraps the instance with the setup token, then publishes the Ingress |
| `configure.sh` | `make configure` | Creates projects, the Infisical Gateway token reviewer (with a license), machine identities with Kubernetes Auth, and the private CA through the Infisical API |
| `integrations.sh` | `make integrations` | Deploys the Secrets Operator, Agent Injector, CSI provider, and PKI Issuer with example workloads |
| `validate.sh` | `make validate` | Runs the tests described in [5_VALIDATION.md](../5_VALIDATION.md). Exits non-zero if any test fails |
| `report.sh` | `make report` | Writes `$STATE_DIR/evidence/ra-evidence.md` for the current run |


## State and evidence

Generated credentials, a copy of `ENCRYPTION_KEY`, and test evidence are written to `STATE_DIR` (default `~/.vks-validation`, mode 700). Move the key into a secrets manager and delete the directory when you are done. Secrets are passed to `kubectl` and `curl` on stdin or in private files, not on the command line.

`make preflight` starts a new run and moves earlier results to `evidence/previous/`, so the report only shows results from the current run.

When `install.sh` has to change a documented step for VKS, it records the change in `evidence/deltas.tsv`, and the report lists it.

