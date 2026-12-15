#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly SEARXNG_COMPONENT="${ROOT_DIR}/components/ai/searxng"
umask 077
readonly manifest="$(mktemp)"
trap 'rm -f -- "${manifest}"' EXIT

kustomize build --enable-helm "${SEARXNG_COMPONENT}" >"${manifest}"

query() {
  yq ea -r "$1" "${manifest}"
}

[[ "$(query '[select(.kind == "Deployment" and .metadata.name == "searxng") | .spec.template.spec.containers[] | select(.name == "app") | .image | select(. == "ghcr.io/searxng/searxng:2026.12.12-24d2ed53d")] | length')" == "1" ]] \
  || { printf 'FAIL: SearXNG deployment must run the pinned 2026.12.12 image\n' >&2; exit 1; }

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "searxng-settings") | .data."settings.yml" | from_yaml | select(.use_default_settings == true and .search.default_lang == "en-US" and (.search.formats | contains(["html", "json"])) and .outgoing.request_timeout == 3.0 and .outgoing.max_request_timeout == 8.0)] | length')" == "1" ]] \
  || { printf 'FAIL: SearXNG settings must merge defaults, enable JSON format, and bound outgoing timeouts\n' >&2; exit 1; }

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "searxng-settings") | .data."settings.yml" | from_yaml | .engines[] | select(.name == "google" and .disabled == true)] | length')" == "1" ]] \
  || { printf 'FAIL: SearXNG must disable blocked Google engine\n' >&2; exit 1; }

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "searxng-settings") | .data."settings.yml" | from_yaml | .engines[] | select(.name == "yahoo" and .disabled == false)] | length')" == "1" ]] \
  || { printf 'FAIL: SearXNG must enable Yahoo fallback engine\n' >&2; exit 1; }

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "searxng-settings") | .data."settings.yml" | from_yaml | .engines[] | select(.name == "wikipedia" and (.display_type | contains(["infobox", "list"])))] | length')" == "1" ]] \
  || { printf 'FAIL: SearXNG Wikipedia engine must include list display_type for JSON clients\n' >&2; exit 1; }

printf 'PASS: rendered SearXNG image, JSON/default_settings merge, timeouts, and engine overrides are configured\n'
