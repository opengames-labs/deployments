# OpenGames Deployments

Kubernetes GitOps manifests for OpenGames, reconciled by Flux from `./kubernetes` on `main` into the `opengames` namespace.

Licensed under **AGPL-3.0**.

## Access setup

1. Import your WireGuard `.conf` file and connect to the VPN.
2. Save the shared kubeconfig (e.g. `~/.kube/opengames.kubeconfig`) and point `kubectl` at it:

```bash
export KUBECONFIG=~/.kube/opengames.kubeconfig
kubectl get pods
```

The VPN only allows Kubernetes API (`6443`) and DNS (`53`). Access the app locally via port-forward until public ingress is added:

```bash
kubectl port-forward svc/opengames 8080:80
```

## Database

The admin-managed Secret `opengames-database` is already present in the `opengames` namespace and provides `DATABASE_URL` pointing at the dedicated `opengames` PostgreSQL database.

To verify database connectivity from inside the namespace:

```bash
kubectl create job --from=cronjob/db-check db-check-1
kubectl logs -f job/db-check-1
```

## Secrets (SOPS + age)

Because this repository is public, **never commit plaintext Secrets** or the age private key.

Save the shared team age private key locally (for example `~/.config/sops/age/opengames.txt`) and set:

```bash
export SOPS_AGE_KEY_FILE=~/.config/sops/age/opengames.txt
```

Create or edit encrypted Secrets matching `kubernetes/*.enc.yaml` (using a distinct name — do not overwrite `opengames-database`):

```bash
sops encrypt --in-place kubernetes/secret.enc.yaml
sops kubernetes/secret.enc.yaml
```

## Guardrails and contracts

- **Namespace:** do not add `Namespace` manifests or set `metadata.namespace` to another namespace; Flux applies everything to `opengames`.
- **Service contract:** keep a `Service` named `opengames` exposing a port named `http` so the future public frontend Ingress can attach without changes here.
- **Reserved names:** do not create or overwrite `opengames-database` or `opengames-dev-token`.
- **Allowed resources:** `Deployment`, `StatefulSet`, `ReplicaSet`, `Pod`, `Service`, `ConfigMap`, `Secret`, `PersistentVolumeClaim`, `Job`, `CronJob`, `HorizontalPodAutoscaler`, `PodDisruptionBudget`.
- **Disallowed resources:** `Ingress`, `Middleware`, `NetworkPolicy`, `Role`, `RoleBinding`, `ServiceAccount`, Flux/Helm/CNPG CRs, and cluster-scoped resources. Flux reconciliation will fail if any of these are committed.
- **Pod Security:** `baseline` is enforced (`restricted` warned); run containers as non-root with `allowPrivilegeEscalation: false` and `capabilities.drop: ["ALL"]`.
- **GitOps:** push changes to `main` rather than relying on manual `kubectl apply`, which Flux will overwrite on the next reconcile.
