# D1 native profile for atum.account-deletion/1

This profile specifies the iPhone implementation of the
[frozen v1 wire contract](v1/README.md). It supersedes the provider-prompt
guidance in §3.2 and the request-time Matrix settlement guidance in §4 for D1.
The endpoint, payload, error and fixture formats stay pinned to v1.

## P1 iPhone reauthentication

1. The signed-in app reads the deletion status and receives a one-use
   `reauthNonce`. Each deletion reauth grant starts a new
   `ASWebAuthenticationSession` with `prefersEphemeralWebBrowserSession = true`
   set before starting it. The session must start without cookies for either MAS
   or the upstream provider. The release build must use this flow without a
   shared-browser fallback. [Apple Authentication Services](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/prefersephemeralwebbrowsersession)
2. Use the active bearer's registered iPhone client (legacy domain or combined),
   Authorization Code with PKCE S256, its registered callback, `scope=openid`,
   `prompt=login` and `nonce=reauthNonce`. Preserve the normal state
   and callback verification. Stock MAS preserves the downstream prompt in
   template parameters. The Google overlay maps `login` to `select_account`.
   Provider account selection is a user-interface prompt. Fresh credentials
   depend on the cookie-free session.
   [MAS authorize.rs, lines 111–174](https://github.com/element-hq/matrix-authentication-service/blob/c7c13a2137f03abcff2e7619f4a10611c0cd5f9a/crates/handlers/src/upstream_oauth2/authorize.rs#L111-L174)
3. Send the signed MAS ID token with the original account bearer. The server
   verifies the signature, issuer, audience, subject, expiration and the
   nonce bound to that principal and client. The stock `auth_time` must be in a
   later second than nonce issuance and no more than 300 seconds old at SQL
   validation, with up to five seconds of future clock skew. For an upstream
   login, MAS records its callback flow's time as the browser authentication.
   [MAS session.rs, lines 519–553](https://github.com/element-hq/matrix-authentication-service/blob/c7c13a2137f03abcff2e7619f4a10611c0cd5f9a/crates/storage-pg/src/user/session.rs#L519-L553),
   [MAS OAuth2 claims, lines 65–72](https://github.com/element-hq/matrix-authentication-service/blob/c7c13a2137f03abcff2e7619f4a10611c0cd5f9a/crates/handlers/src/oauth2/mod.rs#L65-L72)

The combined MAS policy permits the configured client to request exactly
`openid` in an authorization-code flow with a user. Stock MAS requester and
session limits apply. MAS 1.24 does not expose the nonce or prompt to its
authorization policy. The deletion endpoint verifies the nonce and the other
ID-token claims against the active account and its bearer. A combined-client
access token issued with only `openid` lacks the Matrix and account scopes
required of the combined bearer.

The server trusts the released app to open the ephemeral session. Its ID token
proves MAS recorded authentication for the nonce after issuance. MAS can record
the same timestamp if a custom client supplies an existing upstream browser
session. The trust assumption is acceptable for someone holding an unlocked
phone and operating the stock app, provided that person lacks the owner's
provider credentials or ability to approve a fresh credential prompt. A client
that can extract the bearer or drive its own OAuth grant, or a person who can
satisfy the provider's prompt, falls outside that threat model. Slice P1 owns
the iPhone implementation and real-device verification. D1 stays off until the
phone proof and the other [release gates](../../docs/operations/account-deletion.md#queue-and-release-gates) pass.

## Request-time Matrix fence

After SQL acceptance, the service locks the MAS user, confirms that their
OAuth2 and compatibility sessions are finished, confirms native Synapse
suspension for the canonical Matrix ID and waits for the Drive drain before
issuing the `202`. Retry an incomplete fence with the original bearer and the
unchanged body. The pending request and receipt recovery use the same route.
Staff still owns deactivation and erasure in S8.

Synapse suspension denies ordinary room sends, invites, joins, knocks and
profile writes independently of cached MAS introspection. Reads and operations
outside the suspension checks can use a cached positive introspection until
token expiry, device removal, or expiry of the cache entry, whichever comes
first. The pinned cache retains a successful response for two minutes after
completion. An introspection already in flight at the MAS lock can complete
after that lock, and an already authorized Matrix request can complete after
suspension. See the [operations spec](../../docs/operations/account-deletion.md#matrix-fence)
for the pinned handlers and known limits.
