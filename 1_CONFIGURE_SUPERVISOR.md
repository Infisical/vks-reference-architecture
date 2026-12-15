# Configure Supervisor

Create a vSphere Namespace for the VKS cluster that hosts Infisical. If your environment already provides a vSphere Namespace with a VKS cluster, skip to [Step 2](2_VKS_DEPLOYMENT.md).

## References
* [Create and Configure a vSphere Namespace](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vcf-9-0-and-later/9-0/vsphere-supervisor-installation-and-configuration.html)

## Requirements
* A Supervisor enabled on the vSphere cluster
* vCenter permissions to create and configure vSphere Namespaces

## Deployment Procedure

### 1. Create the vSphere Namespace

1. In the vSphere Client, go to **Supervisor Management** > **Namespaces**.
2. Click **New Namespace**, select the Supervisor, and enter a name, for example `infisical`.

### 2. Configure the vSphere Namespace

1. **Permissions**: grant the user who will deploy the cluster the **Can edit** role.
2. **Storage**: add the storage policy for the cluster's persistent volumes, for example a vSAN ESA RAID 5 policy. The policy becomes a Kubernetes StorageClass in the cluster.
3. **VM Service**: add VM classes for the control plane and workers. This guide recommends `best-effort-large` (4 vCPU, 16 GB). The validation cluster used `best-effort-large` workers and a `best-effort-medium` control plane.
4. **Kubernetes releases**: confirm that a VKr is available. The validation used v1.36.4.

### 3. Sizing

| Component | Requests | Notes |
|---|---|---|
| Infisical | 350m CPU, 768 Mi memory, 1500 Mi limit per replica | 3 replicas, one per node |
| Contour (VKS add-on) | Add-on defaults | 2 Contour replicas, Envoy on every worker |
| Infisical Gateway | Chart defaults | 1 replica, 1 Gi volume (Enterprise license) |
| PostgreSQL (Option A) | Chart defaults | 1 instance, persistent volume |
| PostgreSQL (Option B) | 3 instances | 20 Gi persistent volume each |
| Redis | Chart defaults | 1 instance (Option A), 3 with Sentinel (Option B) |

Three workers of class `best-effort-large` and three control plane nodes are recommended. The validation used three `best-effort-large` workers and one `best-effort-medium` control plane node.
