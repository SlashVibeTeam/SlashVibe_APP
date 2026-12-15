# Signing in through a browser

Sign-in is optional. The app implements browser sign-in, but the last documented backend status was **mock only**. Before relying on new sign-ins, verify that both `/v1/auth/authorize` and `/v1/auth/token` are live in the target environment. A [local mock test](#local-integration-testing) cannot establish deployment.

The browser lets the user authorize SlashVibe. The app receives a one-time code, checks that it belongs to the current attempt and exchanges it for credentials. The [shared session](backend-auth.md) then handles authenticated requests.

## What works without signing in

| Capability | Signed out | Signed in |
|------|--------|--------|
| Onboarding, devices, Agent monitoring, plugins, speech recognition plugins, dictation pipeline | Available | Available |
| SlashVibe Cloud recognition (official and open-source builds) | Labeled "(sign-in required)" in Settings; pressing the voice key prompts sign-in or connecting a speech recognition plugin | Available |
| Remote scene rules | Built-in rules are used | Fetched after sign-in |
| Software update check (official build) | No check, no error, and no check entry shown in Settings | Periodic check |
| Software update check (open-source build) | Not wired up | Not wired up |

Onboarding offers sign-in first: a signed-out user starts on an account page with one sign-in card, which gives way to the permission page once signed in. Next leaves the page signed out, after naming what stays unavailable; Back on the permission page reopens it.

Finish onboarding to start local services. Official update checks also require a signed-in account.

## Sign-in state

The avatar menu and Settings share one attempt. Display results where sign-in began. Return to the main window on a browser result or timeout. Keep Settings open if active.

| Event | Outcome |
|---|---|
| Already waiting | Prevent a second attempt. Reopen uses the same link, state and PKCE pair in a new tab. |
| Browser will not open | Keep listening and offer the link to copy. Closing this prompt cancels. |
| In-app cancel or browser `access_denied` | Return to idle without an error. Local cancel does not raise the window. Ignore late failures. A late browser redirect may find the port closed. |
| Timeout, incomplete response or exchange failure | Offer a fresh attempt with new state and PKCE after the old listener releases the port. |
| Session expired | Offer sign-in again until success. Existing tokens keep their storage keys. |

## How the app verifies a browser response

The desktop app is a public client without a client secret. Each attempt binds the local listener before opening the browser. The returned state identifies the attempt. PKCE binds the authorization code to the app that started it.

### Authorization request

`GET {authOrigin}/v1/auth/authorize`, opened by the App in the default browser. The backend may render the sign-in page directly or 302 to the website sign-in page; either way it must call back as described in the table below.

| Parameter | Value |
|------|----|
| `response_type` | `code` |
| `client_id` | `slashvibe-desktop` |
| `redirect_uri` | `http://127.0.0.1:38617/auth/callback` |
| `code_challenge` | `base64url(SHA256(code_verifier))`, no padding |
| `code_challenge_method` | `S256` (the only one used) |
| `state` | base64url of 16 random bytes, newly generated for each sign-in |

#### Redirect URI the backend must register

```text
http://127.0.0.1:38617/auth/callback
```

The backend must match `redirect_uri` **exactly** (including port and path). Register only `127.0.0.1`, not `localhost`.

#### Callback

Success: `302 http://127.0.0.1:38617/auth/callback?code=<code>&state=<state>`.
Failure: `302 http://127.0.0.1:38617/auth/callback?error=<error>&state=<state>` (for example `access_denied`). `state` is echoed back unchanged.

### Loopback callback (App-side behavior)

Bind the registered address before opening the browser. If the port is occupied, show the port and leave the browser closed. Return 404 for other paths and continue listening. Stop on the first callback, cancellation or a 300-second timeout.

#### Validate the attempt

Validate the single-use `state` before inspecting either `error` or `code`. A mismatch ends the attempt as incomplete. Never accept callbacks from cancelled, expired or completed attempts.

### Token exchange

`POST {authOrigin}/v1/auth/token`, `Content-Type: application/json`, in the same style as `/v1/auth/refresh`:

```json
{
  "grant_type": "authorization_code",
  "code": "<code>",
  "code_verifier": "<verifier>",
  "redirect_uri": "http://127.0.0.1:38617/auth/callback",
  "client_id": "slashvibe-desktop"
}
```

Backend requirements: verify that `SHA256(code_verifier)` matches the `code_challenge` from authorization, that `redirect_uri` matches the one from authorization, and that the authorization code is single-use and short-lived (recommended ≤ 60 seconds).

Success is `200` with the token pair:

```json
{"access_token": "...", "refresh_token": "...", "token_type": "Bearer", "expires_in": 3600}
```

Errors use `{code, message}`. An invalid, expired or reused code or verifier mismatch yields `AUTH_GRANT_INVALID` and requires a fresh attempt. Distinguish connectivity failure from service rejection or a success response missing tokens. On success save the token pair before fetching the optional profile. See [session expiry and refresh](backend-auth.md#refresh-strategy).

### Callback page

Wait for validation and exchange before reporting success, cancellation or failure to the browser. Only the app shows details. Use Chinese if it ranks first in `Accept-Language` (earlier wins ties), otherwise English. Load no third-party resources.

Offer and automatically open `slashvibe://open` to return to the app. Browsers may require confirmation. Ignore other deep links.

## Host allowlist

Send bearer tokens, refresh tokens and authorization codes only to `slashvibe.ai` and its subdomains over HTTPS or WSS, or to local loopback for testing. Refuse any other recipient before reading credentials.

## Backend address and build variants

Both dev and QAS use the test service and its accounts and quotas. The open-source build disables software updates and shares the same sign-in and Cloud service. Check the allowlist when adding a production origin. Missing authorization endpoints can leave the browser at a 404 until timeout. Local features remain available.

### Local integration testing

Both authorization and token endpoints must be available for a new sign-in. Passing the mock verifies the local contract. Deployment and existing-token compatibility require separate checks against the real service.

Use `build_app.sh --env local` with [the mock backend](../../../Scripts/dev/mock_auth_backend.py). Its `--self-test` checks PKCE, single-use codes, exact redirects and refusal to redirect unregistered clients. Modes `state-tamper`, `token-error` and `no-redirect` exercise failure paths.

Builds sharing `com.slashvibe.desktop` can overwrite real preferences and tokens. Quit the installed app and export its defaults before testing. Quit the test build and verify the backup before clearing the test domain and importing the backup. Import alone merges keys and can leave mock credentials behind.
