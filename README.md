# opengames deployments

Flux reconciles `./kubernetes` on `main` into the `opengames` namespace using a namespace-scoped service account.

## Stack overview

| Component | Manifests | Notes |
| --- | --- | --- |
| App (`ghcr.io/opengames-labs/app`) | `app-configmap.yaml`, `app-deployment.yaml`, `app-service.yaml` | Runs Drizzle migrations in an `initContainer`, serves `https://open-games.app` and `https://games.open-games.app` behind `Service/opengames` (`:80 -> :6490`) |
| Cloudflare Tunnel (`cloudflared`) | `cloudflared-deployment.yaml` | Dashboard-managed tunnel (`TUNNEL_TOKEN`) routing `open-games.app` and `games.open-games.app` to `http://opengames:80` while returning `404` for `/internal/*` |
| Runtime (`ghcr.io/opengames-labs/runtime`) | `runtime-configmap.yaml`, `runtime-deployment.yaml`, `runtime-service.yaml` | Authoritative Colyseus game server registering `http://<POD_IP>:6492` in Valkey, with graceful match drain on rollout |
| Valkey (`valkey:9-alpine`) | `valkey-statefulset.yaml`, `valkey-service.yaml` | AOF persistence on default StorageClass PVC (`openebs-lvm`) with scoped ACL users (`default off`, `health`, `app`, `runtime`) |
| PostgreSQL (CNPG) | Pre-existing `opengames-database` Secret | Admin-managed outside this repo, provides `DATABASE_URL` |
| Object Storage (RustFS) | Pre-existing `rustfs-svc.rustfs.svc.cluster.local:9000` | Configured via `app-configmap.yaml` and credentials in `opengames-app-secrets` |

## Access setup

1. Import your WireGuard `.conf` file and connect to the VPN.
2. Save the shared kubeconfig (for example `~/.kube/opengames.kubeconfig`) and point `kubectl` at it:

```bash
export KUBECONFIG=~/.kube/opengames.kubeconfig
kubectl get pods
```

The VPN only allows Kubernetes API (`6443`) and DNS (`53`). For local debugging without the public tunnel:

```bash
kubectl port-forward svc/opengames 6490:80
```

## Database

The admin-managed Secret `opengames-database` is already present in the `opengames` namespace and provides `DATABASE_URL` pointing at the dedicated `opengames` PostgreSQL database.

Schema migrations run automatically via the `migrate` `initContainer` on `Deployment/opengames` (`node dist/shared/db/migrate.js`, serialized with `pg_advisory_lock`).

To verify database connectivity manually from inside the namespace:

```bash
kubectl create job --from=cronjob/db-check db-check-1
kubectl logs -f job/db-check-1
```

## First-time setup (RustFS, Cloudflare Tunnel, and SOPS secrets)

Because this repository is public, **never commit plaintext Secrets** or the age private key.

### 1. RustFS bucket and credentials

Create the `opengames` bucket and a dedicated access key pair in RustFS (`https://rustfs.internal.lucawahlen.com`). The internal endpoint `http://rustfs-svc.rustfs.svc.cluster.local:9000` is preconfigured in `kubernetes/app-configmap.yaml`.

### 2. Cloudflare Tunnel and DNS

Create a Dashboard-managed Cloudflare Tunnel named `opengames` in Cloudflare Zero Trust (**Networking -> Tunnels**) and configure published application routes (path-specific rules first):

- `open-games.app` path `^/internal(/.*)?$` -> `HTTP_STATUS` `404`
- `games.open-games.app` path `^/internal(/.*)?$` -> `HTTP_STATUS` `404`
- `open-games.app` -> `HTTP` `opengames:80`
- `games.open-games.app` -> `HTTP` `opengames:80`

Keep the returned `TUNNEL_TOKEN`.

### 3. Encrypt Kubernetes Secrets with SOPS + age

Save the shared team age private key locally (for example `~/.config/sops/age/opengames.txt`) and export:

```bash
export SOPS_AGE_KEY_FILE=~/.config/sops/age/opengames.txt
```

