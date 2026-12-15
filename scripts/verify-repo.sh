#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
umask 077
readonly TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "${TMP_DIR}"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# 1. ArgoCD Application & VolSync whole-repo invariants
readonly apps_manifest="${TMP_DIR}/apps.yaml"
kustomize build --enable-helm "${ROOT_DIR}/clusters/talos/apps" >"${apps_manifest}"

app_count="$(yq ea -r '[select(.kind == "Application")] | length' "${apps_manifest}")"
[[ "${app_count}" -gt 0 ]] || fail "no Argo Applications rendered"

[[ "$(yq ea -r '[select(.kind == "Application" and .spec.source.path != null and .spec.source.helm == null and .spec.source.plugin.name != "setenv-cmp-plugin-v1.0")] | length' "${apps_manifest}")" == "0" ]] ||
  fail "every path-rendered Argo Application must use setenv-cmp-plugin-v1.0"
[[ "$(yq ea -r '[select(.kind == "Application" and .spec.syncPolicy.automated.allowEmpty == true)] | length' "${apps_manifest}")" == "${app_count}" ]] ||
  fail "every Argo Application must allow empty automated sync"
[[ "$(yq ea -r '[select(.kind == "Application" and .spec.syncPolicy.retry.limit != null)] | length' "${apps_manifest}")" == "${app_count}" ]] ||
  fail "every Argo Application must configure sync retries"
[[ "$(yq ea -r '[select(.kind == "Application" and (.spec.syncPolicy.syncOptions | contains(["ApplyOutOfSyncOnly=true", "PrunePropagationPolicy=foreground", "PruneLast=true", "ServerSideApply=true", "FailOnSharedResource=true", "RespectIgnoreDifferences=true"])))] | length' "${apps_manifest}")" == "${app_count}" ]] ||
  fail "every Argo Application must retain default sync options"

for app in kubevirt-operator cdi-operator arc-controller arc-kubevirt-runner; do
  [[ "$(APP="${app}" yq ea -r '[select(.kind == "Application" and .metadata.name == env(APP) and .spec.syncPolicy.retry.limit == 5 and (.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true"])))] | length' "${apps_manifest}")" == "1" ]] ||
    fail "${app} must retain CreateNamespace=true and retry limit 5"
done

volsync_count="$(yq ea -r '[select(.kind == "Application") | select(.spec.source.plugin.env[]? | .name == "VOLSYNC_CAPACITY")] | length' "${apps_manifest}")"
[[ "$(yq ea -r '[select(.kind == "Application") | .spec.source.plugin.env[]? | select(.name == "VOLSYNC_STORAGE_CLASS" and .value == "ceph-block-volsync")] | length' "${apps_manifest}")" == "${volsync_count}" ]] ||
  fail "every VolSync application must use ceph-block-volsync"
[[ "$(yq ea -r '[select(.kind == "Application") | .spec.source.plugin.env[]? | select(.name == "VOLSYNC_SCHEDULE") | .value] | length' "${apps_manifest}")" == "${volsync_count}" ]] ||
  fail "every VolSync application must declare an explicit VOLSYNC_SCHEDULE"
[[ "$(yq ea -r '[select(.kind == "Application") | .spec.source.plugin.env[]? | select(.name == "VOLSYNC_SCHEDULE") | .value] | unique | length' "${apps_manifest}")" == "${volsync_count}" ]] ||
  fail "VolSync schedules must be unique to avoid synchronized mover jobs"

# 2. Orphan component detector
readonly component_refs="${TMP_DIR}/component-refs.txt"
: >"${component_refs}"
bootstrap_only_components=(components/argo-system/root-application)
registered_paths="$(yq ea -r 'select(.kind == "Application") | .spec.source.path // ""' "${apps_manifest}" | sort -u)"

while IFS= read -r kustomization; do
  base_dir="$(dirname "${kustomization}")"
  yq ea -r '.resources[]?, .components[]?' "${kustomization}" | while IFS= read -r ref; do
    [[ -d "${base_dir}/${ref}" ]] && realpath -m --relative-to="${ROOT_DIR}" "${base_dir}/${ref}" >>"${component_refs}" || true
  done
done < <(find "${ROOT_DIR}" -name kustomization.yaml -not -path "${ROOT_DIR}/.git/*" -not -path "${ROOT_DIR}/archive/*" -print)

while IFS= read -r component_dir; do
  grep -qxF "${component_dir}" <(
    printf '%s\n' "${registered_paths}"
    cat "${component_refs}"
    printf '%s\n' "${bootstrap_only_components[@]}"
  ) || fail "orphaned component directory: ${component_dir}"
done < <(find "${ROOT_DIR}/components" -mindepth 2 -maxdepth 2 -type d -printf 'components/%P\n' | sort)

