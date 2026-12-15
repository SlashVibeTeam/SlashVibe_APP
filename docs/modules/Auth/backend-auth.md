# Keeping a cloud session signed in

A user can start dictation and open Billing together just as the access token expires. Both requests share one refresh. A temporary failure must leave the user's account intact.

## Responsibility boundary

Cloud speech, scene rules, profile, update manifests and [billing](../Account/account-api.md) share one sign-in. Business clients provide endpoint and payload handling. They must never read credentials or retry a 401 themselves.

- The session owns [sign-in](browser-sign-in.md), token expiry, refresh and invalidation.
- The authenticated transport checks the destination, attaches credentials and handles a single eligible retry, including WebSocket handshake failures.
- A temporary outage must not sign the user out. See [unrecoverable failures](#when-sign-in-expires) before clearing credentials.

### How the app recognizes a session

All backend clients share one session and transport. A present access token drives the signed-in indicator. A refresh token can recover a missing access token, so the two checks answer different questions. Both tokens use the [app preference domain](../App/persistent-state.md#userdefaults-and-keychain), including the isolated Debug domain during end-to-end tests. Changing the storage keys requires a migration assessment.

## Refresh strategy

Concurrent callers share one refresh. Refresh proactively when a readable JWT expiry is at most 60 seconds away. With no readable expiry, wait for a rejection.

Only a 401 on HTTP (including streaming) or a WebSocket handshake triggers refresh and **one** retry with new authorization. An established socket continues without reauthentication. Propagate a second failure, 403, server errors and network failures to the caller.

### When sign-in expires

Clear both tokens, username and display name and show “Sign-in expired” only when refresh is needed and either condition holds.

- The refresh token is missing.
- Refresh returns `AUTH_UNAUTHORIZED`, `AUTH_TOKEN_INVALID`, `AUTH_TOKEN_EXPIRED` or `AUTH_REFRESH_INVALID` in the backend's `{code, message}` response.

A bare 401, a failed business request or an outage preserves the local session.

## Backend endpoint configuration

Select one origin per [build environment](../../../Scripts/README.md). Xcode defaults to dev for Debug and QAS for Release. An explicit environment replaces the whole configuration. Invalid or missing origins fail immediately. Enforce the [host allowlist](browser-sign-in.md#host-allowlist) before looking up credentials.

| Service | path | Purpose |
|------|------|------|
| speech-api | `/v1/speech/capabilities` | ASR / polish capability discovery |
| speech-api | `/v1/speech/scene-rules` | Scene rules (bundled `scene-rules.json` is the fallback) |
| speech-api | `/v1/speech/ws` | ASR WebSocket (Bearer validated at handshake) |
| auth | `/v1/auth/authorize` | [Browser authorization](browser-sign-in.md) |
| auth | `/v1/auth/token` | Exchange authorization code for access and refresh tokens |
| auth | `/v1/auth/refresh` | Refresh access token |
| user-api | `/v1/user/me` | Current user profile (best-effort) |
| user-api | `/v1/update/check` | Update manifest (official build only, and only while signed in) |
| user-api | `/v1/account/*` | Plan, credits, catalog, checkout, subscription, card, invoices and billing address ([Account API](../Account/account-api.md#endpoints)) |