Copy the template, replace all placeholder values (`BETTER_AUTH_SECRET`, `RUNTIME_API_TOKEN`, RustFS keys, Valkey ACL passwords, and Cloudflare `TUNNEL_TOKEN`), encrypt in place, and ensure `- secrets.enc.yaml` is enabled in `kubernetes/kustomization.yaml`:

```bash
cp kubernetes/secrets.example.yaml kubernetes/secrets.enc.yaml
# Edit kubernetes/secrets.enc.yaml with real values
sops encrypt --in-place kubernetes/secrets.enc.yaml
```

Then uncomment `- secrets.enc.yaml` in `kubernetes/kustomization.yaml` and push to `main`. Never overwrite `opengames-database` or `opengames-dev-token`.

To edit encrypted secrets later:

```bash
sops kubernetes/secrets.enc.yaml
```

## GitHub-native deployments

Deployed versions of `ghcr.io/opengames-labs/app` and `ghcr.io/opengames-labs/runtime` are pinned by tag and digest in `kubernetes/kustomization.yaml` (`images:`).

### Automatic trigger on release

Publishing a stable GitHub Release in `opengames-labs/app` or `opengames-labs/runtime` runs `publish.yml`, which builds, pushes, and attests the OCI image, then sends a `repository_dispatch` (`deploy-image`) event to this repository.

`.github/workflows/deploy.yml` validates the version and digest against GHCR, enters the native GitHub **`production`** Environment (`https://open-games.app`), updates `kubernetes/kustomization.yaml`, validates all manifests, and pushes to `main` so Flux reconciles the new image.

To enable automatic triggers and approval gates in GitHub:

1. In `opengames-labs/deployments`, open **Settings -> Environments -> `production`** and optionally configure **Required reviewers** or branch restrictions (`main` only).
2. Create a fine-grained PAT (or GitHub App token) with **Contents: Read and write** on `opengames-labs/deployments` and save it as an organization or repository secret named `DEPLOYMENTS_DISPATCH_TOKEN` for `opengames-labs/app` and `opengames-labs/runtime`.
3. If `main` branch protection rulesets in `opengames-labs/deployments` block `GITHUB_TOKEN` pushes, store a bypass token as `DEPLOY_PUSH_TOKEN` in the `production` Environment.

### Manual deploy or rollback

Run the **Deploy** workflow manually from the GitHub Actions UI (`workflow_dispatch`), select `app` or `runtime`, and provide the target tag (for example `0.1.0`). Leave `digest` empty to resolve it automatically from GHCR, or paste a specific `sha256:...` digest for an exact rollback.

## Local validation

Run the same validation suite executed by CI before pushing changes:

```bash
./scripts/validate-manifests.sh
```

This checks for plaintext Secrets, renders `./kubernetes` with Kustomize, runs `kubeconform` (when installed), and enforces all Flux namespace and Pod Security guardrails.

## Guardrails and contracts

- **Namespace:** do not add `Namespace` manifests or set `metadata.namespace` to another namespace. Flux applies everything to `opengames`.
- **Service contract:** keep a `Service` named `opengames` exposing a port named `http`.
- **Reserved names:** do not create or overwrite `opengames-database` or `opengames-dev-token`.
- **Allowed resources:** `Deployment`, `StatefulSet`, `ReplicaSet`, `Pod`, `Service`, `ConfigMap`, `Secret`, `PersistentVolumeClaim`, `Job`, `CronJob`, `HorizontalPodAutoscaler`, `PodDisruptionBudget`.
- **Disallowed resources:** `Ingress`, `Middleware`, `NetworkPolicy`, `Role`, `RoleBinding`, `ServiceAccount`, Flux/Helm/CNPG CRs, and cluster-scoped resources. Flux reconciliation will fail if any of these are committed.
- **Pod Security:** `baseline` is enforced (`restricted` warned). Run all containers as non-root with `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `seccompProfile: RuntimeDefault`, and `capabilities.drop: ["ALL"]`.
- **GitOps:** push changes to `main` rather than relying on manual `kubectl apply`, which Flux will overwrite on the next reconcile.
