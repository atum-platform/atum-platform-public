# `atum.google-connection/1`: account-level Google custody and Main cloud parity

- **Row:** H-G / CP-P4 account-level Google Web OAuth custody and Main-agent cloud parity. Authored on 2026-10-15.
- **Providers:** Platform Shell callback and sealed custody; DA enrollment/turn authority.
- **Consumers:** S-A controller Google broker; S-B desktop; mobile.
- **Boundary:** contract and synthetic fixtures only. No OAuth client, secret, migration, callback, provider request, route activation or production data change is included.

## Authority and custody

The owner connects once through a Web OAuth client and PKCE in the system browser.
The Shell exchanges the code; the authorization code never enters a JSON message
or log. The refresh credential is durable only as ciphertext sealed with a
Shell-held key that never enters the database. The only plaintext refresh
credential exists ephemerally in Shell memory. A controller or desktop broker
receives at most a one-hour access token in memory; the sandbox receives neither.

Owner and agent identity are derived from the authenticated bearer, route and
current executor/invocation. Requests cannot name them. Controller token minting
requires the current live term and invocation. Disconnect remains `revoking`
until Google revocation is confirmed; an unknown result is `attention`, never
false success.

## Main-only launch and one-way latch

Until P-D12 is approved, the only eligible agent role is canonical Main. Every
other agent gets `not_eligible`; the contract contains no arbitrary allowlist
input. The first token mint or a desktop latch report moves `none → latched`.
Disconnect never clears it. A ready connection or durable latch means
`google_protected_only`; desktop/mobile must surface that managed-model and
tool consequence rather than silently preserving the ordinary picker.

The cloud grant amendment is `atum.cloud-execution/1.8`. It starts an eligible
turn on the protected route before any Google bytes are read, which protects the
first read and every subsequent model call without widening an H-M grant to an
arbitrary alias set.

## Writes and rollback

The connection contract does not authorize a Google side effect. Google writes
retain the existing two-turn rule: first return the exact draft, then execute
only in a later owner-started turn. Rollback turns off token mint/connect routes
and leaves the durable latch. The old local Desktop-client grant remains the
documented two-week fallback; deleting it is a later acceptance step.

Cloud ChatGPT subscription credentials are absent by design. Local ChatGPT is
unchanged.
