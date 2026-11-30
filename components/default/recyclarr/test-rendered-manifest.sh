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
[[ "$(query '[select(.kind == "CronJob")] | length')" == "0" ]] || fail "Recyclarr must run as a persistent server"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .image')" == "${APP_IMAGE}" ]] || fail "Recyclarr image does not match values"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .envFrom[] | select(.secretRef.name == "recyclarr-secret") | .secretRef.name')" == "recyclarr-secret" ]] || fail "Recyclarr secret envFrom missing"
[[ "$(query 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "app") | .env[] | select(.name == "TZ") | .value')" == "America/New_York" ]] || fail "Recyclarr timezone changed"
[[ "$(query 'select(.kind == "Deployment" and .metadata.name == "recyclarr") | .spec.template.spec.containers[] | select(.name == "app") | [.startupProbe.httpGet.path, .readinessProbe.httpGet.path, .livenessProbe.httpGet.path] | join(",")')" == "/readyz,/readyz,/livez" ]] || fail "Recyclarr health probe paths changed"
[[ "$(query 'select(.kind == "Deployment" and .metadata.name == "recyclarr") | .spec.template.spec.containers[] | select(.name == "app") | [.startupProbe.httpGet.port, .readinessProbe.httpGet.port, .livenessProbe.httpGet.port] | unique | join(",")')" == "7983" ]] || fail "Recyclarr health probes must use management port"
[[ "$(query 'select(.kind == "Deployment" and .metadata.name == "recyclarr") | .spec.template.spec.containers[] | select(.name == "app") | .startupProbe | [.failureThreshold, .periodSeconds] | join(",")')" == "30,10" ]] || fail "Recyclarr startup grace must be five minutes"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | .spec.target.template.data.RECYCLARR_API_KEY')" == '{{.RECYCLARR_API_KEY}}' ]] || fail "Recyclarr API key template missing"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | [.spec.target.template.data.RADARR_API_KEY, .spec.target.template.data.SONARR_API_KEY] | join(",")')" == '{{.RADARR_API_KEY}},{{.SONARR_API_KEY}}' ]] || fail "Radarr or Sonarr API key template changed"
[[ "$(query 'select(.kind == "ExternalSecret" and .metadata.name == "recyclarr") | [.spec.dataFrom[].extract.key] | join(",")')" == "radarr,sonarr,recyclarr" ]] || fail "Recyclarr API key extract must win key conflicts"
[[ "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .spec.ports[] | select(.name == "http") | .port')" == "7982" ]] || fail "Recyclarr API port must be 7982"
[[ "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .spec.ports[] | select(.name == "management") | .port')" == "7983" ]] || fail "Recyclarr management port must be 7983"
[[ "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .spec.ports[] | select(.name == "http") | .targetPort')" == "7982" ]] || fail "Recyclarr API targetPort must be numeric"
[[ "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .spec.ports[] | select(.name == "management") | .targetPort')" == "7983" ]] || fail "Recyclarr management targetPort must be numeric"
[[ "$(query '[select(.kind == "ServiceMonitor") | .spec.endpoints[]] | length')" == "1" ]] || fail "ServiceMonitor must expose only the management metrics endpoint"
[[ "$(query 'select(.kind == "ServiceMonitor") | .spec.endpoints[0].port')" == "management" ]] || fail "ServiceMonitor must select the named management port"
[[ "$(query 'select(.kind == "ServiceMonitor") | [.spec.endpoints[0].path, .spec.endpoints[0].interval, .spec.endpoints[0].scrapeTimeout] | join(",")')" == "/metrics,30s,10s" ]] || fail "ServiceMonitor metrics endpoint contract changed"
[[ "$(query 'select(.kind == "ServiceMonitor") | .spec.selector.matchLabels."app.kubernetes.io/name"')" == "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .metadata.labels."app.kubernetes.io/name"')" ]] || fail "ServiceMonitor name label does not match Service"
[[ "$(query 'select(.kind == "ServiceMonitor") | .spec.selector.matchLabels."app.kubernetes.io/instance"')" == "$(query 'select(.kind == "Service" and .metadata.name == "recyclarr") | .metadata.labels."app.kubernetes.io/instance"')" ]] || fail "ServiceMonitor instance label does not match Service"

printf 'PASS: Recyclarr server, secret, API, and management metrics contracts are consistent\n'
