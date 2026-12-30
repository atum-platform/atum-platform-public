# Standard owner-reader verification

Additive `atum.cloud-owner-reader-verification/1`. Frozen cloud-execution and
awareness v1 bytes remain unchanged. The real two-SDK proof found that signing
a fresh companion device does not authenticate the owner's master identity to
that fresh Rust device, and a manually emitted secret request is not a Rust
pending request. Add standard `m.sas.v1` verification before standard Rust
secret sharing. No custom Matrix identity carrier, private key injection,
operator recovery, synthetic trust flag or automatic unknown-master pin is added.

## Trust boundary

The owner consents to the isolated cloud companion. The cloud controller and
authenticated Atum domain are trusted as the disclosed cloud processing boundary;
the Matrix homeserver is not trusted to authenticate an unknown master identity.
The already-trusted native owner SDK and the isolated reader each derive the
three SAS decimal values from their actual standard verifier. Native compares
the two exact tuples through this separate authenticated enrollment channel,
never over Matrix or a renderer/model command. This does not protect against a
compromised disclosed cloud controller/domain; those already hold reader session
and plaintext processing authority. SAS protects the standard Matrix handoff
from substitution within the homeserver/verification transport boundary.

Native uses its own live human SDK and fresh enrollment before and after
comparison, exact owner device, companion device, disclosure and open handoff
window. Reader pins the peer to that same owner user/device. Both require the
same Matrix transaction/flow id and `m.sas.v1`; mismatch, late callback,
withdrawal, account switch or expiry cancels. No compare value is a trust report:
trust remains false until Rust verifies the standard MAC/signature exchange and
the backup private key is actually readable locally. SAS values never enter
renderers, logs, knowledge envelopes, model context or task ports.

## HTTP and authority

Controller `POST /cloud/controller/executors/{executorId}/reader-verification`
has exact body `{flowId,decimal}`. `flowId` is printable ASCII, 1–255 bytes;
`decimal` is exactly three integers, each 1000–9191. It registers one pending
flow for the current exact owner-reader enrollment/session. Exact replay returns
the original outcome; changed tuple under the same flow id is a conflict. A
different live pending flow is refused. Current controller credential, canonical
owner activity/consent/effective entitlement, exact companion binding, active
issued session, current owner device and an open handoff are checked every time.
Expiry is at most 120 seconds and no later than session/handoff expiry. Expired
flows cannot confirm or be revived. Controller `GET` on the same path returns
`{verification:null}` or `{verification:{flowId,expiresAt,state}}`; states are
`pending`, `confirmed`, `cancelled`, `expired`.

Owner `GET /cloud/enrollments/{enrollmentId}/verification` returns
`{verification:null}` or `{verification:{flowId,ownerDevice,deviceId,decimal,
expiresAt,state}}` with the same state set. Owner POST has exact body
`{flowId,ownerDevice,decimal}`. Server checks authenticated owner and current
enrollment/session/handoff authority, compares native and reader tuples exactly,
then permanently confirms or cancels this flow. Exact confirm replay is safe;
a changed tuple after any result conflicts. Response is the same owner view.
This endpoint grants no leases, answering, invocation, occurrence, file or model
authority. It does not mint or rotate a MAS session. MAS participant state is
checked through the existing HTTP boundary before accepting controller/owner
verification operations.

Private durable flow rows are server-owned, inaccessible to anon/authenticated
direct SQL. Disable rollback withdraws this extension without deleting receipt
history. Suspension, consent withdrawal, re-enrollment, owner device change,
handoff/session expiry and stale credentials fence both reads and confirmation.

## Native process port and proof

The isolated reader emits only a correlated `{flowId,decimal}` challenge. Parent
registers it through its controller credential and returns a correlated boolean
only after the owner comparison. Child confirms only the exact still-live
standard verifier. Stop/expiry fails all comparisons and cancels the verifier.
The reader network admits standard Olm-encrypted to-device traffic solely to
the pinned owner device; no room send is enabled. Rust-generated secret requests
must retain their actual pending request ids, and recipient narrowing may only
remove destinations or replace own-user wildcard with this pinned owner device.
Actual secret receipt and decryption must be proven with two separate Rust SDK
processes against the disposable homeserver before claiming the path works.
