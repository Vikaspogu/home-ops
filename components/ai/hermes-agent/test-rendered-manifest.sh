#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly HERMES_COMPONENT="${ROOT_DIR}/components/ai/hermes-agent"
umask 077
readonly manifest="$(mktemp)"
trap 'rm -f -- "${manifest}"' EXIT

kustomize build --enable-helm "${HERMES_COMPONENT}" >"${manifest}"

query() {
  yq ea -r "$1" "${manifest}"
}

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | .gateway.platforms.a2a | select(.enabled == true and .extra.port == 9900)] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes A2A platform must listen on port 9900\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | .platform_toolsets.a2a] | @json')" == '[["memory","session_search"]]' ]] \
  || { printf 'FAIL: Hermes A2A must expose only memory and session_search toolsets\n' >&2; exit 1; }

assert_env() {
  local name="$1" expected="$2"
  [[ "$(ENV_NAME="${name}" EXPECTED="${expected}" query '[select(.kind == "Deployment" and .metadata.name == "hermes-agent") | .spec.template.spec.containers[] | select(.name == "app") | .env[] | select(.name == strenv(ENV_NAME) and .value == strenv(EXPECTED))] | length')" == "1" ]] \
    || { printf 'FAIL: Hermes app env %s must be %s\n' "${name}" "${expected}" >&2; exit 1; }
}

assert_env A2A_HOST 0.0.0.0
assert_env A2A_PORT 9900
assert_env A2A_PUBLIC_URL 'https://hermes-a2a.${CLUSTER_DOMAIN}'
assert_env A2A_TRUSTED_PEERS pi

[[ "$(query '[select(.kind == "Deployment" and .metadata.name == "hermes-agent") | .spec.template.spec.containers[] | select(.name == "app") | .ports[] | select(.name == "a2a" and .containerPort == 9900)] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes app container must expose A2A port 9900\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "Service" and .metadata.name == "hermes-agent") | .spec.ports[] | select(.name == "a2a" and .port == 9900)] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes Service must expose A2A port 9900\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ExternalSecret" and .metadata.name == "hermes-agent-a2a") | .spec.target.template.data.A2A_PEER_TOKENS | select(. == "pi:{{ .HERMES_A2A_TOKEN }}")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes A2A must authenticate the pi peer with its dedicated token\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "Deployment" and .metadata.name == "hermes-agent") | .spec.template.spec.containers[] | select(.name == "app") | .envFrom[] | select(.secretRef.name == "hermes-agent-a2a-secret" and (.secretRef.optional // false) == false)] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes A2A secret must be required so A2A cannot start without credentials\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "Deployment" and .metadata.name == "hermes-agent") | .metadata.annotations."secret.reloader.stakater.com/reload" | select(. == "hermes-agent-secret,hermes-agent-a2a-secret")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes must restart when either app or A2A credentials rotate\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute" and (.metadata.name == "hermes-agent-webapp" or .metadata.name == "hermes-agent-a2a")) | select(.metadata.annotations."external-dns.kubernetes.io/target" == "internal.${CLUSTER_DOMAIN}" and .spec.parentRefs[0].name == "${GATEWAY_NAME}" and .spec.parentRefs[0].sectionName == "https" and .spec.parentRefs[0].namespace == "${GATEWAY_NAMESPACE}")] | length')" == "2" ]] \
  || { printf 'FAIL: Hermes webapp and A2A routes must use only the internal gateway and DNS\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute") | select((.spec.parentRefs[].name == "${GATEWAY_EXTERNAL}") or (.metadata.annotations."external-dns.kubernetes.io/target" == "external.${CLUSTER_DOMAIN}"))] | length')" == "0" ]] \
  || { printf 'FAIL: no Hermes route may use the external gateway or DNS\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute" and .metadata.name == "hermes-agent-webapp") | select(.spec.hostnames[0] == "hermes-webapp.${CLUSTER_DOMAIN}" and .spec.rules[0].backendRefs[0].name == "hermes-agent" and .spec.rules[0].backendRefs[0].port == 9120)] | length')" == "1" ]] \
  || { printf 'FAIL: internal Hermes webapp route must retain its hostname and port 9120\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute" and .metadata.name == "hermes-agent-webapp") | .spec.rules[0].matches[].path.value] | sort | @json')" == '["/api/webapp/socket-ticket","/api/ws"]' ]] \
  || { printf 'FAIL: Hermes webapp route must expose only its websocket and ticket paths\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute" and .metadata.name == "hermes-agent-a2a") | select(.spec.hostnames[0] == "hermes-a2a.${CLUSTER_DOMAIN}" and .spec.parentRefs[0].name == "${GATEWAY_NAME}" and .spec.rules[0].backendRefs[0].name == "hermes-agent" and .spec.rules[0].backendRefs[0].port == 9900)] | length')" == "1" ]] \
  || { printf 'FAIL: internal Hermes A2A route must target port 9900\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "HTTPRoute" and .metadata.name == "hermes-agent-a2a") | .spec.rules[0].matches[].path.value] | sort | @json')" == '["/","/.well-known/agent-card.json"]' ]] \
  || { printf 'FAIL: Hermes A2A route must expose only JSON-RPC and Agent Card paths\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ExternalSecret" and .metadata.name == "hermes-agent-a2a") | .spec.data[] | select(.secretKey == "HERMES_A2A_TOKEN" and .remoteRef.key == "hermes" and .remoteRef.property == "HERMES_A2A_TOKEN")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes A2A must read the dedicated 1Password property\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "NetworkPolicy" and .metadata.name == "hermes-agent-ingress") | .spec.ingress[] | select(.ports[0].port == 9900 and .from[0].namespaceSelector.matchLabels."kubernetes.io/metadata.name" == "${GATEWAY_NAMESPACE}" and .from[0].podSelector.matchLabels."gateway.envoyproxy.io/owning-gateway-name" == "${GATEWAY_NAME}")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes A2A must accept gateway pod traffic only from the internal gateway\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "NetworkPolicy" and .metadata.name == "hermes-agent-ingress") | .spec.ingress[] | select(.from == null) | .ports[].port] | sort | @json')" == '[8642,9119,9120]' ]] \
  || { printf 'FAIL: NetworkPolicy must preserve existing Hermes ports\n' >&2; exit 1; }
