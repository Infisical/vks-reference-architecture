# Client VM Configuration

The commands in this guide run from a Linux or macOS workstation with access to the Supervisor and the VKS cluster API endpoints.

## Required tools

| Tool | Version | Purpose |
|---|---|---|
| VCF CLI | 9.0 or later | Log in to the Supervisor and VKS clusters |
| kubectl | Matching the VKS cluster's Kubernetes minor version (±1) | Apply manifests |
| Helm | 3.14 or later | Install Infisical and its Kubernetes integrations |
| bash | 4.4 or later (macOS: install it with Homebrew) | Runs the scripts |
| jq, curl, openssl | Any recent version | Used by the scripts and the bootstrap step |
| make, column | Any recent version | Run the scripts and format their tables (`column` is in `bsdextrautils` on Ubuntu 22.04 and later) |
| gpg | Any recent version | Encrypts the database backup in the Option B restore test (DR-01) |
| git | Any recent version | Clone this repository |

## Install on Ubuntu

```bash
sudo apt-get update && sudo apt-get install -y jq curl openssl git make bsdextrautils gnupg
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
```

Install the VCF CLI and kubectl from the Supervisor's download page, as described in [Installing and Using VCF CLI v9.0](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vcf-9-0-and-later/9-0/building-your-cloud-applications/getting-started-with-the-tools-for-building-applications/installing-and-using-vcf-cli-v9.html).

## Clone this repository

```bash
git clone https://github.com/Infisical/vks-reference-architecture.git
cd vks-reference-architecture
```

## Verify

```bash
vcf version
kubectl version --client
helm version --short
```
