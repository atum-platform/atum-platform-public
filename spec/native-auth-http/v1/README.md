# Synthetic native auth HTTP contract v1

The Shell Vitest suite executes the actual native and browser `/me` and Drive
account routes. It exercises the 0424 handled and named resolver branches, no
available Matrix profile, and both missing-0424 fallbacks through the PostgREST
error adapter. The route rejects a resolver identity that does not match the
verified issuer and subject or has a noncanonical principal UUID. The MAS and
SQL boundaries are deterministic in-process doubles.
The test also verifies malformed identities and admission failures, projected
agent identity, both beta audiences, and native/web Drive projection. The
throttled `/me` sample exercises the domain SQL error adapter and retry header
with an injected storage limit.

After committing any producer or generator changes, regenerate from the repo
root. Build workspace dependencies first, as the normal Shell test lane does.

```sh
ATUM_WRITE_NATIVE_AUTH_FIXTURES=1 pnpm --filter shell exec vitest run src/lib/__tests__/native-auth-contract.test.ts
pnpm --filter shell exec vitest run src/lib/__tests__/native-auth-contract.test.ts
```

Commit the two generated files together. `PROVENANCE.json` records the tested
source revision and the response bundle hash. Normal Vitest regenerates the
responses in memory and compares the exact output with the committed bundle.
Each case records HTTP status, content type, an optional retry header and the
exact JSON body as text. The bundle uses synthetic identities and public
issuer-shaped URLs. It contains no request headers, credentials, or live data.
Copy the two JSON files to the phone checkout's
`ios/Tests/Fixtures/native-auth-http-v1` as a pair and use its provenance check
with `--platform-pack spec/native-auth-http/v1` resolved from the platform checkout.

The read-only registration check takes a phone checkout as input.

```sh
python3 deploy/chat/verify_ios_registration.py <phone-checkout>
```

It checks the MAS registry and registration modules, the phone's Matrix,
account and Drive client literals and scopes, Shell key names, and the
checked-in Drive admission values. Optionally provide a local Shell dotenv
export with `--admission-config` to check its iOS admission IDs and issuer.
The proof prints fixed redacted output and makes no network requests. Run the
installed-phone sign-out and sign-in release check separately to exercise
hosted registration and associated-domain behavior.

## Initial verification

The checked-in v1 export has 24 responses. The generator and the focused Shell
Vitest suite passed, including the existing native and browser composition
tests. Shell typecheck and the Matrix authority, iOS admission, agent lock,
and cloud-domain Node tests passed. The local agent identity projection keeps
accepting both UUID spellings that PostgreSQL normalizes. The checked-in registration proof passed
and refused a temporary phone checkout with a mismatched Matrix client ID.
