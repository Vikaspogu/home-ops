#!/usr/bin/env bash
set -Eeuo pipefail

export ROOT_DIR="$(git rev-parse --show-toplevel)"

# Placeholder envsubst values used only for schema validation.
export CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-example.local}"
export EXTERNAL_IP_ADDRESS="${EXTERNAL_IP_ADDRESS:-192.168.1.100}"
export INTERNAL_IP_ADDRESS="${INTERNAL_IP_ADDRESS:-10.0.0.100}"
export GATEWAY_NAME="${GATEWAY_NAME:-gateway}"
export GATEWAY_EXTERNAL="${GATEWAY_EXTERNAL:-gateway-external}"
export GATEWAY_NAMESPACE="${GATEWAY_NAMESPACE:-gateway-system}"
export ARGOCD_APP_NAME="${ARGOCD_APP_NAME:-app}"
export ARGOCD_ENV_VOLSYNC_CAPACITY="${ARGOCD_ENV_VOLSYNC_CAPACITY:-4Gi}"
export ARGOCD_ENV_VOLSYNC_CACHE_CAPACITY="${ARGOCD_ENV_VOLSYNC_CACHE_CAPACITY:-2Gi}"
export ARGOCD_ENV_VOLSYNC_STORAGE_CLASS="${ARGOCD_ENV_VOLSYNC_STORAGE_CLASS:-ceph-block-volsync}"
export ARGOCD_ENV_VOLUME_SNAPSHOT_CLASS="${ARGOCD_ENV_VOLUME_SNAPSHOT_CLASS:-longhorn-snapclass}"
export ARGOCD_ENV_STORAGE_CLASS="${ARGOCD_ENV_STORAGE_CLASS:-longhorn}"
export ARGOCD_ENV_VOLSYNC_SCHEDULE="${ARGOCD_ENV_VOLSYNC_SCHEDULE:-0 */6 * * *}"
export NAS_IP_ADDRESS="${NAS_IP_ADDRESS:-192.168.1.100}"

kustomize_args=("--load-restrictor=LoadRestrictionsNone" "--enable-alpha-plugins" "--enable-helm")
kubeconform_skip="Secret,ExternalSecret,SecretStore,ClusterSecretStore,HelmChart,HelmChartConfig,ImageUpdater"
kubeconform_args=(
  "-strict"
  "-ignore-missing-schemas"
  "-schema-location" "default"
  "-schema-location" "https://kubernetes-schemas.pages.dev/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  "-schema-location" "https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
)