# 3. App-template image pinning hygiene (no untagged or :latest images)
bad_images="$(
  while IFS= read -r -d '' values; do
    rel="${values#${ROOT_DIR}/}"
    for section in containers initContainers; do
      FILE="${rel}" SECTION="${section}" yq -r '
        (.controllers // {}) | to_entries[] |
        {"controller": .key, "containers": (.value[strenv(SECTION)] // {})} |
        [.controller, (.containers | to_entries[])] |
        select(.[1].value.image.repository != null) |
        select(.[1].value.image.tag == null or .[1].value.image.tag == "" or .[1].value.image.tag == "latest") |
        strenv(FILE) + ":" + .[0] + "/" + .[1].key
      ' "${values}"
    done
  done < <(find "${ROOT_DIR}/components" -type f -name values.yaml ! -path '*/charts/*' ! -path '*/vendor/*' -print0)
)"
[[ -z "${bad_images}" ]] || fail "app-template images must use a versioned tag or digest: ${bad_images}"

# 4. High-blast-radius guard: Tuppr upgrade versions stay synced with talenv.yaml, active, and sequential
readonly talenv="${ROOT_DIR}/clusters/talos/bootstrap/os/talenv.yaml"
readonly upgrade_dir="${ROOT_DIR}/components/system-upgrade/talos-upgrade"
readonly upgrade_manifest="${TMP_DIR}/talos-upgrade.yaml"
kustomize build "${upgrade_dir}" >"${upgrade_manifest}"

grep -Fxq "# renovate: datasource=docker depName=ghcr.io/siderolabs/talos" "${talenv}" || fail "talenv missing Talos renovate annotation"
grep -Fxq "    # renovate: datasource=docker depName=ghcr.io/siderolabs/talos" "${upgrade_dir}/talos-upgrade.yaml" || fail "TalosUpgrade missing Talos renovate annotation"
grep -Fxq "# renovate: datasource=docker depName=ghcr.io/siderolabs/kubelet" "${talenv}" || fail "talenv missing kubelet renovate annotation"
grep -Fxq "    # renovate: datasource=docker depName=ghcr.io/siderolabs/kubelet" "${upgrade_dir}/kubernetes-upgrade.yaml" || fail "KubernetesUpgrade missing kubelet renovate annotation"

[[ "$(yq ea -r 'select(.kind == "TalosUpgrade" and .metadata.name == "cluster") | [.spec.talos.version, .spec.parallelism, (.metadata.annotations."tuppr.home-operations.com/suspend" // "active")] | join(",")' "${upgrade_manifest}")" == "$(yq -r '.talosVersion' "${talenv}"),1,active" ]] ||
  fail "TalosUpgrade must match talenv.yaml, stay active, and keep parallelism=1"
[[ "$(yq ea -r '[select(.kind == "KubernetesUpgrade")] | length' "${upgrade_manifest}")" == "1" ]] ||
  fail "exactly one KubernetesUpgrade must be rendered"
[[ "$(yq ea -r 'select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes") | [.spec.kubernetes.version, (.metadata.annotations."tuppr.home-operations.com/suspend" // "active")] | join(",")' "${upgrade_manifest}")" == "$(yq -r '.kubernetesVersion' "${talenv}"),active" ]] ||
  fail "KubernetesUpgrade must match talenv.yaml and stay active"

# 5. High-blast-radius guard: Rook-Ceph VolSync krbd isolation and CephX/CVE safety
readonly ceph_manifest="${TMP_DIR}/rook-ceph.yaml"
kustomize build --enable-helm "${ROOT_DIR}/components/rook-ceph/rook-ceph-cluster" >"${ceph_manifest}"

[[ "$(yq ea -r 'select(.kind == "StorageClass" and .metadata.name == "ceph-block-volsync") | [.provisioner, .parameters.mapOptions, .reclaimPolicy] | join(",")' "${ceph_manifest}")" == "rook-ceph.rbd.csi.ceph.com,krbd:noshare,Delete" ]] ||
  fail "ceph-block-volsync StorageClass must keep Rook RBD provisioner, krbd:noshare, and Delete reclaimPolicy"
[[ "$(yq ea -r 'select(.kind == "CephCluster" and .metadata.name == "rook-ceph") | [.spec.security.cephx.daemon.keyRotationPolicy, .spec.security.cephx.daemon.keyGeneration, .spec.security.cephx.csi.keyType, (.spec.security.cephx.csi.keyRotationPolicy // "Disabled")] | join(",")' "${ceph_manifest}")" == "KeyGeneration,2,aes,Disabled" ]] ||
  fail "Rook-Ceph CephX daemon/CSI key policy changed unexpectedly"
[[ "$(yq ea -r 'select(.kind == "CephCluster" and .metadata.name == "rook-ceph") | .spec.mgr.modules[] | select(.name == "rook") | .enabled' "${ceph_manifest}")" == "false" ]] ||
  fail "Rook-Ceph mgr rook module must remain disabled"
[[ "$(yq ea -r 'select(.kind == "CephCluster" and .metadata.name == "rook-ceph") | .spec.healthCheck.muteHealthWarning | to_entries | map(select(.value.policy == "mute") | .key) | sort | join(",")' "${ceph_manifest}")" == "AUTH_INSECURE_CLIENT_KEY_TYPE,AUTH_INSECURE_KEYS_ALLOWED,AUTH_INSECURE_KEYS_CREATABLE" ]] ||
  fail "Rook-Ceph muted health warnings must match the exact 3 legacy-client warnings (CVE service-key warning must stay unmuted)"

# 6. Facet must only enable scans on its intended GPU.
kustomize build --enable-helm "${ROOT_DIR}/components/default/facet" |
  yq -N -o=json -I=0 'select(.kind == "Deployment" or .kind == "ExternalSecret")' |
  python3 -I "${ROOT_DIR}/scripts/test-facet-gpu.py"

printf 'PASS: verified %s Argo apps, %s VolSync schedules, zero orphans/untagged images, Tuppr sync, and Rook-Ceph guards\n' \
  "${app_count}" "${volsync_count}"
