# iPhone combined Matrix, Atum account, and Drive grant

The static public MAS client is `01MDQW96M08CJ0D1ZS9C69PAMX`. It has one redirect
URI, `https://api.atumplatform.com/oauth/ios/callback`, and uses no client secret
or dynamic registration. Use the homeserver's MAS discovery and the Matrix
SDK's authorization-code flow with PKCE S256. Supply `urn:atum:account` as
the SDK's additional scope alongside its Matrix API and device scopes.
[Matrix Rust SDK OAuth login](https://matrix-org.github.io/matrix-rust-sdk/matrix_sdk/authentication/oauth/struct.OAuth.html#method.login).

## Phone authorization request

| Parameter | Value |
| --- | --- |
| `client_id` | `01MDQW96M08CJ0D1ZS9C69PAMX` |
| `redirect_uri` | `https://api.atumplatform.com/oauth/ios/callback` |
| `response_type` | `code` |
| `scope` | `openid urn:matrix:client:api:* urn:matrix:client:device:<deviceId> urn:atum:account` |
| `state`, `nonce` | Fresh SDK-generated values, verified on return |
| `code_challenge`, `code_challenge_method` | Fresh SDK challenge and `S256` |
| `prompt` | `select_account` for the first authorization after local sign-out |
| `login_hint` | Omit after sign-out |

Use the SDK attempt's device ID. It must be 10–255 characters from the Matrix
scope-token device alphabet. Send only the stable Matrix scopes in the request.
The phone exchanges the code with the same client ID, redirect URI and matching
`code_verifier`. MAS 1.24 will also exchange a code issued without a
challenge when the exchange omits the verifier. Its static-client
configuration and authorization policy input have no per-client PKCE
requirement. Before activating the audience, capture the installed iPhone
build's outbound authorization request on the disposable realm. Verify it
contains a fresh `code_challenge` and `code_challenge_method=S256`, then
verify the SDK exchanges the resulting code using its matching verifier.
Record the parameter names and outcomes without recording their values,
codes, or tokens.
[MAS token exchange](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/oauth2/token.rs#L464-L478)
· [static client configuration](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/config/src/sections/clients.rs#L59)
· [authorization policy input](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/policy/src/model.rs#L181).

For the first authorization after sign-out, use a fresh
`ASWebAuthenticationSession` with `prefersEphemeralWebBrowserSession = true`
so the new request can reach the login controls without resuming the previous
MAS browser session. MAS 1.24 advertises `login` and parses both
`prompt=login` and `prompt=select_account`. With an active browser session
either value reaches MAS consent for the current account. The combined client uses the native consent
page so the user can choose **Use another account** even when the browser
retains a session. That action signs out the MAS browser session and resumes
the pending grant. For Google, configure the provider's native
`additional_authorization_parameters.prompt` template to send
`select_account` only for this client's downstream `prompt=select_account`.
The other providers retain their native login experience.
[MAS authorization handler and consent](https://github.com/element-hq/matrix-authentication-service/tree/v1.24.0/crates/handlers/src/oauth2/authorization)
· [MAS upstream parameter templates](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/upstream_oauth2/authorize.rs#L110-L170)
· [Apple ephemeral authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/prefersephemeralwebbrowsersession).

## Use and refresh

Use the same access token for Matrix Client-Server APIs, Shell native
`/api/matrix/v1/**`, and the configured Drive ingress. Shell resolves
`/api/matrix/v1/me` by the trusted pair of MAS issuer and subject. Drive looks
up the human and their existing Drive mapping by the same pair. Through their
own confidential readers, both require a fresh active access-token
introspection from the configured MAS issuer, the combined client ID and
the exact normalized scope profile. MAS emits both stable and MSC2967 Matrix
aliases on introspection. Those aliases represent one API scope and one
case-sensitive device ID. Mixed device IDs, extra scopes, and inactive,
expired, wrong-client and refresh tokens cannot authenticate a resource request.
MAS omits `aud` and `iss` for this OAuth access-token response. The reader's
trusted issuer connection and the introspected `client_id` establish the
admission boundary. [MAS 1.24 introspection](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/oauth2/introspection.rs#L239-L258)
· [MAS OAuth access-token response](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/oauth2/introspection.rs#L397-L415).

For staged sign-in, the SDK uses Matrix `/_matrix/client/v3/account/whoami` with
that bearer. Match the server-returned Matrix user ID to the SDK session and
the device ID to the attempt. If the binding endpoint is enabled, a bodyless
`POST /api/matrix/v1/auth/matrix-binding` with that same bearer and no query
returns the existing proof shape with the combined client ID and device ID.
Compare the proof subject to `/me` and the proof device to `whoami`. The
combined bearer also supplies the calling device for end-device-session and
device-bound source authority, so it needs no second authorization header.
A different supplementary bearer is refused. Existing two-token callers
continue to use the [legacy proof contract](matrix-binding.md).

Refresh via MAS's discovered token endpoint, using `grant_type=refresh_token`,
the same `client_id`, and the SDK's latest refresh token. Leave `scope` out of
the refresh request. Rotate the access and refresh tokens as a pair and give
Shell, Drive, and the notification extension the refreshed access token from
the same protected custody. Refresh keeps the grant's subject, device and
scope profile.

## Sign-out and activation

Use MAS's discovered revocation endpoint with the current refresh token,
`token_type_hint=refresh_token`, and the same public `client_id`. MAS checks
client ownership and finishes the OAuth session. Finishing that session
invalidates its access and refresh tokens for Matrix, Shell, and Drive.
Browser-cookie sign-out is separate from OAuth session revocation. Shell and
Drive introspect fresh on protected requests. Pinned Synapse caches successful
introspection for up to two minutes. MAS schedules device removal when it
finishes the session, and Synapse refuses a device-bound bearer once the
device is removed or its cached introspection expires. Public unauthenticated
endpoints and already-authorized requests in flight are outside this check.
[Synapse cache and device verification](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/api/auth/mas.py#L121-L146)
· [MAS session revocation](https://github.com/element-hq/matrix-authentication-service/blob/v1.24.0/crates/handlers/src/oauth2/revoke.rs#L160-L254).

Set `ATUM_MATRIX_IOS_COMBINED_CLIENT_ID` to the registered ID in both Shell
and Drive only after MAS is running the registration and compiled policy in
[deploy/chat/combined-grant](../../../deploy/chat/combined-grant). The
binding endpoint separately respects `ATUM_MATRIX_IOS_BINDING_ENABLED`.
Use the stock MAS v1.24.0 policy sources and OPA 1.13.1 to build the Wasm.
Mount it at `/config/atum-combined.wasm` with the existing MAS config volume.
The module keeps each stock policy entrypoint except the authorization wrapper,
which delegates every other client to MAS verbatim and reuses the stock
Matrix and session checks on the combined profile. Generate a candidate
configuration with
`python3 deploy/chat/combined_grant.py BASE_CONFIG NEW_PRIVATE_CANDIDATE`.
Use the base `mas/config.yaml` and preserve the current ordered overlays.
When staging that base and the Wasm together, render the current signup mode
with `signup_mode.py RUNTIME MODE --apply` and its existing password setting
and mode arguments. The renderer adds the account-choice branch to the
effective `mas/google.yaml`, including saved owner and rollback overlays.
Check and sync with the exact AWS config order before serving any phone grant.
Verify the encrypted backup selection contains `mas/atum-combined.wasm` and
the disposable restore boots. Keep Shell and Drive opt-in values unset until
these checks and the iPhone request check pass.

The broader bearer is an accepted trade-off. The phone, including its
notification extension, holds an access token usable for Matrix, the account
API, and Drive. Theft of that bearer gives the holder all three capabilities
until expiration or session revocation. Keep refresh tokens in SDK custody and
keep all credential values out of logs.