# Validate rendered YAML against schemas, reject Ingress objects, and record HTTPRoute keys for duplicate detection.
validate_rendered() {
  local rendered="$1"
  local label="$2"
  local skip="$3"

  local out
  if ! out="$(kubeconform "${kubeconform_args[@]}" -skip "${skip}" <"${rendered}" 2>&1)"; then
    printf '❌ Schema validation failed for %s\n%s\n' "${label}" "${out}" >&2
    return 1
  fi

  local ingress_count
  ingress_count="$(yq ea -r '[select(.kind == "Ingress")] | length' "${rendered}")"
  if [[ "${ingress_count}" != "0" ]]; then
    printf '❌ Forbidden Ingress object rendered in %s (use Gateway API HTTPRoute)\n' "${label}" >&2
    return 1
  fi

  local route_file
  route_file="$(mktemp "${KUBECONFORM_ROUTES_DIR}/routes.XXXXXX")"
  yq -N -r '
    select(.kind == "HTTPRoute") |
    . as $doc |
    (($doc.metadata.namespace // "default") + "/" + ($doc.metadata.name // "")) as $owner |
    ($doc.spec.parentRefs // [{}])[] as $ref |
    (($ref.group // "gateway.networking.k8s.io") + "/" + ($ref.kind // "Gateway") + "/" + ($ref.namespace // $doc.metadata.namespace // "default") + "/" + ($ref.name // "") + ":" + ($ref.sectionName // "*")) as $gw |
    ($doc.spec.hostnames // ["*"])[] as $h |
    ($doc.spec.rules // [{}])[] as $rule |
    (
      ($rule.matches // []) |
      (select(length > 0) // [{"path": {"type": "PathPrefix", "value": "/"}}])
    )[] as $m |
    $gw + "\t" + $h + "\t" + ($m.path.type // "PathPrefix") + "\t" + ($m.path.value // "/") + "\t" + $owner
  ' "${rendered}" >"${route_file}"
}

WORKER_TMP=""
cleanup_worker() {
  [[ -n "${WORKER_TMP}" ]] && rm -rf -- "${WORKER_TMP}"
}

validate_kustomization() {
  local dir="$1"
  local relative_path="${dir#${ROOT_DIR}/}"
  local skip="${kubeconform_skip}"

  # Public schemas lag Rook v1.20.6 CephX keyType and gha-runner-scale-set 0.15 listenerConfig.
  [[ "${relative_path}" == "components/rook-ceph/rook-ceph-cluster" ]] && skip+=",CephCluster"
  [[ "${relative_path}" == "components/actions-runners/kubevirt-runner" ]] && skip+=",AutoscalingRunnerSet"
  [[ "${relative_path}" == "components/actions-runners/kubevirt-macos-runner" ]] && skip+=",AutoscalingRunnerSet"

  WORKER_TMP="$(mktemp -d)"
  trap cleanup_worker EXIT

  local rendered="${WORKER_TMP}/rendered.yaml"
  local err
  if ! err="$(kustomize build "${dir}" "${kustomize_args[@]}" 2>&1 >"${rendered}.raw")"; then
    printf '❌ Kustomize build failed for %s\n%s\n' "${relative_path}" "${err}" >&2
    return 1
  fi

  envsubst <"${rendered}.raw" >"${rendered}"
  validate_rendered "${rendered}" "${relative_path}" "${skip}" || return 1
  printf '✅ %s\n' "${relative_path}"
}

validate_standalone_file() {
  local file="$1"
  local relative_path="${file#${ROOT_DIR}/}"
  WORKER_TMP="$(mktemp -d)"
  trap cleanup_worker EXIT

  local rendered="${WORKER_TMP}/rendered.yaml"
  envsubst <"${file}" >"${rendered}"
  validate_rendered "${rendered}" "${relative_path}" "${kubeconform_skip}" || return 1
  printf '✅ %s\n' "${relative_path}"
}

# Worker entrypoints invoked by xargs for parallel execution.
case "${1:-}" in
  "")
    ;;
  --kustomization)
    [[ $# -eq 2 ]] || { printf 'Usage: %s --kustomization <dir>\n' "$0" >&2; exit 2; }
    validate_kustomization "$2"
    exit $?
    ;;
  --standalone)
    [[ $# -eq 2 ]] || { printf 'Usage: %s --standalone <file>\n' "$0" >&2; exit 2; }
    validate_standalone_file "$2"
    exit $?
    ;;
  *)
    printf 'Unknown argument: %s\n' "$1" >&2
    exit 2
    ;;
esac

is_within_helm_chart() {
  local directory="$1"
  while [[ "${directory}" != "${ROOT_DIR}" ]]; do
    [[ -f "${directory}/Chart.yaml" ]] && return 0
    directory="$(dirname "${directory}")"
  done
  return 1
}

# Return 0 only when filename is an exact resource or configMapGenerator file entry in sibling kustomization.yaml.
is_referenced_in_kustomization() {
  local kustomization_file="$1"
  local base="$2"
  [[ -f "${kustomization_file}" ]] || return 1
  yq -r '(.resources[]?, .configMapGenerator[]?.files[]?) | sub("^\\./", "") | sub("^[^=]+=", "")' "${kustomization_file}" | grep -qxF "${base}"
}

readonly jobs="${KUBECONFORM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
readonly routes_dir="$(mktemp -d)"
export KUBECONFORM_ROUTES_DIR="${routes_dir}"
trap 'rm -rf -- "${routes_dir}"' EXIT

printf '🚀 Validating Kubernetes manifests with %s parallel workers...\n' "${jobs}"

# 1. Validate all top-level kustomizations in components/ and clusters/ (excluding Helm charts, clusters/*/bootstrap*, and sub-kustomizations already included by a parent).
kustomization_dirs=()
while IFS= read -r -d '' file; do
  dir="${file%/kustomization.yaml}"
  if [[ "${dir}" == */charts || "${dir}" == */charts/* || "${dir}" == "${ROOT_DIR}/clusters/"*"/bootstrap"* ]] || is_within_helm_chart "${dir}"; then
    continue
  fi
  if is_referenced_in_kustomization "$(dirname "${dir}")/kustomization.yaml" "$(basename "${dir}")"; then
    continue
  fi
  kustomization_dirs+=("${dir}")
done < <(find "${ROOT_DIR}/components" "${ROOT_DIR}/clusters" -type f -name 'kustomization.yaml' -print0 | sort -z)

if (( ${#kustomization_dirs[@]} > 0 )); then
  printf '%s\0' "${kustomization_dirs[@]}" | xargs -0 -n 1 -P "${jobs}" bash "$0" --kustomization
fi

# 2. Validate standalone YAML manifests not already referenced by a sibling kustomization.yaml.
standalone_files=()
while IFS= read -r -d '' file; do
  dir="$(dirname "${file}")"
  base="$(basename "${file}")"
  if [[ "${dir}" == */charts || "${dir}" == */charts/* ]] || is_within_helm_chart "${dir}"; then
    continue
  fi
  if is_referenced_in_kustomization "${dir}/kustomization.yaml" "${base}"; then
    continue
  fi
  standalone_files+=("${file}")
done < <(find "${ROOT_DIR}/components" -type f -name '*.yaml' \
  ! -name 'kustomization.yaml' \
  ! -name 'values.yaml' \
  ! -name 'kustomizeconfig.yaml' \
  ! -name 'helmfile.yaml' \
  ! -name 'Chart.yaml' \
  ! -name '*.sops.yaml' \
  ! -name 'config.yaml' \
  ! -name 'configuration.*' \
  -print0 | sort -z)

if (( ${#standalone_files[@]} > 0 )); then
  printf '%s\0' "${standalone_files[@]}" | xargs -0 -n 1 -P "${jobs}" bash "$0" --standalone
fi

# 3. Verify zero duplicate rendered HTTPRoute (gateway:section, host, match-type, path) across distinct HTTPRoute resources.
dup_routes="$(
  find "${routes_dir}" -type f -name 'routes.*' -exec cat {} + |
  awk 'NF' |
  sort -u |
  awk -F'\t' '{ key=$1 "\t" $2 "\t" $3 "\t" $4; if (seen[key] && seen[key] != $5) print key " (" seen[key] " vs " $5 ")"; else seen[key]=$5 }'
)"
if [[ -n "${dup_routes}" ]]; then
  printf '❌ Duplicate rendered HTTPRoute entries across distinct resources:\n%s\n' "${dup_routes}" >&2
  exit 1
fi

printf '🎉 Validated %d kustomizations and %d standalone manifests (zero rendered Ingress objects, zero duplicate HTTPRoutes).\n' \
  "${#kustomization_dirs[@]}" "${#standalone_files[@]}"
