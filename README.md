# Infisical VKS Deployment

This repository contains the manifests, Helm values, and scripts used to deploy and validate **Infisical on vSphere Kubernetes Service (VKS)** on VMware Cloud Foundation.

Infisical is a platform for secrets management, certificate management (private PKI), and machine identity. This validation covers a self-hosted Infisical deployment installed with Helm and served over HTTPS through the VKS Contour add-on, workloads consuming secrets through the Infisical Secrets Operator, Agent Injector, and Secrets Store CSI provider, and certificates issued to workloads through cert-manager and the Infisical PKI Issuer.

Reference architecture: Infisical on vSphere Kubernetes Service on VMware Cloud Foundation (link to be added when published on vmware.com/docs).

## Architecture on VKS

* **Infisical** runs in a VKS workload cluster as three replicas, one per worker node, installed with the `infisical-standalone` Helm chart. Option A uses the chart's PostgreSQL and Redis; Option B uses CloudNativePG (3 instances, verified TLS, read replicas) and Redis with Sentinel (3 nodes).
* **Ingress:** the VKS Contour add-on. Envoy ends TLS with a certificate from the VKS cert-manager add-on and is exposed through a `LoadBalancer` Service. NetworkPolicies admit only the ingress namespace (Contour's Envoy) to the Infisical API, and only Infisical to its data stores (in Option B, also the CloudNativePG operator).
* **Machine identity:** workloads authenticate with Kubernetes Auth, using their own short-lived service account tokens. With an Enterprise license, an Infisical Gateway in the cluster reviews the tokens, so Infisical never connects to the Kubernetes API.
* **Delivery to workloads:** the Infisical Secrets Operator (Kubernetes Secrets), the Agent Injector (rendered files), the Secrets Store CSI provider (mounted files), and the Infisical PKI Issuer for cert-manager (X.509 certificates from Infisical's private CA). Clusters that already run the External Secrets Operator can use its Infisical provider instead of the Infisical Secrets Operator.
* Every namespace the guide creates enforces the `restricted` Pod Security level, except the Agent Injector controller's, which needs `baseline`.

## Prerequisites

* VMware Cloud Foundation with a vSphere Supervisor, VKS 3.8, and a vSphere Namespace ([Step 1](1_CONFIGURE_SUPERVISOR.md))
* A client VM with the VCF CLI, `kubectl`, `helm` (3.x or 4.x), `jq`, `openssl`, `curl`, `make`, and `column`, plus `gpg` for Option B ([client VM configuration](client-vm-configuration.md))
* Outbound access from the cluster to the image registries (Docker Hub, `ghcr.io`, `registry.k8s.io`, `mirror.gcr.io`) and the Infisical Helm repository, or a private registry that mirrors them
* A DNS name and a cert-manager `ClusterIssuer` for Infisical's certificate
* Optional: an Infisical Enterprise license (Infisical Gateway token review, audit log streaming, two-tier private CA)

## Versions
Validated on VMware Cloud Foundation 9.1.1 with vSphere Kubernetes Service 3.8 and Kubernetes v1.36.4. Other VKS 3.x releases should work but have not been tested.

* Infisical v0.167.24 (`infisical-standalone` Helm chart 1.12.14)
* Infisical Secrets Operator 0.11.22 (chart)
* Infisical Agent Injector 0.1.13 (chart)
* Infisical CSI provider 0.2.4 (chart; image v0.0.10), Secrets Store CSI driver 1.6.2
* Infisical PKI Issuer 1.2.0 (chart; image v1.1.0)
* Infisical Gateway 1.6.1 (chart), the Kubernetes Auth token reviewer with an Enterprise license
* Contour 1.33.7 and cert-manager 1.21.2 (VKS add-ons)

## References
* [vSphere Supervisor Platform](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vcf-9-0-and-later/9-0/vsphere-supervisor-installation-and-configuration.html)
* [Installing and Using VCF CLI v9.0](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vcf-9-0-and-later/9-0/building-your-cloud-applications/getting-started-with-the-tools-for-building-applications/installing-and-using-vcf-cli-v9.html)
* [Add-on Packages for VKS](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vsphere-supervisor-services-and-standalone-components/latest/managing-vsphere-kuberenetes-service-clusters-and-workloads/managing-add-ons-in-vks-clusters.html)
* [Command line tool (kubectl)](https://kubernetes.io/docs/reference/kubectl/)
* [Infisical: Kubernetes deployment with Helm](https://infisical.com/docs/self-hosting/deployment-options/kubernetes-helm)
* [Infisical: Kubernetes integrations](https://infisical.com/docs/integrations/platforms/kubernetes/overview)
* [Infisical: Kubernetes Auth](https://infisical.com/docs/documentation/platform/identities/kubernetes-auth)

## Deployment Procedure

* [Client VM configuration](client-vm-configuration.md)
* [Step 1. Configure Supervisor](1_CONFIGURE_SUPERVISOR.md)
* [Step 2. VKS Deployment](2_VKS_DEPLOYMENT.md)
* Infisical Deployment
  * [Step 3 - Option A - Infisical with Helm (bundled PostgreSQL and Redis)](3A_INFISICAL_HELM.md)
  * [Step 3 - Option B - Infisical production layout (CloudNativePG, Redis Sentinel)](3B_INFISICAL_PRODUCTION.md)
* [Step 4. Workload Integrations](4_WORKLOAD_INTEGRATIONS.md)
* [Step 5. Validation](5_VALIDATION.md)

## Manifests

| File | Purpose |
|---|---|
| `manifests/vks.yaml` | Example VKS cluster |
| `manifests/cert-manager-addon.yaml` | VKS cert-manager add-on for the cluster |
| `manifests/infisical-namespace.yaml` | Infisical namespace with its Pod Security labels |
| `manifests/tenants.yaml` | Example tenant namespaces and workload service accounts |
| `manifests/infisical-values.yaml` | Helm values for `infisical-standalone` |
| `manifests/infisical-ingress.yaml` | Certificate, Contour Ingress, and PodDisruptionBudget for Infisical |
| `manifests/infisical-network-policy.yaml` | NetworkPolicies: only the ingress namespace reaches Infisical, only Infisical reaches its data stores |
| `manifests/infisical-probes-patch.yaml` | Startup and liveness probes and a preStop delay for the Infisical Deployment |
| `manifests/kubernetes-auth-reviewer.yaml` | API token reviewer for Kubernetes Auth (without an Enterprise license) |
| `manifests/operator-static-secret.yaml` | Secrets Operator sync and an example Deployment |
| `manifests/agent-injector-example.yaml` | Agent configuration and an example injected Deployment |
| `manifests/csi-secret-provider-class.yaml` | CSI SecretProviderClass and an example Deployment |
| `manifests/pki-issuer.yaml` | cert-manager approver RBAC, Infisical Issuer, and an example Certificate |
| `manifests/eso-infisical-example.yaml` | External Secrets Operator SecretStore and ExternalSecret for Infisical |

## Automated deployment and validation

The `scripts/` directory automates Steps 3 to 5 and writes the evidence tables used in the reference architecture. See [scripts/README.md](scripts/README.md).

```bash
cp config.env.example config.env   # set KUBE_CONTEXT, STORAGE_CLASS, INFISICAL_HOSTNAME
make all
```

`make all` exits non-zero if any test fails. The scripts create a self-signed lab CA for the Infisical certificate; use your enterprise CA for anything beyond validation.

## Disclaimer

This documentation and all accompanying code, scripts, and manifests are provided **"AS IS" WITHOUT WARRANTY OF ANY KIND**, express or implied. Validate them in a non-production environment before use.
