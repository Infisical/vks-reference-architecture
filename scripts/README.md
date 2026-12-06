# Scripts

Automation for Steps 3 to 5 of the deployment guide. The scripts are idempotent: run them again after a failure and they pick up where they stopped. Run them through the `Makefile` at the repository root.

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
| `INFISICAL_FIPS` | `true` to use the FIPS image (Enterprise license with FIPS required) |
| `SUPERVISOR_CONTEXT`, `VKS_CLUSTER_NAME` | Optional. Lets `preflight.sh` save the cluster's Cluster API manifest |
| `MIRROR_REGISTRY` | Private registry for air-gapped clusters (see `mirror-images.sh`) |

Set the license in the environment, not in the file:

```bash
export INFISICAL_LICENSE_KEY=<license-key>
```

## Scripts

| Script | Make target | What it does |
|---|---|---|
| `preflight.sh` | `make preflight` | Records the Kubernetes release, node OS and kernel, storage classes, VKS add-ons, the default Pod Security level, and outbound access |
| `mirror-images.sh` | `make mirror-images` | Lists every image and copies them to `MIRROR_REGISTRY` |
| `platform.sh` | `make platform` | Option A: namespaces. Option B: CloudNativePG, Redis Sentinel, Gateway API, NetworkPolicies |
| `install.sh` | `make install` | Creates `infisical-secrets`, installs the chart, adds probes, bootstraps the instance |
| `configure.sh` | `make configure` | Creates projects, machine identities with Kubernetes Auth, and the private CA through the Infisical API |
| `integrations.sh` | `make integrations` | Deploys the Secrets Operator, Agent Injector, CSI provider, and PKI Issuer with example workloads |
| `validate.sh` | `make validate` | Runs the tests described in [5_VALIDATION.md](../5_VALIDATION.md) |
| `report.sh` | `make report` | Writes `evidence/ra-evidence.md` |
| `teardown.sh` | `make teardown` | Removes everything the scripts installed |

## State and evidence

Generated credentials, a copy of `ENCRYPTION_KEY`, and test evidence are written to `STATE_DIR` (default `~/.vks-validation`, mode 700). Move the key into a secrets manager and delete the directory when you are done.

When `install.sh` has to change a documented step for VKS, it records the change in `evidence/deltas.tsv`, and the report lists it.

## Local testing

`hack/kind/` creates a local cluster that behaves like VKS: `restricted` Pod Security by default, a tainted control plane, and three workers in three zones.

```bash
make kind-up
# in config.env: KUBE_CONTEXT="kind-vks-dryrun", PLATFORM="kind", INFISICAL_REPLICAS="2"
make all
make kind-down
```