[[ "$(query 'select(.kind == "NetworkPolicy" and .metadata.name == "hermes-agent-ingress") | .spec.podSelector.matchLabels | @json')" == "$(query 'select(.kind == "Service" and .metadata.name == "hermes-agent") | .spec.selector | @json')" ]] \
  || { printf 'FAIL: NetworkPolicy must select the same pods as the Hermes Service\n' >&2; exit 1; }

[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | .model | select(.default == "gpt-6.3-astra" and .provider == "openai-codex")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes default model must be gpt-6.3-astra on openai-codex\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | .providers | select(has("inference-hub") and ."inference-hub" == null)] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes providers.inference-hub must be explicitly nulled for PVC merge cleanup\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | .tts.openai | select(.model == "kokoro" and .voice == "af_heart" and .base_url == "http://spark.a113.internal:8880/v1" and .api_key == "no-key-required")] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes TTS must target local Spark Kokoro\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ConfigMap" and .metadata.name == "hermes-agent-config") | .data."config.yaml" | from_yaml | select(.web.search_backend == "searxng" and (.plugins.enabled | contains(["web/searxng"])) and (.plugins.enabled | contains(["web/ihub_search"]) | not))] | length')" == "1" ]] \
  || { printf 'FAIL: Hermes web search must use web/searxng instead of web/ihub_search\n' >&2; exit 1; }
assert_env SEARXNG_URL 'http://searxng.ai.svc.cluster.local:8080'
[[ "$(query '[select(.kind == "ExternalSecret" and .metadata.name == "hermes-agent") | .spec.dataFrom[] | select(.extract.key == "inference-hub")] | length')" == "0" ]] \
  || { printf 'FAIL: Hermes ExternalSecret must not depend on inference-hub\n' >&2; exit 1; }
[[ "$(query '[select(.kind == "ExternalSecret" and .metadata.name == "hermes-agent") | .spec.target.template.data | select(has("HERMES_API_KEY") or has("INFERENCE_HUB_API_KEY") or has("HERMES_BASE_URL"))] | length')" == "0" ]] \
  || { printf 'FAIL: Hermes ExternalSecret must not inject retired Inference Hub keys\n' >&2; exit 1; }

printf 'PASS: rendered Hermes A2A, Codex model, SearXNG search, Spark TTS, and secret removal are configured\n'
