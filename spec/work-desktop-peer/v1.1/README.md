# `atum.work-desktop-peer/1.1`: proven peers and the target's online check

Version 1 lets one of an owner's Macs publish an address and mint a 90-second assertion that another of their Macs accepts. It trusted the account session for which Mac was asking, and a target had no way to ask later whether the peer still stood. Version 1.1 (`REQ-MULTIMAC-T3-FAILOVER-01`, "Revocation ships with control") closes both gaps. Version 1 shapes live in `packages/protocol/src/work-desktop-peer.ts` and do not change.

All operations are `POST /api/matrix/v1/device-services` with the owner's bearer.

## Signed requests

A 1.1 request is the version 1 request plus `contract: "1.1"` and `proof: {payload, signature}`.

| Payload field | Value |
|---|---|
| `operation` | The request's operation |
| `owner` | The signed-in principal |
| `deviceServiceId`, `enrollmentEpoch` | The Mac that signs, at its current epoch |
| `bodyDigest` | Lowercase hex SHA-256 of the canonical JSON of the whole request without `proof` |
| `nonce` | 22 to 128 base64url characters, fresh for each request |
| `expiresAt` | Epoch seconds. Sign about 60 seconds ahead, 120 is the limit |

Canonical JSON is compact, with keys sorted. The Mac's enrolled identity key signs these bytes with ES256. The signature is P1363 r||s in unpadded base64url:

```text
utf8("atum.work-desktop-peer.v1.1\0PossessionProof\0") || utf8(canonicalJson(payload))
```

`proof-vectors.json` holds real signatures. Every client and server implementation must reproduce `signedBytesHex` and agree with `valid`.

## Caller kind

Assertion claims are the version 1 claims plus `caller.kind`, written only by the platform. `desktop` carries the Mac's enrollment epoch. `mobile` carries epoch 0 and comes only from the mobile route. The JWT header, issuer, audience and 90-second life are unchanged, so a version 1 target that ignores unknown claims keeps working. A 1.1 target must keep the kind with the grant.

## The online check

`work_desktop_peer_check` is signed by the **target** Mac. `binding` is what the target kept from the verified assertion: `assertionId`, `callerKind`, `callerId`, `callerEpoch`, `targetEnrollmentEpoch`, `routeEpoch` and `environmentId`. Success is `{ok, assertionId, checkedAtMs}` and covers one action.

| Answer | Status | The target must |
|---|---|---|
| success | 200 | allow this one action |
| `binding_revoked`, `company_host_restricted`, `caller_denied`, `capability_off` | 403 | refuse, close the peer's streams and revoke its grants and sessions |
| `target_unavailable` | 409 | refuse and keep the pairing. The target's own host publication is missing or expired |
| `bad_proof` | 403 | refuse, keep the pairing, then check its own enrollment |
| `desktop_peer_policy_unavailable`, or no answer | 503 | refuse and keep the pairing |

For a phone the platform also re-reads the account session the phone used when the assertion was minted, whether that account is locked, and the phone capability switch and audience. An older phone sign-in does not name its device. Such a binding covers every session of that app for the account and ends when any one of them ends.

## Database functions (slice P1)

All are `security definer`, granted to `service_role` only. `p_owner` always comes from the verified bearer. Refusals are returned as `{"error": code}`. A raised error means unavailable.

**`atum.work_desktop_peer_signed(p_owner uuid, p_input jsonb, p_proof jsonb, p_verified_key_id text, p_assertion_id uuid) returns jsonb`**

1. Lock the caller's `device_services` row. Refuse `caller_denied` unless it is active and owned by `p_owner`.
2. Refuse `bad_proof` unless the row's epoch and `identity_key_id` equal `p_proof.enrollmentEpoch` and `p_verified_key_id`, and `p_proof.expiresAt` is still ahead.
3. Spend `(device, p_proof.nonce)` in this transaction. Refuse `proof_replayed` when it was already spent. Keep a spent nonce past its proof's expiry.
4. Apply `p_input` as `atum.work_desktop_peer` does today, with the same answers, and refuse `company_host_restricted` when either side is a company host.
5. For a mint whose target is active, online, unrestricted and has a current host, store a binding under `p_assertion_id` with the owner, kind `desktop`, caller and epoch, target and epoch, route and environment. `p_assertion_id` is null for other operations.

**`atum.work_mobile_sync_mint(p_owner uuid, p_target uuid, p_caller uuid, p_assertion_id uuid, p_session jsonb) returns jsonb`** answers exactly like `atum.work_mobile_sync_hosts(p_owner, p_target)`. Under the same condition as step 5 it stores a binding of kind `mobile`, epoch 0, with `p_session` = `{masUser, clientId, sessionIds}`.

**`atum.work_desktop_peer_check(p_owner uuid, p_target uuid, p_binding jsonb, p_verified_key_id text) returns jsonb`** changes nothing. It refuses, in order:

1. `caller_denied` unless the owner is an active person.
2. `bad_proof` unless the target is that owner's active Mac with this identity key id.
3. `binding_revoked` when no stored binding has this assertion id, owner and target, any field differs, the binding expired, or a desktop caller is no longer active at its epoch.
4. `company_host_restricted` when the target or a desktop caller is a company host.
5. `target_unavailable` when the target has no current host, and `binding_revoked` when its host has another route epoch or environment.

Otherwise it answers `{ownerPrincipal, binding, session}`, where `binding` has exactly the seven request fields and `session` is the stored reference for a phone and null for a Mac.

Bindings end on device revocation, a new enrollment epoch, a new route epoch or environment, host withdrawal, company restriction and account deletion. They also need a fixed maximum life. 30 days matches the longest peer session.

## Cutover

1. Apply the P1 migration. It must exist before the Shell that calls it, because phone minting uses `work_mobile_sync_mint` at once.
2. Deploy Shell with `ATUM_WORK_DESKTOP_PEER_LEGACY_UNSIGNED=true` while installed desktops still send version 1 requests.
3. Release the desktop and Work builds that sign, store bindings and check.
4. Remove the variable. Unsigned publication and minting then answer `proof_required`. This is also the default when the variable is missing or has any other value.

## Checks

```bash
pnpm --filter @atum/protocol build
node spec/work-desktop-peer/author-pack-1.1.mjs --check
python3 spec/_tools/contract_pack.py spec/work-desktop-peer/v1.1
node spec/_tools/contract_pack.mjs spec/work-desktop-peer/v1.1
```
