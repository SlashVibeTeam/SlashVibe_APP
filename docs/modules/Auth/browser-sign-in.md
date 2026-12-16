# Signing in through a browser

Sign-in is optional. Open the SlashVibe chooser in the system browser. Google and Apple authenticate through Cognito on the backend. Only SlashVibe credentials reach the app. Using the same email with another provider can open a different account.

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

The avatar menu and Settings share one attempt. Update the account where sign-in began and keep Settings open if active. Leave the browser in front after a callback so the user can read the result and choose when to return. A timeout has no callback page, so bring the main window forward to offer a retry.

| Event | Outcome |
|---|---|
| Already waiting | Prevent a second attempt. Reopen uses the same link, state and PKCE pair in a new tab. |
| Browser will not open | Keep listening and offer the link to copy. Closing this prompt cancels. |
| In-app cancel or browser `access_denied` without an account refusal | Return to idle without an error. Local cancel does not raise the window. Ignore late failures. A late browser redirect may find the port closed. |
| Timeout, incomplete response or exchange failure | Offer a fresh attempt with new state and PKCE after the old listener releases the port. |
| Session expired | Offer sign-in again until success. A disabled or ineligible account gets its own message. |

## How the app verifies a browser response

The desktop app is a public client without a client secret. Each attempt binds the local listener before opening the browser. The returned state identifies the attempt. PKCE binds the authorization code to the app that started it.

### Authorization request

`GET {authOrigin}/app/v1/auth/authorize`, opened by the App in the default browser. The backend may render the sign-in page directly or 302 to the website sign-in page; either way it must call back as described in the table below.

| Parameter | Value |
|------|----|
| `response_type` | `code` |
| `client_id` | `slashvibe-desktop` |
| `redirect_uri` | `http://127.0.0.1:<port>/auth/callback` |
| `code_challenge` | `base64url(SHA256(code_verifier))`, no padding |
| `code_challenge_method` | `S256` (the only one used) |
| `state` | base64url of 16 random bytes, newly generated for each sign-in |
| `ui_locales` | Current app language (`en` or `zh-Hans`). The user’s selection takes priority, followed by macOS preferred languages. |

The chooser, errors and result use the language selected when the attempt starts. Reopening the link preserves it. Send only the resolved language to SlashVibe and keep the callback and result URLs free of language parameters.

Use the port assigned by the kernel on bind. Send exactly the same URI during exchange.

#### Callback

Success: `302 http://127.0.0.1:<port>/auth/callback?code=<code>&state=<state>`.
Failure: `302 http://127.0.0.1:<port>/auth/callback?error=<error>&state=<state>` (for example `access_denied`). `state` is echoed back unchanged.

### Loopback callback (App-side behavior)

Bind only IPv4 loopback before opening the browser. Return 404 for a missing, duplicate or mismatched Host header, wrong port or other paths and continue listening. Stop on the first callback, cancellation or a 300-second timeout.

#### Validate the attempt

Require exactly one matching, single-use `state` before inspecting either `error` or `code`. A mismatch ends the attempt as incomplete. Never accept callbacks from cancelled, expired or completed attempts.

### Token exchange

`POST {authOrigin}/app/v1/auth/token`, `Content-Type: application/json`, in the same style as `/app/v1/auth/refresh`:

```json
{
  "grant_type": "authorization_code",
  "code": "<code>",
  "code_verifier": "<verifier>",
  "redirect_uri": "http://127.0.0.1:<port>/auth/callback",
  "client_id": "slashvibe-desktop"
}
```

Backend requirements: verify that `SHA256(code_verifier)` matches the `code_challenge` from authorization, that `redirect_uri` matches the one from authorization, and that the authorization code is single-use and short-lived (60 seconds).

Success is `200` with the token pair:

```json
{"access_token": "...", "refresh_token": "...", "token_type": "Bearer", "expires_in": 3600}
```

Errors use `{code, message}`. An invalid, expired or reused code or verifier mismatch yields `AUTH_GRANT_INVALID` and requires a fresh attempt. Distinguish connectivity failure from service rejection or a success response missing tokens. On success save the token pair before fetching the optional profile. See [session expiry and refresh](backend-auth.md#refresh-strategy).

### Callback page

The Mac sends an empty HTTP 303 response to the browser. The destination is the configured authorization origin plus `/app/v1/auth/result/success`, `/cancelled` or `/failed` under the same result path. Only send success after validating state, exchanging the code and saving both tokens. Send no query or fragment and set `Referrer-Policy: no-referrer`.

The backend renders the result in the same tab. The user can close the tab or choose “Open SlashVibe” (`slashvibe://open`). No automatic app launch is required. The success page checks a short-lived HttpOnly cookie set when the browser received the authorization code. Visiting a result page clears the marker. A missing or expired marker yields HTTP 410 and directs the user to check the app. The marker only controls the page, grants no access and never changes the Mac session. Only the app shows failure details.

## Host allowlist

Send bearer tokens, refresh tokens and authorization codes only to `slashvibe.ai` and its subdomains over HTTPS or WSS, or to local loopback for testing. Refuse any other recipient before reading credentials.

## Backend address and build variants

Both dev and QAS use the test service and its accounts and quotas. The open-source build disables software updates and shares the same sign-in and Cloud service. Check the allowlist when adding a production origin. Missing authorization endpoints can leave the browser at a 404 until timeout. Local features remain available.

### Local integration testing

Build with `Scripts/build/build_app.sh --env local`. Run the admin backend with a disposable database, `SLASHVIBE_ENV=test`, `HOST=127.0.0.1`, `SLASHVIBE_APP_AUTH_PUBLIC_URL=http://127.0.0.1:3000` and `SLASHVIBE_APP_AUTH_DEV_IDP=true`. On a separate Mac use a reverse SSH forward from the backend host (`-R 127.0.0.1:3000:127.0.0.1:3000`). Keep both ends on loopback so browser cookies and the simulator stay local.

From the Linux checkout, run `./Scripts/testing/run_on_mac.sh user@mac --cognito --filter Auth`. It opens the tunnel for the test run. On the Mac with an existing tunnel, use `TEST_RUNNER_SLASHVIBE_TEST_COGNITO=1 ./Scripts/testing/run_tests.sh --filter Auth`. The opt-in suite drives the browser requests with an ephemeral HTTP session and checks Keychain updates in a temporary test keychain.

For manual checks try both providers, cancellation, refresh, relaunch and logout. Use a dedicated macOS test account for Keychain persistence. An isolated Debug preferences domain tests only the in-memory session. Verify deployed Cognito separately.

For isolated failure tests, stop the backend or tunnel first. The [standalone mock](../../../Scripts/dev/mock_auth_backend.py) uses the same port. Run `--self-test` for protocol checks or select `state-tamper`, `token-error` or `no-redirect` to exercise failures.
