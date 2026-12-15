# Workload Integrations

Connect workloads on the VKS cluster to Infisical. Each workload authenticates with **Kubernetes Auth**: it presents its short-lived service account token, and the token is checked with the Kubernetes TokenReview API. Workloads hold no Infisical client secrets. The Secrets Operator, CSI provider, PKI Issuer, and Infisical Gateway reach Infisical over HTTPS through Contour's Envoy at `https://envoy.tanzu-system-ingress.svc.cluster.local`, the in-cluster name on Infisical's certificate, and verify it against the CA in `infisical-ca` ([Step 3](3A_INFISICAL_HELM.md)). The Agent Injector's agent uses Infisical's public hostname (step 4).

The Secrets Operator writes secrets into Kubernetes Secrets by design. Choose the Agent Injector or the CSI provider when secrets must not be stored in etcd. Teams that already run the External Secrets Operator can use its Infisical provider instead of the Infisical Secrets Operator (step 7).

| Integration | Delivers secrets as | Pod Security level |
|---|---|---|
| Secrets Operator | A Kubernetes Secret, with rolling restarts on change | Operator and workloads: `restricted` |
| Agent Injector | Files rendered by an agent sidecar; no Kubernetes Secret | Workloads: `restricted`. Injector controller: `baseline` |
| Secrets Store CSI provider | Files mounted from a CSI volume, updated in place | Workloads: `restricted`. Driver and provider: `kube-system` |
| PKI Issuer for cert-manager | X.509 certificates from Infisical's private CA | `restricted` |
| External Secrets Operator (ESO) | A Kubernetes Secret, through ESO's Infisical provider | ESO's own requirements |

`make configure` and `make integrations` perform every step on this page, including the Infisical projects, identities, and CA, except the example injected Deployment in step 4 (`make integrations` installs and checks the injector controller only). The manual steps follow.

## Versions
* Helm charts: Secrets Operator 0.11.22, Agent Injector 0.1.13, CSI provider 0.2.4 (provider image v0.0.10), Secrets Store CSI driver 1.6.2, PKI Issuer 1.2.0 (image v1.1.0)

