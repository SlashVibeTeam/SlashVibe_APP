# Keeping a cloud session signed in

A user can start dictation and open Billing together just as the access token expires. Both requests share one refresh. A temporary failure must leave the user's account intact.

## Responsibility boundary

Cloud speech, scene rules, profile, update manifests and [billing](../Account/account-api.md) share one sign-in. Business clients provide endpoint and payload handling. They must never read credentials or retry a 401 themselves.

- The session owns [sign-in](browser-sign-in.md), token expiry, refresh and invalidation.
- The authenticated transport checks the destination, attaches credentials and handles a single eligible retry, including WebSocket handshake failures.
- A temporary outage must not sign the user out. See [unrecoverable failures](#when-sign-in-expires) before clearing credentials.

### How the app recognizes a session

All clients share a session and transport. The [login Keychain](../App/persistent-state.md#userdefaults-and-keychain) stores the pair in one item per auth origin and [copy of the app](#separate-copies-of-the-app). Isolated Debug suites use memory. Only a missing item means signed out. If the keychain cannot be read, preserve the session, report the problem and allow a retry. Local recognition plugins remain available. Sign-out clears the local pair and profile and sends the latest refresh token to the revocation endpoint. A network failure leaves the app signed out locally and reports the failed revocation; its retry submits only the revocation still owed, that of the latest sign-out, and leaves a session signed in since untouched.

## Separate copies of the app

Every build carries the same bundle identifier, and every refresh, sign-in and sign-out replaces the stored credentials. Copies that share one stored pair therefore change each other's session. `CredentialStoreScope` decides once per process which copy runs and keeps their credentials apart.

| Copy | Keychain service | Profile cache |
|---|---|---|
| Installed: a Release build outside a build products directory (`/Applications`, Downloads, the repository's `dist/`) | `ai.slashvibe.desktop.session` | The standard domain |
| Development: a Debug build anywhere, `/Applications` included, or any build run from `Build/Products` | `ai.slashvibe.desktop.session.development` | `ai.slashvibe.desktop.isolated-credentials` |
| A Debug launch that names a preferences domain (the end-to-end run) | None: the pair stays in memory | That domain |

Only credentials are separate. Onboarding, consent and every other preference stay shared, so a development build needs its own sign-in but keeps the machine's setup. All development builds on a Mac share one pair per auth origin.

## Refresh strategy

Concurrent callers share one refresh. Replace both tokens together. On a refresh race, re-read the stored pair and use a newer result if available. Refresh proactively when a readable JWT expiry is at most 60 seconds away. With no readable expiry, wait for a rejection.

Only a 401 on HTTP (including streaming) or a WebSocket handshake triggers refresh and **one** retry with new authorization. An established socket continues without reauthentication. Propagate a second failure, 403, server errors and network failures to the caller.

### When sign-in expires

Clear the session and cached profile on a refresh rejection with `AUTH_UNAUTHORIZED`, `AUTH_TOKEN_INVALID`, `AUTH_TOKEN_EXPIRED`, `AUTH_SIGNED_IN_ELSEWHERE`, `AUTH_ACCOUNT_DISABLED`, `AUTH_ACCOUNT_NOT_ALLOWED` or `AUTH_REFRESH_INVALID`. The account menu distinguishes another Mac signing in, a disabled or ineligible account and an expired session.

A bare 401, a failed business request or an outage preserves the local session.

## Trace a sign-out

Every refresh the app sends and every change to the stored pair leaves one line in the unified log, also in Release builds. A line names a refresh token only by its fingerprint, the first 12 hex digits of its SHA-256. Refresh and revocation lines identify [known sign-out reasons](#when-sign-in-expires) by their fixed codes. They never include tokens, server messages or unrecognized code text.

```text
auth refresh trigger=proactive submitted=3f9a0c12be47 result=success store=keychain(ai.slashvibe.desktop.session,https://auth.example)
auth credentials stored trigger=refresh refresh=c07b5e91d2aa store=keychain(ai.slashvibe.desktop.session,https://auth.example)
```

| Field | Values |
|---|---|
| `auth refresh` `trigger` | `proactive` (the access token is about to expire) or `unauthorized_retry` (after a 401) |
| `auth refresh` `result` | `success`, a known sign-out reason, `network(<URLError code>)`, or the kind of error. A non-2xx response with an unrecognized or unreadable code uses `AUTH_UNKNOWN` |
| `auth credentials` | `stored` (`browser_sign_in`, `refresh`) or `cleared` (`sign_out`, `refresh_rejected`) |
| `store` | The Keychain service and auth origin, or `memory`; the service tells the [copy of the app](#separate-copies-of-the-app) |

A refresh line with neither `stored` nor `cleared` after it left the stored pair as it was. Callers that joined a refresh in flight add no line. A failed revocation leaves an `auth revoke` line. For a forced sign-out, find the `cleared` line, then follow its fingerprint back to the line that stored it.

```bash
/usr/bin/log show --last 1d --style compact --predicate 'subsystem == "ai.slashvibe.desktop" AND category == "auth"'
```

## Backend endpoint configuration

Select one origin per [build environment](../../../Scripts/README.md). Xcode defaults to dev for Debug and QAS for Release. An explicit environment replaces the whole configuration. Invalid or missing origins fail immediately. Enforce the [host allowlist](browser-sign-in.md#host-allowlist) before looking up credentials.

| Service | path | Purpose |
|------|------|------|
| speech-api | `/app/v1/speech/capabilities` | ASR / polish capability discovery |
| speech-api | `/app/v1/speech/scene-rules` | Scene rules (bundled `scene-rules.json` is the fallback) |
| speech-api | `/app/v1/speech/ws` | ASR WebSocket (Bearer validated at handshake) |
| auth | `/app/v1/auth/authorize` | [Browser authorization](browser-sign-in.md) |
| auth | `/app/v1/auth/token` | Exchange authorization code for access and refresh tokens |
| auth | `/app/v1/auth/refresh` | Rotate both tokens |
| auth | `/app/v1/auth/revoke` | Revoke the current session |
| user-api | `/app/v1/user/me` | Current user profile (best-effort) |
| user-api | `/app/v1/update/check` | Update manifest (official build only, and only while signed in) |
| user-api | `/app/v1/account/*` | Plan, credits, catalog, checkout, subscription, card, invoices and billing address ([Account API](../Account/account-api.md#endpoints)) |
