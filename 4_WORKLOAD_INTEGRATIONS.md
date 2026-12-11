# Workload Integrations

Connect workloads on the VKS cluster to Infisical. Each workload authenticates with **Kubernetes Auth**: it presents its short-lived service account token, and Infisical validates the token with the Kubernetes TokenReview API. Workloads hold no Infisical client secrets. The one long-lived credential is the token reviewer's token, which Infisical stores; rotate it by recreating its Secret and updating the identities.

The Secrets Operator writes secrets into Kubernetes Secrets by design. Choose the Agent Injector or the CSI provider when secrets must not be stored in etcd.

| Integration | Delivers secrets as | Pod Security level |
|---|---|---|
| Secrets Operator | A Kubernetes Secret, with rolling restarts on change | Operator and workloads: `restricted` |
| Agent Injector | Files rendered by an agent sidecar; no Kubernetes Secret | Workloads: `restricted`. Injector controller: `baseline` |
| Secrets Store CSI provider | Files mounted from a CSI volume, updated in place | Workloads: `restricted`. Driver and provider: `kube-system` |
| PKI Issuer for cert-manager | X.509 certificates from Infisical's private CA | `restricted` |

`make configure` and `make integrations` perform every step on this page, including the Infisical projects, identities, and CA. The manual steps follow.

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

### 2. Token reviewer for Kubernetes Auth

```bash
kubectl apply -f manifests/kubernetes-auth-reviewer.yaml
kubectl -n infisical get secret infisical-token-reviewer -o jsonpath='{.data.token}' | base64 -d
```

In Infisical, create a machine identity for each workload service account (`payments-app`, `checkout-app`, `payments-cert-issuer`) and add **Kubernetes Auth** with:

| Field | Value |
|---|---|
| Kubernetes Host URL | `https://kubernetes.default.svc.cluster.local` |
| Token Reviewer JWT | The token from the command above |
| CA Certificate | `kubectl -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}'` |
| Allowed Service Account Names / Namespaces | The workload's service account and namespace, for example `payments-app` / `team-payments` |
| Allowed Audience | `infisical` for the Operator, CSI provider, and PKI Issuer. Leave it empty for identities used through the Agent Injector, which presents the pod's default token. |

A single reviewer account calls TokenReview for every identity. Workload service accounts need no cluster roles, and their tokens can be bound to the `infisical` audience.

Kubernetes Auth needs `ALLOW_INTERNAL_IP_CONNECTIONS=true` in `infisical-secrets` (Step 3), because `kubernetes.default.svc` is a private address.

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
  --namespace infisical-operator --set namespaceIsolation=true \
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

Continue with [Step 5. Validation](5_VALIDATION.md).
