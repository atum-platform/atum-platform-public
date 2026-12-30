# Atum claims v1 (provisional)

`atum.claims/1` is the storage- and language-neutral contract for connecting an
account that already exists in an integrated app to an Atum account. A claim is
a short-lived invitation to link one app-local account. It is not an identity
credential and cannot create, reserve, discover, authenticate, or merge an Atum
account by itself.

This directory is the normative source for the provisional profile:

- [`claims.schema.json`](claims.schema.json) defines request, response, error,
  and lifecycle payloads using JSON Schema 2020-12.
- [`openapi.yaml`](openapi.yaml) documents HTTP operations and authentication
  context using OpenAPI 3.1.
- [`state-machine.md`](state-machine.md) defines transitions, replay behavior,
  and concurrency invariants.
- [`errors.md`](errors.md) maps stable wire errors to HTTP status and retry
  behavior.
- [`threat-model.md`](threat-model.md) records trust boundaries and mandatory
  mitigations.
- [`conformance/vectors.json`](conformance/vectors.json) contains canonical
  valid and invalid examples.
- [`conformance/validate.py`](conformance/validate.py) is a non-TypeScript
  black-box validator for the schemas, fixtures, and local OpenAPI references.
- [`browser/reference-bootstrap.mjs`](browser/reference-bootstrap.mjs) is a
  framework-neutral reference for synchronously removing a claim fragment
  before same-origin exchange. It is not an Atum route or published SDK.

The bootstrap intentionally fails before exchange if browser history cleanup
does not remove the fragment. A host catching that generic failure must render
no claim UI, log no URL or exception detail, and hard-navigate to the same clean
redemption path if the fragment remains visible. A conformant inspect response
must never echo raw claim-token material.

Run the portable conformance check from the repository root:

```bash
python3 -m pip install -r spec/claims/v1/conformance/requirements.txt
pnpm test:claims
```

It requires Python 3.11+. Its two validator dependencies are pinned in
`conformance/requirements.txt`; the script does not import Atum application
code or connect to a database.

## Compatibility status

The profile name is provisionally fixed as `atum.claims/1`, but this P1
artifact is not yet a published compatibility promise. Implementations must not
advertise support until the profile is assigned to an immutable release and the
platform registration explicitly enables it.

Within a published major profile:

- new optional fields may be added;
- unknown fields remain rejected unless a future schema explicitly opens an
  extension point;
- new required fields, new terminal-state meaning, weaker privacy guarantees,
  or changed security semantics require a new major profile and dual-support
  window;
- an implementation validates the exact schema/profile it advertises, rather
  than silently accepting the newest available schema.

## Protocol invariants

1. Caller app identity and the redeeming Atum user come from authenticated
   server context, never request fields.
2. `external_account_ref_hash` is 32 bytes of app-owned keyed or randomly
   mapped pseudonym material, encoded as unpadded base64url. An unsalted hash of
   a predictable local ID is not sufficient. Raw app account IDs and contact
   data are forbidden.
3. Atum generates the raw claim token with at least 256 bits of entropy and
   returns it only from the first successful `claim.create` result.
   `redemption_uri` is returned without a query or fragment; the app appends
   `#<claim_token>` immediately before navigation and never sends the token as a
   query parameter.
4. Redemption requires a normal upstream-authenticated Atum session, active
   platform membership, CSRF protection, possession-bound browser state, and
   explicit confirmation. Those controls are transport/runtime requirements,
   not user-writable JSON fields.
5. The server MUST resolve the possession-bound nonce established by
   `claim.inspect` and compare its claim ID to the `claim_id` in
   `claim.redeem`. A missing, expired, account-swapped, or mismatched binding
   fails closed with no link, installation, audit, or outbox side effect.
6. Only `pending -> redeemed` creates or reactivates an installation/link.
7. The app is not synchronously called during redemption. A signed,
   idempotently consumed `claim.redeemed` lifecycle event delivers the result.
8. No payload contains an Atum global user ID, upstream subject, email, phone,
   raw app-local identifier, or data belonging to another app.
9. `pairwise_subject` is the opaque app-specific token Atum mints as
   `ps_` plus exactly 32 bytes of unpadded base64url. It is deliberately not a
   UUID: consumers validate the exact token form and must never reinterpret it
   as an Atum user identifier.

Idempotency keys are scoped to the authenticated app version and operation;
they are never shared across `claim.create`, `claim.redeem`, or `claim.revoke`.

## Signed lifecycle transport

`ClaimRedeemedEvent` is carried inside the frozen `atum.app-lifecycle/1`
envelope at `spec/lifecycle/v1`. Before an app applies it, the receiver verifies
Ed25519 over the exact signed bytes, then binds issuer, audience, purpose,
operation, app version, issued/expiry times, key ID, and replay ID. A bearer is
channel authentication only and never enables an unsigned fallback. The frozen
pack defines rotation overlap, verification order, bounds, and mandatory
negative vectors.
