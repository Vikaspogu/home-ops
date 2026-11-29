#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly HINDSIGHT_COMPONENT="${ROOT_DIR}/components/ai/hindsight"
umask 077
readonly manifest="$(mktemp)"
trap 'rm -f -- "${manifest}"' EXIT

kustomize build --enable-helm "${HINDSIGHT_COMPONENT}" >"${manifest}"

[[ "$(yq ea -r '[select(.kind == "Deployment" and .metadata.name == "hindsight-api") | .spec.template.spec.containers[] | select(.name == "api") | .env[] | select(.name == "HINDSIGHT_API_WORKER_MAX_RETRIES" and .value == "5")] | length' "${manifest}")" == "1" ]] \
  || { printf 'FAIL: Hindsight API must retry worker tasks up to five times\n' >&2; exit 1; }

printf 'PASS: rendered Hindsight API worker retry limit is five\n'
