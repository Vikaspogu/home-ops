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

assert_env HINDSIGHT_API_LLM_MAX_CONCURRENT 12
assert_env HINDSIGHT_API_RETAIN_LLM_MAX_CONCURRENT 6
assert_env HINDSIGHT_API_CONSOLIDATION_LLM_MAX_CONCURRENT 2
assert_env HINDSIGHT_API_MENTAL_MODEL_REFRESH_LLM_MAX_CONCURRENT 2
assert_env HINDSIGHT_API_WORKER_RETAIN_RESERVED_SLOTS 6
assert_env HINDSIGHT_API_REFLECT_LLM_PROVIDER openai
assert_env HINDSIGHT_API_REFLECT_LLM_MODEL nvidia/Qwen3.6-35B-A3B-NVFP4
assert_env HINDSIGHT_API_REFLECT_LLM_BASE_URL http://spark.a113.internal:8000/v1
assert_env HINDSIGHT_API_REFLECT_LLM_TIMEOUT 90
assert_env HINDSIGHT_API_REFLECT_LLM_MAX_RETRIES 2
assert_env HINDSIGHT_API_REFLECT_LLM_MAX_CONCURRENT 2
assert_env HINDSIGHT_API_REFLECT_LLM_EXTRA_BODY '{"chat_template_kwargs":{"enable_thinking":false}}'
assert_env HINDSIGHT_API_EMBEDDINGS_PROVIDER openai
assert_env HINDSIGHT_API_EMBEDDINGS_OPENAI_MODEL Qwen/Qwen3-Embedding-0.6B
assert_env HINDSIGHT_API_EMBEDDINGS_OPENAI_BASE_URL http://spark.a113.internal:8001/v1
assert_env HINDSIGHT_API_EMBEDDINGS_OPENAI_DIMENSIONS 1024
[[ "$(yq ea -r '[select(.kind == "Deployment" and .metadata.name == "hindsight-api") | .spec.template.spec.containers[] | select(.name == "api") | .env[] | select(.name | test("^HINDSIGHT_API_REFLECT_LLM_1_|^HINDSIGHT_API_REFLECT_LLM_STRATEGY$"))] | length' "${manifest}")" == "0" ]] \
  || { printf 'FAIL: Hindsight API must not retain retired reflect failover env vars\n' >&2; exit 1; }
[[ "$(yq ea -r '[select(.kind == "ExternalSecret" and .metadata.name == "hindsight") | .spec.target.template.data | select(.HINDSIGHT_API_REFLECT_LLM_API_KEY == "no-key-required" and .HINDSIGHT_API_EMBEDDINGS_OPENAI_API_KEY == "no-key-required" and (has("HINDSIGHT_API_REFLECT_LLM_1_API_KEY") | not))] | length' "${manifest}")" == "1" ]] \
  || { printf 'FAIL: Hindsight Spark reflect and embedding endpoints must use local dummy credentials without failover keys\n' >&2; exit 1; }
[[ "$(yq ea -r '[select(.kind == "ExternalSecret" and .metadata.name == "hindsight") | .spec.dataFrom[] | select(.extract.key == "inference-hub")] | length' "${manifest}")" == "0" ]] \
  || { printf 'FAIL: Hindsight ExternalSecret must not depend on inference-hub\n' >&2; exit 1; }
[[ "$(yq ea -r '[select(.kind == "Deployment" and .metadata.name == "hindsight-api") | .spec.template.spec.containers[] | select(.name == "api") | .envFrom[] | select(.secretRef.name == "hindsight-secret")] | length' "${manifest}")" == "1" ]] \
  || { printf 'FAIL: Hindsight API must consume hindsight-secret through envFrom\n' >&2; exit 1; }

printf 'PASS: rendered Hindsight API worker retries, Spark reflect, and Spark embeddings are configured\n'
