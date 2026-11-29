#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly COMPONENT="${ROOT_DIR}/components/default/recyclarr"
readonly APP_IMAGE="$(yq -r '.controllers.app.containers.app.image | "\(.repository):\(.tag)"' "${COMPONENT}/values.yaml")"
umask 077
readonly manifest="$(mktemp)"
trap 'rm -f -- "${manifest}"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

query() {
    yq ea -r "$1" "${manifest}"
}

export VOLSYNC_SCHEDULE='0 2 * * *' VOLSYNC_CAPACITY=2Gi VOLSYNC_CACHE_CAPACITY=2Gi
export STORAGE_CLASS=ceph-block VOLSYNC_STORAGE_CLASS=ceph-block-volsync VOLUME_SNAPSHOT_CLASS=csi-ceph-blockpool
kustomize build --enable-helm "${COMPONENT}" >"${manifest}"

[[ "$(query '[select(.kind == "Deployment" and .metadata.name == "recyclarr")] | length')" == "1" ]] || fail "Recyclarr Deployment missing or ambiguous"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .image')" == "${APP_IMAGE}" ]] || fail "Recyclarr image does not match values"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .envFrom[] | select(.secretRef.name == "recyclarr-secret") | .secretRef.name')" == "recyclarr-secret" ]] || fail "Recyclarr secret envFrom missing"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .env[] | select(.name == "TZ") | .value')" == "America/New_York" ]] || fail "Recyclarr timezone changed"
[[ "$(query '[select(.kind == "Service" or .kind == "ServiceMonitor")] | length')" == "0" ]] || fail "Recyclarr 8 must not expose server-mode resources"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | [.spec.target.template.data.RADARR_API_KEY, .spec.target.template.data.SONARR_API_KEY] | join(",")')" == '{{.RADARR_API_KEY}},{{.SONARR_API_KEY}}' ]] || fail "Radarr or Sonarr API key template changed"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | .spec.target.template.data | keys | join(",")')" == "RADARR_API_KEY,SONARR_API_KEY" ]] || fail "Unexpected ExternalSecret template key"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | [.spec.dataFrom[].extract.key] | sort | join(",")')" == "radarr,sonarr" ]] || fail "Recyclarr 8 must only extract Radarr and Sonarr items"

printf 'PASS: Recyclarr 8 image, secrets, and server-mode rollback contracts are consistent\n'