## References
* [Kubernetes Auth](https://infisical.com/docs/documentation/platform/identities/kubernetes-auth)
* [Secrets Operator](https://infisical.com/docs/integrations/platforms/kubernetes/overview)
* [Agent Injector](https://infisical.com/docs/integrations/platforms/kubernetes-injector)
* [Secrets Store CSI provider](https://infisical.com/docs/integrations/platforms/kubernetes-csi)
* [cert-manager Issuer](https://infisical.com/docs/documentation/platform/pki/guides/applications/k8s-cert-manager-issuer)

## Deployment Procedure

The examples use the tenant namespaces and service accounts from `manifests/tenants.yaml` (applied in Step 3).

### 1. Projects and secrets

In Infisical, create two projects, `payments` and `checkout`, each with a `prod` environment. In each, add `API_KEY` at `/` and `DB_USER` and `DB_PASSWORD` in a `/database` folder.

### 2. Token review for Kubernetes Auth

**With an Enterprise license (validated): the Infisical Gateway reviews tokens.** An Infisical Gateway in the cluster calls TokenReview with its own service account, so Infisical never connects to the Kubernetes API and `ALLOW_INTERNAL_IP_CONNECTIONS` stays off, and no long-lived reviewer token exists. In Infisical, create a Gateway with token enrollment (**Organization Settings > Gateways**), then generate its enrollment token and install it:

```bash
kubectl create namespace infisical-k8s-gateway
kubectl label namespace infisical-k8s-gateway pod-security.kubernetes.io/enforce=restricted
kubectl -n infisical-k8s-gateway create secret generic gateway-enrollment-token --from-literal=enrollment-token=<enrollment-token>
kubectl -n infisical-k8s-gateway create configmap infisical-ca --from-file=ca.crt
helm upgrade --install infisical-gateway infisical-helm-charts/infisical-gateway --version 1.6.1 \
  --namespace infisical-k8s-gateway \
  --set gateway.name=vks-token-reviewer --set gateway.domain=https://envoy.tanzu-system-ingress.svc.cluster.local \
  --set gateway.enrollment.method=token --set gateway.enrollment.token.existingSecretRef=gateway-enrollment-token \
  --set gateway.listenAddress=infisical-gateway.infisical-k8s-gateway.svc.cluster.local:8443 \
  --set persistence.enabled=true --set persistence.size=1Gi \
  --set 'extraEnv[0].name=SSL_CERT_FILE' --set 'extraEnv[0].value=/etc/infisical/ca/ca.crt' \
  --set 'extraVolumes[0].name=infisical-ca' --set 'extraVolumes[0].configMap.name=infisical-ca' \
  --set 'extraVolumeMounts[0].name=infisical-ca' --set 'extraVolumeMounts[0].mountPath=/etc/infisical/ca' \
  --set podSecurityContext.seccompProfile.type=RuntimeDefault --set securityContext.allowPrivilegeEscalation=false \
  --set 'securityContext.capabilities.drop={ALL}' --set securityContext.seccompProfile.type=RuntimeDefault
```

The Gateway keeps its enrollment state on a 1 Gi volume. In Infisical, create a machine identity for each workload service account (`payments-app`, `checkout-app`, `payments-cert-issuer`) and add **Kubernetes Auth** with **Gateway** as the token reviewer, the Gateway above, and:

| Field | Value |
|---|---|
| Allowed Service Account Names / Namespaces | The workload's service account and namespace, for example `payments-app` / `team-payments` |
| Allowed Audience | `infisical` for the Operator, CSI provider, and PKI Issuer. Leave it empty for identities used through the Agent Injector, which presents the pod's default token. |

**Without a license: the API reviewer.** Infisical calls TokenReview itself with a reviewer service account's token:

```bash
kubectl apply -f manifests/kubernetes-auth-reviewer.yaml
kubectl -n infisical get secret infisical-token-reviewer -o jsonpath='{.data.token}' | base64 -d
```

Add **Kubernetes Auth** to each identity with Kubernetes Host URL `https://kubernetes.default.svc.cluster.local`, the token above as Token Reviewer JWT, the CA from `kubectl -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}'`, and the service account, namespace, and audience values in the table. This mode needs `ALLOW_INTERNAL_IP_CONNECTIONS=true` in `infisical-secrets`, because `kubernetes.default.svc` is a private address, and egress to the API server's port in `manifests/infisical-network-policy.yaml`. The reviewer token is long-lived; rotate it by recreating its Secret and updating the identities.

Workload service accounts need no cluster roles in either mode, and their tokens can be bound to the `infisical` audience.

Grant `payments-app` and `checkout-app` the **Viewer** role on their team's project only. Store the identity IDs in Secrets that the manifests reference:

```bash
kubectl -n team-payments create secret generic infisical-identity-payments-app --from-literal=identityId=<payments-app-identity-id>
kubectl -n team-payments create secret generic infisical-identity-payments-cert-issuer --from-literal=identityId=<payments-cert-issuer-identity-id>
```

### 3. Secrets Operator

```bash
kubectl create namespace infisical-operator
kubectl label namespace infisical-operator pod-security.kubernetes.io/enforce=restricted
helm upgrade --install infisical-operator infisical-helm-charts/secrets-operator --version 0.11.22 \
  --namespace infisical-operator --set hostAPI=https://envoy.tanzu-system-ingress.svc.cluster.local/api \
  --set namespaceIsolation=true \
  --set "scopedNamespaces={team-payments}" --set scopedRBAC=true
kubectl apply -f manifests/operator-static-secret.yaml
```

`scopedNamespaces` and `scopedRBAC` limit the Operator to the listed namespaces, with a Role in each instead of a cluster-wide ClusterRole, so it cannot read or write Secrets anywhere else. `namespaceIsolation=true` also keeps each custom resource to objects in its own namespace. Add a namespace to the list for each team that uses the Operator.

Expected: `kubectl -n team-payments get secret payments-api-env` lists the project's secrets, and `payments-api` pods start with them. With `secrets.infisical.com/auto-reload: "true"`, the Deployment restarts when a secret changes.

### 4. Agent Injector

```bash
kubectl create namespace infisical-injector
kubectl label namespace infisical-injector pod-security.kubernetes.io/enforce=baseline
helm upgrade --install infisical-agent-injector infisical-helm-charts/infisical-agent-injector --version 0.1.13 \
  --namespace infisical-injector
sed "s/<identity-id>/<checkout-app-identity-id>/" manifests/agent-injector-example.yaml | kubectl apply -f -
```

The agent verifies Infisical's certificate against the certificate authorities in its image and has no setting for a private CA bundle. The example therefore points the agent at Infisical's public hostname (`infisical.example.com`), which needs a certificate from a public CA. Issue that certificate separately from the one for Envoy's in-cluster name, which a public CA cannot cover: for example, a second `Certificate` and a second TLS entry on the Ingress for the public hostname.

The injector controller sets no security context, so its namespace needs `baseline`. The annotation `org.infisical.com/agent-set-security-context: "true"` gives the injected containers a security context that meets `restricted`. The agent's template polling interval must be 60 seconds or more.

After a Helm upgrade of the injector, restart the controller (`kubectl -n infisical-injector rollout restart deploy`). The controller writes its webhook CA bundle at startup, and the webhook's `failurePolicy` is `Ignore`, so new pods start without injection until the controller restarts.

Expected: `checkout-web` pods have an `infisical-agent-init` init container and an `infisical-agent` sidecar, and `/infisical/secrets` contains the project's secrets.

### 5. Secrets Store CSI provider

```bash
helm repo add secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
helm upgrade --install csi secrets-store-csi-driver/secrets-store-csi-driver --version 1.6.2 --namespace kube-system \
  --set "tokenRequests[0].audience=infisical" --set enableSecretRotation=true --set rotationPollInterval=30s
helm upgrade --install infisical-csi-provider infisical-helm-charts/infisical-csi-provider --version 0.2.4 --namespace kube-system
sed -e "s/<identity-id>/<payments-app-identity-id>/" -e "s/<project-id>/<payments-project-id>/" \
  manifests/csi-secret-provider-class.yaml | kubectl apply -f -
```

Before applying, replace the `caCertificate` placeholder in the SecretProviderClass with your CA certificate.

Expected: `/mnt/secrets/api-key` and `/mnt/secrets/db-password` in the `payments-worker` pod contain the secrets' current values. When a secret changes, the file updates in place on the driver's next remount, no sooner than `rotationPollInterval`.

### 6. PKI Issuer for cert-manager

In Infisical, create a Certificate Manager project with a CA, a certificate policy and profile (`internal-tls`), and a PKI application (`payments-services`) with API enrollment. Add the `payments-cert-issuer` identity to the application with the **Operator** role. Without a license Infisical allows one CA, so the application issues from the root CA; with a license, add an issuing CA under the root.

```bash
kubectl create namespace infisical-pki-issuer
kubectl label namespace infisical-pki-issuer pod-security.kubernetes.io/enforce=restricted
helm upgrade --install infisical-pki-issuer infisical-helm-charts/infisical-pki-issuer --version 1.2.0 \
  --namespace infisical-pki-issuer \
  --set controllerManager.manager.image.tag=v1.1.0 \
  --set controllerManager.podSecurityContext.runAsNonRoot=true \
  --set controllerManager.podSecurityContext.seccompProfile.type=RuntimeDefault
CM_NS="$(kubectl get deploy -A -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].metadata.namespace}')"
CM_SA="$(kubectl -n "${CM_NS}" get deploy -l app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller -o jsonpath='{.items[0].spec.template.spec.serviceAccountName}')"
sed -e "s/<cert-manager-namespace>/${CM_NS}/" -e "s/name: cert-manager, namespace/name: ${CM_SA}, namespace/" \
  manifests/pki-issuer.yaml | kubectl apply -f -
```

The chart's image tag defaults to `latest` and its pod has no seccomp profile. The settings above pin the image and let the controller run under `restricted`. The VKS cert-manager add-on can use a different namespace and service account name than upstream cert-manager, so the commands read both from the cluster.

Expected: `kubectl -n team-payments get certificate payments-api-tls` reports `Ready`, and the certificate in Secret `payments-api-tls` is issued by Infisical's issuing CA.

### 7. External Secrets Operator

The External Secrets Operator has an [Infisical provider](https://external-secrets.io/latest/provider/infisical/). It delivers secrets the same way as the Infisical Secrets Operator, as a Kubernetes Secret, and suits clusters that already run ESO for other secret stores. The provider supports Kubernetes Auth (`kubernetesAuthCredentials`), a self-hosted address (`hostAPI`), and a CA for Infisical's certificate (`caProvider`), so it works with the HTTPS setup above. ESO reads the service account token mounted in its own controller pod, so the Kubernetes Auth identity it uses allows ESO's service account (for example `external-secrets` in the `external-secrets` namespace) with no audience, not the workload's. Give that identity the Viewer role only on the projects ESO syncs. `manifests/eso-infisical-example.yaml` is an example SecretStore and ExternalSecret.

Continue with [Step 5. Validation](5_VALIDATION.md).
