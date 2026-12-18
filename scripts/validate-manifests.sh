#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
K8S_DIR="${REPO_ROOT}/kubernetes"
REQUIRE_KUBECONFORM=false

if [[ "${1:-}" == "--require-kubeconform" ]]; then
  REQUIRE_KUBECONFORM=true
fi

for tool in yq python3; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "Error: required tool '${tool}' is not installed." >&2
    exit 1
  fi
done

if command -v kustomize >/dev/null 2>&1; then
  KUSTOMIZE_CMD=(kustomize build "${K8S_DIR}")
elif command -v kubectl >/dev/null 2>&1; then
  KUSTOMIZE_CMD=(kubectl kustomize "${K8S_DIR}")
else
  echo "Error: either 'kustomize' or 'kubectl' must be installed." >&2
  exit 1
fi

echo "1/4 Checking source manifests for plaintext Secrets..."
TMP_JSON="$(mktemp)"
RENDERED_YAML="$(mktemp)"
trap 'rm -f "${TMP_JSON}" "${RENDERED_YAML}"' EXIT

while IFS= read -r -d '' file; do
  base="$(basename "${file}")"
  if [[ "${base}" == *.example.yaml || "${base}" == *.example.yml ]]; then
    continue
  fi

  yq eval-all -o=json '. as $item ireduce ([]; . + [$item])' "${file}" > "${TMP_JSON}"
  python3 - "${file}" "${TMP_JSON}" <<'PY'
import json
import sys

path = sys.argv[1]
with open(sys.argv[2], encoding="utf-8") as fh:
    docs = json.load(fh)
for doc in docs:
    if not isinstance(doc, dict):
        continue
    if doc.get("kind") == "Secret":
        if not path.endswith(".enc.yaml"):
            print(f"Error: Secret manifest '{path}' must use the '.enc.yaml' suffix and be SOPS-encrypted.", file=sys.stderr)
            sys.exit(1)
        if not isinstance(doc.get("sops"), dict) or not doc["sops"]:
            print(f"Error: Secret manifest '{path}' is missing SOPS encryption metadata.", file=sys.stderr)
            sys.exit(1)
PY
done < <(find "${K8S_DIR}" -maxdepth 2 -type f \( -name '*.yaml' -o -name '*.yml' \) -print0)

echo "2/4 Rendering manifests with Kustomize..."
"${KUSTOMIZE_CMD[@]}" > "${RENDERED_YAML}"

echo "3/4 Validating Kubernetes schemas with kubeconform..."
if command -v kubeconform >/dev/null 2>&1; then
  # Skip Secret schema check because SOPS-encrypted Secrets carry a top-level `sops` key until Flux decrypts them.
  kubeconform -strict -summary -skip Secret < "${RENDERED_YAML}"
elif [[ "${REQUIRE_KUBECONFORM}" == "true" ]]; then
  echo "Error: kubeconform is required but not installed." >&2
  exit 1
else
  echo "Warning: kubeconform not installed locally, skipping OpenAPI schema validation." >&2
fi

echo "4/4 Checking Flux namespace and Pod Security guardrails..."
yq eval-all -o=json '. as $item ireduce ([]; . + [$item])' "${RENDERED_YAML}" > "${TMP_JSON}"
python3 - "${TMP_JSON}" <<'PY'
import json
import sys

ALLOWED_KINDS = {
    "Deployment",
    "StatefulSet",
    "ReplicaSet",
    "Pod",
    "Service",
    "ConfigMap",
    "Secret",
    "PersistentVolumeClaim",
    "Job",
    "CronJob",
    "HorizontalPodAutoscaler",
    "PodDisruptionBudget",
}

RESERVED_NAMES = {
    "opengames-database",
    "opengames-dev-token",
}

with open(sys.argv[1], encoding="utf-8") as fh:
    docs = [doc for doc in json.load(fh) if isinstance(doc, dict)]
errors = []
opengames_http_service = False


def extract_pod_spec(doc):
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind == "Pod":
        return spec
    if kind in {"Deployment", "StatefulSet", "ReplicaSet", "Job"}:
        return (spec.get("template") or {}).get("spec")
    if kind == "CronJob":
        return ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template", {}).get("spec")
    return None


for doc in docs:
    kind = doc.get("kind", "<unknown>")
    metadata = doc.get("metadata") or {}
    name = metadata.get("name", "<unnamed>")
    ref = f"{kind}/{name}"

    if kind not in ALLOWED_KINDS:
        errors.append(f"{ref}: resource kind '{kind}' is disallowed by namespace Flux guardrails")

    namespace = metadata.get("namespace")
    if namespace is not None and namespace != "opengames":
        errors.append(f"{ref}: metadata.namespace must be omitted or 'opengames', got '{namespace}'")

    if name in RESERVED_NAMES:
        errors.append(f"{ref}: resource name '{name}' is reserved and must not be managed here")

    if kind == "Secret":
        if not isinstance(doc.get("sops"), dict) or not doc["sops"]:
            errors.append(f"{ref}: rendered Secret is not SOPS-encrypted")

    if kind == "Service" and name == "opengames":
        ports = (doc.get("spec") or {}).get("ports") or []
        if any(port.get("name") == "http" for port in ports if isinstance(port, dict)):
            opengames_http_service = True

    pod_spec = extract_pod_spec(doc)
    if pod_spec is not None:
        if pod_spec.get("automountServiceAccountToken") is not False:
            errors.append(f"{ref}: pod spec must set automountServiceAccountToken: false")

        pod_sc = pod_spec.get("securityContext") or {}
        if pod_sc.get("runAsNonRoot") is not True:
            errors.append(f"{ref}: pod securityContext must set runAsNonRoot: true")
        if (pod_sc.get("seccompProfile") or {}).get("type") != "RuntimeDefault":
            errors.append(f"{ref}: pod securityContext must set seccompProfile.type: RuntimeDefault")

        containers = list(pod_spec.get("initContainers") or []) + list(pod_spec.get("containers") or [])
        for container in containers:
            cname = container.get("name", "<unnamed>")
            csc = container.get("securityContext") or {}
            if csc.get("allowPrivilegeEscalation") is not False:
                errors.append(f"{ref} container '{cname}': must set allowPrivilegeEscalation: false")
            if csc.get("readOnlyRootFilesystem") is not True:
                errors.append(f"{ref} container '{cname}': must set readOnlyRootFilesystem: true")
            dropped = (csc.get("capabilities") or {}).get("drop") or []
            if "ALL" not in dropped:
                errors.append(f"{ref} container '{cname}': must drop ALL capabilities")

if not opengames_http_service:
    errors.append("Service/opengames with port named 'http' is required by the ingress contract")

if errors:
    for err in errors:
        print(f"Guardrail violation: {err}", file=sys.stderr)
    sys.exit(1)

print(f"Validated {len(docs)} rendered Kubernetes resources successfully.")
PY
