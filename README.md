# OpenGames Deployments

Kubernetes GitOps manifests for OpenGames, reconciled by Flux from `./kubernetes` on `main` into the `opengames` namespace.

Licensed under **AGPL-3.0**.

## Structure

```text
deployments/
  .sops.yaml                # SOPS + age encryption rules for kubernetes/*.enc.yaml
  .github/workflows/
    ci.yml                  # Manifest build, schema, and guardrail validation
    deploy.yml              # Image tag/digest updates gated by the production Environment
  scripts/
    validate-manifests.sh   # Local and CI Kustomize, SOPS, schema, and guardrail checks
  kubernetes/
    kustomization.yaml      # Resource list and pinned app/runtime image tags + digests
    app-*.yaml              # OpenGames App (Deployment with migrate initContainer, ConfigMap, Service)
    runtime-*.yaml          # OpenGames Runtime (Deployment, ConfigMap, Service)
    valkey-*.yaml           # Valkey StatefulSet (AOF PVC + ACLs) and Service
    cloudflared-deployment.yaml  # Cloudflare Tunnel Deployment
    secrets.enc.yaml        # SOPS-encrypted Kubernetes Secrets
    secrets.example.yaml    # Secret key template (not included in kustomization.yaml)
```

## Secrets

Never commit plaintext Secrets. Edit encrypted secrets with SOPS:

```sh
sops kubernetes/secrets.enc.yaml
```

## Deployments

Image versions for `ghcr.io/opengames-labs/app` and `ghcr.io/opengames-labs/runtime` are pinned in `kubernetes/kustomization.yaml`.

- Stable releases in `opengames-labs/app` and `opengames-labs/runtime` trigger `.github/workflows/deploy.yml` (`repository_dispatch`: `deploy-image`).
- Manual deploys and rollbacks run via the **Deploy** workflow (`workflow_dispatch`).

## Validation

```sh
./scripts/validate-manifests.sh
```
