# Workload Integrations

Connect workloads on the VKS cluster to Infisical. Each workload authenticates with **Kubernetes Auth**: it presents its service account token, and Infisical validates the token with the Kubernetes TokenReview API. No static credentials are stored in the cluster.

| Integration | Delivers secrets as | Pod Security level |
|---|---|---|
| Secrets Operator | A Kubernetes Secret, with rolling restarts on change | Operator and workloads: `restricted` |
| Agent Injector | Files rendered by an agent sidecar; no Kubernetes Secret | Workloads: `restricted`. Injector controller: `baseline` |
| Secrets Store CSI provider | Files mounted from a CSI volume, updated in place | Workloads: `restricted`. Driver and provider: `kube-system` |
| PKI Issuer for cert-manager | X.509 certificates from Infisical's private CA | `restricted` |

`make configure` and `make integrations` perform every step on this page, including the Infisical projects, identities, and CA. The manual steps follow.

## Versions
* Secrets Operator 0.11.19, Agent Injector 0.1.13, CSI provider 0.2.4 with Secrets Store CSI driver 1.6.2, PKI Issuer 1.1.0

## References
* [Kubernetes Auth](https://infisical.com/docs/documentation/platform/identities/kubernetes-auth)
* [Secrets Operator](https://infisical.com/docs/integrations/platforms/kubernetes/overview)
* [Agent Injector](https://infisical.com/docs/integrations/platforms/kubernetes-injector)
* [Secrets Store CSI provider](https://infisical.com/docs/integrations/platforms/kubernetes-csi)
* [cert-manager Issuer](https://infisical.com/docs/documentation/platform/pki/guides/applications/k8s-cert-manager-issuer)

## Deployment Procedure

### 1. Token reviewer for Kubernetes Auth

```bash
kubectl apply -f manifests/kubernetes-auth-reviewer.yaml
kubectl -n infisical get secret infisical-token-reviewer -o jsonpath='{.data.token}' | base64 -d
```

In Infisical, create a machine identity for each team and add **Kubernetes Auth** with:

| Field | Value |
|---|---|
| Kubernetes Host URL | `https://kubernetes.default.svc.cluster.local` |
| Token Reviewer JWT | The token from the command above |
| CA Certificate | `kubectl -n default get cm kube-root-ca.crt -o jsonpath='{.data.ca\.crt}'` |
| Allowed Service Account Names / Namespaces | The workload's service account and namespace, for example `payments-app` / `team-payments` |
| Allowed Audience | `infisical` for the Operator, CSI provider, and PKI Issuer. Leave it empty for identities used through the Agent Injector, which presents the pod's default token. |

A single reviewer account calls TokenReview for every identity. Workload service accounts need no cluster roles, and their tokens can be bound to the `infisical` audience.

Grant each identity the **Viewer** role on its team's project only. Store each identity ID in a Secret in the team namespace:

```bash
kubectl -n team-payments create secret generic infisical-identity-payments-app --from-literal=identityId=<identity-id>
```

### 2. Secrets Operator

```bash
helm upgrade --install infisical-operator infisical-helm-charts/secrets-operator --version 0.11.19 \
  --namespace infisical-operator --create-namespace --set namespaceIsolation=true
kubectl apply -f manifests/operator-static-secret.yaml
```

Expected: `kubectl -n team-payments get secret payments-api-env` lists the project's secrets, and `payments-api` pods start with them. With `secrets.infisical.com/auto-reload: "true"`, the Deployment restarts when a secret changes.

### 3. Agent Injector

```bash
kubectl create namespace infisical-injector
kubectl label namespace infisical-injector pod-security.kubernetes.io/enforce=baseline
helm upgrade --install infisical-agent-injector infisical-helm-charts/infisical-agent-injector --version 0.1.13 \
  --namespace infisical-injector
kubectl apply -f manifests/agent-injector-example.yaml
```

The injector controller sets no security context, so its namespace needs `baseline`. The annotation `org.infisical.com/agent-set-security-context: "true"` gives the injected containers a security context that meets `restricted`. The agent's template polling interval must be 60 seconds or more.

After a Helm upgrade of the injector, restart the controller (`kubectl -n infisical-injector rollout restart deploy`). The controller writes its webhook CA bundle at startup, and the webhook's `failurePolicy` is `Ignore`, so new pods start without injection until the controller restarts.

Expected: `checkout-web` pods have an `infisical-agent-init` init container and an `infisical-agent` sidecar, and `/infisical/secrets` contains the project's secrets.

### 4. Secrets Store CSI provider

```bash
helm repo add secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
helm upgrade --install csi secrets-store-csi-driver/secrets-store-csi-driver --version 1.6.2 --namespace kube-system \
  --set "tokenRequests[0].audience=infisical" --set enableSecretRotation=true --set rotationPollInterval=30s
helm upgrade --install infisical-csi-provider infisical-helm-charts/infisical-csi-provider --version 0.2.4 --namespace kube-system
kubectl apply -f manifests/csi-secret-provider-class.yaml
```

Expected: `/mnt/secrets/api-key` in the `payments-worker` pod contains the secret's current value, and the file updates within the rotation poll interval when the secret changes.

### 5. PKI Issuer for cert-manager

In Infisical, create a Certificate Manager project with a root CA and an issuing CA, a certificate policy and profile (`internal-tls`), and a PKI application (`payments-services`) with API enrollment. Add the issuer's machine identity to the application with the **Operator** role.

```bash
helm upgrade --install infisical-pki-issuer infisical-helm-charts/infisical-pki-issuer --version 1.1.0 \
  --namespace infisical-pki-issuer --create-namespace \
  --set controllerManager.manager.image.tag=v1.1.0 \
  --set controllerManager.podSecurityContext.runAsNonRoot=true \
  --set controllerManager.podSecurityContext.seccompProfile.type=RuntimeDefault
kubectl apply -f manifests/pki-issuer.yaml
```

The chart's image tag defaults to `latest` and its pod has no seccomp profile. The two settings above pin the image and let the controller run under `restricted`.

Expected: `kubectl -n team-payments get certificate payments-api-tls` reports `Ready`, and the certificate in Secret `payments-api-tls` is issued by Infisical's issuing CA.

Continue with [Step 5. Validation](5_VALIDATION.md).
