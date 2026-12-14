# VKS Deployment

Create the VKS cluster and add two VKS add-ons: cert-manager, which issues Infisical's TLS certificate and which the Infisical PKI Issuer uses, and Contour, the ingress controller that serves Infisical over HTTPS.

## References
* [Managing Add-ons in VKS Clusters](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vsphere-supervisor-services-and-standalone-components/latest/managing-vsphere-kuberenetes-service-clusters-and-workloads/managing-add-ons-in-vks-clusters.html)
* [Installing and Using VCF CLI v9.0](https://techdocs.broadcom.com/us/en/vmware-cis/vcf/vcf-9-0-and-later/9-0/building-your-cloud-applications/getting-started-with-the-tools-for-building-applications/installing-and-using-vcf-cli-v9.html)

## Requirements
* The vSphere Namespace from [Step 1](1_CONFIGURE_SUPERVISOR.md)
* VCF CLI and kubectl from the [client VM configuration](client-vm-configuration.md)

## Deployment Procedure

### 1. Log in to the Supervisor

```bash
vcf context create supervisor --endpoint <supervisor-ip> -u <user> --insecure-skip-tls-verify
vcf context use supervisor:<vsphere-namespace>
```

`--insecure-skip-tls-verify` suits a lab. In production, trust the Supervisor's certificate instead.

### 2. Create the cluster

Edit `manifests/vks.yaml`: set the vSphere Namespace, cluster class, Kubernetes release, and storage class to values available in your namespace.

```bash
kubectl get clusterclass -n vmware-system-vks-public
kubectl get kubernetesreleases
kubectl get storageclass,virtualmachineclass
kubectl apply -f manifests/vks.yaml
```

Wait until the cluster reports `Available`:

```bash
kubectl get cluster infisical-vks -n <vsphere-namespace> -w
```

### 3. Add cert-manager

Find the cert-manager add-on release available in your environment, set it in `manifests/cert-manager-addon.yaml`, and apply it:

```bash
kubectl get addonreleases -n vmware-system-vks-public | grep cert-manager
kubectl apply -f manifests/cert-manager-addon.yaml
```

### 4. Add Contour

Contour runs Envoy in the cluster and serves Kubernetes Ingress resources. By default the add-on exposes Envoy as a `NodePort` Service; give it a load balancer address instead:

```bash
vcf addon available list contour
cat > contour-values.yaml <<'YAML'
envoy:
  service:
    type: LoadBalancer
YAML
vcf addon install create contour --cluster-name infisical-vks -n <vsphere-namespace> \
  --addon-release-name <contour-addon-release> --values-config-file contour-values.yaml -y
vcf addon install list --cluster-name infisical-vks -n <vsphere-namespace>
```

The validation used `contour.kubernetes.vmware.com.1.33.7-vmware.1-vks.1`. Contour and Envoy run in the `tanzu-system-ingress` namespace, and Envoy's Service is `tanzu-system-ingress/envoy`.

### 5. Log in to the cluster

```bash
vcf context create infisical-vks --endpoint <supervisor-ip> -u <user> \
  --workload-cluster-namespace <vsphere-namespace> --workload-cluster-name infisical-vks --insecure-skip-tls-verify
vcf context use infisical-vks
```

### 6. Verify

```bash
kubectl get nodes -o wide
kubectl get pods -n cert-manager
kubectl -n tanzu-system-ingress get pods,svc
kubectl get storageclass
```

All nodes report `Ready`; the cert-manager controller, webhook, and cainjector pods and the Contour and Envoy pods are `Running`; and the `envoy` Service has an `EXTERNAL-IP`.

### Pod Security

The cluster-wide default Pod Security level comes from the `kubernetes.security.podSecurityStandard` cluster variable. Without it, VKr 1.26 and later enforce `restricted`. The validation cluster set `enforce: baseline`, as `manifests/vks.yaml` does. The steps that follow label every namespace they create explicitly, so they work with either default: Infisical and the workloads run at `restricted`, and the guide calls out the components that need `baseline` or a system namespace.
