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
| `GATEWAY_CLASS`, `GATEWAY_CONTROLLER_NAMESPACE` | Use an existing Gateway API controller in the cluster instead of installing Envoy Gateway |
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
| `platform.sh` | `make platform` | Both: namespaces, lab CA, Gateway API with TLS. Option B also: CloudNativePG, Redis Sentinel, NetworkPolicies |
| `install.sh` | `make install` | Creates `infisical-secrets`, installs the chart, adds probes, the route, and a PodDisruptionBudget, bootstraps the instance |
| `configure.sh` | `make configure` | Creates projects, machine identities with Kubernetes Auth, and the private CA through the Infisical API |
| `integrations.sh` | `make integrations` | Deploys the Secrets Operator, Agent Injector, CSI provider, and PKI Issuer with example workloads |
| `validate.sh` | `make validate` | Runs the tests described in [5_VALIDATION.md](../5_VALIDATION.md). Exits non-zero if any test fails |
| `report.sh` | `make report` | Writes `$STATE_DIR/evidence/ra-evidence.md` for the current run |
| `teardown.sh` | `make teardown` | Removes what the scripts installed; leaves CRDs and components that were already on the cluster. `ARGS=--purge-state` also deletes local state |

## Air-gapped clusters

`mirror-images.sh` lists the images the kit deploys and copies them to `MIRROR_REGISTRY`, and the scripts point Infisical, its bundled data stores, the integrations, and the CSI driver at the mirror. An air-gapped install also needs the Helm charts mirrored and Envoy Gateway's controller and proxy images overridden. That path has not been validated.

## State and evidence

Generated credentials, a copy of `ENCRYPTION_KEY`, and test evidence are written to `STATE_DIR` (default `~/.vks-validation`, mode 700). Move the key into a secrets manager and delete the directory when you are done. Secrets are passed to `kubectl` and `curl` on stdin or in private files, not on the command line.

`make preflight` starts a new run and moves earlier results to `evidence/previous/`, so the report only shows results from the current run.

When `install.sh` has to change a documented step for VKS, it records the change in `evidence/deltas.tsv`, and the report lists it.

## Local testing

`hack/kind/` creates a local cluster that behaves like the validation cluster: `baseline` Pod Security by default, a tainted control plane, and three workers in three zones.

```bash
make kind-up
# in config.env: KUBE_CONTEXT="kind-vks-dryrun", INFISICAL_REPLICAS="2"
make all
make kind-down
```
