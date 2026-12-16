# Hermes Companion Authentik configuration (retired)

This historical runbook describes the retired Companion. The Agent Farm gateway
routes and cross-namespace grant it relied on have been removed.

Verified live (2026-10-04): the companion is covered by the household's
**domain-level forward-auth provider** already managed in homelab-orchestrator
(`terraform/authentik/applications.tf` → `authentik_provider_proxy.agent_farm_workspaces`,
`mode = "forward_domain"`, `cookie_domain = <cluster domain>`). That provider matches
every host under the cluster domain — including `companion.<cluster-domain>` — so
**no Authentik provider, outpost, or terraform change is required for the companion.**

Empirical check (from inside the cluster):

```
GET ak-outpost-agent-farm:9000/outpost.goauthentik.io/auth/envoy
  Host: companion.<cluster-domain>  X-Original-URL: https://companion.<cluster-domain>/
→ HTTP/1.1 302 Found
  location: https://id.<cluster-domain>/application/o/authorize/...   (login, with
            redirect-back-to-companion already encoded in the state JWT)
  set-cookie: authentik_proxy_*=...; Domain=<cluster-domain>; SameSite=Lax
```

So the login UX works out of the box: an unauthenticated browser is redirected to
Authentik and back, sharing the domain session with every other proxied app.

## The two gates (design §AuthN/Z)

1. **Outer gate** — Envoy Gateway `SecurityPolicy` extAuth on the HTTPRoute
   (`components/ai/hermes-companion/http-route.yaml`): forwards the cookie to
   `ak-outpost-agent-farm:9000` (`/outpost.goauthentik.io/auth/envoy`, the cross-ns
   backendRef used the former Agent Farm ReferenceGrant),
   passes `X-Authentik-Username` to the app, and the route strips client-supplied
   `X-Authentik-*` headers via RequestHeaderModifier. Unauthenticated → 302 login.
2. **Inner gate** — the companion gateway itself validates the session cookie against
   the SAME outpost (`AUTH_OUTPOST_URL` in `values.yaml`), host-pinned, forwarding only
   the `Cookie` header, fail-closed on anything but a 200.

## Verified live (2026-10-04, before the companion deployed)

- Envoy extAuth **302 pass-through works**: hitting the live gateway (envoy-internal,
  `${GATEWAY_NAME}` resolved from the live httproutes) with any host behind the
  SecurityPolicy-extAuth pattern returns the outpost's 302 + Authentik login URL +
  domain session cookie to the client, redirect-back-to-app encoded.
- `https://companion.<domain>/` through envoy-internal already 302s to Authentik
  login today (the unclaimed-host catch-all), i.e. the exact post-deploy behavior.
- `http://companion.<domain>` (port 80) → **301** to the https URL — phones typing
  the domain land on TLS automatically.
- envoy-external 404s these hosts — nothing attaches there; the companion
  NetworkPolicy allows only envoy-internal.

The Agent Farm outpost has retired. Its verification steps no longer apply.
