#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly NAMESPACE_COMPONENT="${ROOT_DIR}/components/system-upgrade/namespace"
readonly TUPPR_COMPONENT="${ROOT_DIR}/components/system-upgrade/tuppr"
readonly UPGRADE_COMPONENT="${ROOT_DIR}/components/system-upgrade/talos-upgrade"
readonly APPLICATIONS_FILE="${ROOT_DIR}/clusters/talos/apps/30-system.yaml"
readonly TALENV_FILE="${ROOT_DIR}/clusters/talos/bootstrap/os/talenv.yaml"
readonly TALOS_VERSION="$(yq -r '.talosVersion' "${TALENV_FILE}")"
readonly KUBERNETES_VERSION="$(yq -r '.kubernetesVersion' "${TALENV_FILE}")"
readonly manifest="$(mktemp)"
trap 'rm -f -- "${manifest}"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

readonly TALOS_RENOVATE_PACKAGE="ghcr.io/siderolabs/talos"
readonly TALOS_RENOVATE_ANNOTATION="# renovate: datasource=docker depName=${TALOS_RENOVATE_PACKAGE}"
grep -Fxq "${TALOS_RENOVATE_ANNOTATION}" "${TALENV_FILE}" || fail "talenv must track the upstream Talos release image"
grep -Fxq "    ${TALOS_RENOVATE_ANNOTATION}" "${UPGRADE_COMPONENT}/talos-upgrade.yaml" || fail "TalosUpgrade must track the same upstream Talos release image"
[[ "$(grep -Fc "\"matchPackageNames\": [\"${TALOS_RENOVATE_PACKAGE}\"]" "${ROOT_DIR}/.github/renovate.json5")" == "2" ]] || fail "Talos grouping and approval rules must track the upstream Talos release image"
readonly KUBERNETES_RENOVATE_PACKAGE="ghcr.io/siderolabs/kubelet"
readonly KUBERNETES_RENOVATE_ANNOTATION="# renovate: datasource=docker depName=${KUBERNETES_RENOVATE_PACKAGE}"
grep -Fxq "${KUBERNETES_RENOVATE_ANNOTATION}" "${TALENV_FILE}" || fail "talenv must track the upstream kubelet release image"
grep -Fxq "    ${KUBERNETES_RENOVATE_ANNOTATION}" "${UPGRADE_COMPONENT}/kubernetes-upgrade.yaml" || fail "KubernetesUpgrade must track the same upstream kubelet release image"

kustomize build "${NAMESPACE_COMPONENT}" >"${manifest}"
[[ "$(yq ea -r '[select(.kind == "Namespace" and .metadata.name == "system-upgrade")] | length' "${manifest}")" == "1" ]] || fail "system-upgrade Namespace missing or ambiguous"

kustomize build --enable-helm "${TUPPR_COMPONENT}" >"${manifest}"
[[ "$(yq ea -r '[select(.kind == "CustomResourceDefinition" and .metadata.name == "talosupgrades.tuppr.home-operations.com")] | length' "${manifest}")" == "1" ]] || fail "TalosUpgrade CRD missing or ambiguous"
[[ "$(yq ea -r '[select(.kind == "CustomResourceDefinition" and .metadata.name == "kubernetesupgrades.tuppr.home-operations.com")] | length' "${manifest}")" == "1" ]] || fail "KubernetesUpgrade CRD missing or ambiguous"
[[ "$(yq ea -r '[select(.apiVersion == "talos.dev/v1alpha1" and .kind == "ServiceAccount" and .metadata.name == "tuppr-talosconfig")] | length' "${manifest}")" == "1" ]] || fail "Tuppr Talos ServiceAccount missing or ambiguous"
[[ "$(yq ea -r 'select(.kind == "Deployment" and .metadata.name == "tuppr") | .spec.template.spec.volumes[]?.secret.secretName | select(. == "tuppr-talosconfig")' "${manifest}")" == "tuppr-talosconfig" ]] || fail "Tuppr must mount its generated talosconfig"
[[ "$(yq ea -r '[select(.kind == "ServiceMonitor" and .metadata.name == "tuppr" and .spec.selector.matchLabels."app.kubernetes.io/name" == "tuppr" and .spec.selector.matchLabels."app.kubernetes.io/instance" == "tuppr")] | length' "${manifest}")" == "1" ]] || fail "Tuppr ServiceMonitor missing or does not select the metrics Service"

kustomize build "${UPGRADE_COMPONENT}" >"${manifest}"
[[ "$(yq ea -r 'select(.kind == "TalosUpgrade" and .metadata.name == "cluster") | (.metadata.annotations."tuppr.home-operations.com/suspend" // "<absent>")' "${manifest}")" == "<absent>" ]] || fail "TalosUpgrade must be active"
[[ "$(yq ea -r 'select(.kind == "TalosUpgrade" and .metadata.name == "cluster") | .spec.parallelism' "${manifest}")" == "1" ]] || fail "TalosUpgrade must be sequential"
[[ "$(yq ea -r 'select(.kind == "TalosUpgrade" and .metadata.name == "cluster") | .spec.maintenance.windows[0] | [.start, .duration, .timezone] | join(",")' "${manifest}")" == "30 9 * * 2,4h,America/New_York" ]] || fail "TalosUpgrade maintenance window must be Tuesday 09:30-13:30 America/New_York"
[[ "$(yq ea -r 'select(.kind == "TalosUpgrade" and .metadata.name == "cluster") | .spec.talos.version' "${manifest}")" == "${TALOS_VERSION}" ]] || fail "TalosUpgrade version must match talenv"
[[ "$(yq ea -r '[select(.kind == "KubernetesUpgrade")] | length' "${manifest}")" == "1" ]] || fail "Exactly one KubernetesUpgrade must be rendered"
[[ "$(yq ea -r '[select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes")] | length' "${manifest}")" == "1" ]] || fail "KubernetesUpgrade named kubernetes missing or ambiguous"
[[ "$(yq ea -r 'select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes") | (.metadata.annotations."tuppr.home-operations.com/suspend" // "<absent>")' "${manifest}")" == "<absent>" ]] || fail "KubernetesUpgrade must be active"
[[ "$(yq ea -r 'select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes") | .spec.kubernetes.version' "${manifest}")" == "${KUBERNETES_VERSION}" ]] || fail "KubernetesUpgrade version must match talenv"
[[ "$(yq ea -r 'select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes") | .spec.maintenance.windows | length' "${manifest}")" == "1" ]] || fail "KubernetesUpgrade must have exactly one maintenance window"
[[ "$(yq ea -r 'select(.kind == "KubernetesUpgrade" and .metadata.name == "kubernetes") | .spec.maintenance.windows[0] | [.start, .duration, .timezone] | join(",")' "${manifest}")" == "30 9 * * 2,4h,America/New_York" ]] || fail "KubernetesUpgrade maintenance window must be Tuesday 09:30-13:30 America/New_York"

[[ "$(yq -r '.applications."system-upgrade".annotations."argocd.argoproj.io/sync-wave"' "${APPLICATIONS_FILE}")" == "30" ]] || fail "system-upgrade must sync at wave 30"
[[ "$(yq -r '.applications.tuppr.annotations."argocd.argoproj.io/sync-wave"' "${APPLICATIONS_FILE}")" == "35" ]] || fail "Tuppr must sync at wave 35"
[[ "$(yq -r '.applications."talos-upgrade".annotations."argocd.argoproj.io/sync-wave"' "${APPLICATIONS_FILE}")" == "40" ]] || fail "TalosUpgrade must sync at wave 40"

printf 'PASS: Tuppr namespace, credential, and active upgrade policy are rendered\n'
