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

assert_env() {
  local name="$1" expected="$2"
  [[ "$(NAME="${name}" EXPECTED="${expected}" yq ea -r '[select(.kind == "Deployment" and .metadata.name == "hindsight-api") | .spec.template.spec.containers[] | select(.name == "api") | .env[] | select(.name == strenv(NAME) and .value == strenv(EXPECTED))] | length' "${manifest}")" == "1" ]] \
    || { printf 'FAIL: Hindsight API env %s must be %s\n' "${name}" "${expected}" >&2; exit 1; }
}

assert_env HINDSIGHT_API_REFLECT_LLM_PROVIDER openai
assert_env HINDSIGHT_API_REFLECT_LLM_MODEL nvidia/qwen/qwen3-next-80b-a3b-instruct
assert_env HINDSIGHT_API_REFLECT_LLM_MAX_RETRIES 0
assert_env HINDSIGHT_API_REFLECT_LLM_MAX_CONCURRENT 1
assert_env HINDSIGHT_API_REFLECT_LLM_1_PROVIDER openai
assert_env HINDSIGHT_API_REFLECT_LLM_1_MODEL nvidia/Qwen3.6-35B-A3B-NVFP4
assert_env HINDSIGHT_API_REFLECT_LLM_1_BASE_URL http://spark.a113.internal:8000/v1
assert_env HINDSIGHT_API_REFLECT_LLM_1_TIMEOUT 90
assert_env HINDSIGHT_API_REFLECT_LLM_1_MAX_RETRIES 0
assert_env HINDSIGHT_API_REFLECT_LLM_1_EXTRA_BODY '{"chat_template_kwargs":{"enable_thinking":false}}'
assert_env HINDSIGHT_API_REFLECT_LLM_STRATEGY '{"mode":"failover","cooldown_seconds":300}'
[[ "$(yq ea -r '[select(.kind == "ExternalSecret" and .metadata.name == "hindsight") | .spec.target.template.data.HINDSIGHT_API_REFLECT_LLM_1_API_KEY | select(. == "no-key-required")] | length' "${manifest}")" == "1" ]] \
  || { printf 'FAIL: Hindsight reflect fallback must use the local dummy credential\n' >&2; exit 1; }
[[ "$(yq ea -r '[select(.kind == "Deployment" and .metadata.name == "hindsight-api") | .spec.template.spec.containers[] | select(.name == "api") | .envFrom[] | select(.secretRef.name == "hindsight-secret")] | length' "${manifest}")" == "1" ]] \
  || { printf 'FAIL: Hindsight API must consume hindsight-secret through envFrom\n' >&2; exit 1; }

printf 'PASS: rendered Hindsight API worker retries and reflect failover are configured\n'
