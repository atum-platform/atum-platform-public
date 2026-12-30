# `atum.device-service/1`: enrollment, controller keys, envelopes, messages, timings and ledger states

- **Row:** S1 C0 (one agent everywhere). Authored by the launch coordinator on 2026-10-04 as part of the one contracts PR (P-1).
- **Provider(s):** DA (WS-1): registry, controller keys, routes; CX hub (WS-3a): controller side of the protocol.
- **Consumer(s):** Desktop device service (WS-3b, WS-4); CX controller (WS-2, WS-3a).
- **Status:** unmerged v1 candidate; frozen only when merged. `contract.json` uses the checker's `frozen` enum for a pin-ready candidate, not evidence of merge or deployment. It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.
- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson` (NFC, sorted keys, no whitespace, safe integers). atum-app vendors this pack's fixtures with their pinned SHA under `packages/device-protocol/fixtures/<pack>/`.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

This pack freezes the protocol between a Mac's **device service** and the cloud controller's **device hub** (S1 build plan §3.3), plus the DA enrollment registry and controller signing keys. It is C0 data only: shapes, signing rules, timings, the admission order, and the ledger and connection state machines.

A Mac dials out over `wss://devices.atumplatform.com/v1` (dev builds may use an SSM port-forward to `ws://127.0.0.1:<port>`). Device keys are **P-256 in the Secure Enclave** (a deliberate departure from the plan's Ed25519, which the Secure Enclave does not support); the controller key is **Ed25519**. Every frame is a signed envelope, and every `Execute` passes a ten-step admission order on the device before anything runs.

## Envelopes and signing

An envelope is `{v:1, type, body, kid, sig}`. The signed bytes are `utf8("atum.device-service.v1\u0000" + type + "\u0000") || utf8(canonicalJson(body))`. Devices sign ES256 (P-256, SHA-256) as IEEE P1363 `r||s`, 64 bytes, unpadded base64url; the controller signs Ed25519. A key ID is the unpadded base64url SHA-256 of the SPKI DER. The `signing.signers` map says which key signs each type.

`helloHash`, `commandHash` and `approvalHash` are the base64url SHA-256 of those same signed bytes. `vectors.hashes`, `vectors.signatures` and `vectors.canonical` are worked examples; `public-keys.json` holds the public halves of the throwaway test keys that sign every fixture (the private halves are never published).

## Keys, enrollment and rotation

The `identity` key (`.privateKeyUsage`) signs Hello, receipts and origin assertions; the `approval` key (`.privateKeyUsage + .userPresence`) signs enrollment, rotation, approvals and standing grants. `EnrollDevice` is double-signed (identity and approval); a rotation is triple-signed and must carry a `previousApproval` signature by the stored approval key. DA verifies the chain in route code with `crypto.verify('sha256', …, {dsaEncoding:'ieee-p1363'})`. The `case.enroll` fixtures pin first enrollment, rotation and every refusal (wrong owner, unauthorized rotation, epoch skip, conflict).

## Admission order and timings

On every `Execute` the device runs the ten-step order (controller key pinned and signature valid; connection current; epochs current; grant live; strictly increasing `seq`; unseen `commandId`; `argsHash` matches; within `admitBy` on a monotonic clock with ±30 s skew; `origin_not_mine` bound to the local origin log; effect classified and approved if protected). Any failure yields a `refused` Receipt with the ledger at `not_started`. The `case.execute`, `case.grant`, `case.renew`, `case.revoke` and `case.approval` fixtures assert the accepted paths as invariants and carry a refusal for every `Refusal` reason. Timings (admission 15 s, approval 60 s one-use, heartbeat 5 s, authority window 15 s, dedupe 7 days) are in `parameters`.

## Routes

```
{
  "owner": {
    "native_base": "/api/matrix/v1",
    "operations": {
      "POST /device-services": [
        "enroll.request",
        "device_service.response"
      ],
      "GET /device-services": [
        null,
        "device_services.list.response"
      ],
      "DELETE /device-services/{deviceServiceId}": [
        null,
        "device_service.response"
      ]
    }
  },
  "public": {
    "GET /api/matrix/v1/cloud/controller-keys": [
      null,
      "controller_keys.response"
    ]
  },
  "controller": {
    "base": "/api/matrix/v1/cloud/controller",
    "operations": {
      "POST /devices": [
        "devices.list.request",
        "devices.list.response"
      ]
    }
  },
  "device_hub": {
    "url": "wss://devices.atumplatform.com/v1",
    "dev_fallback": "ws://127.0.0.1:<port>/v1 (dev builds only, SSM port forwarding)",
    "frames": "JSON text frames carrying one envelope each; binary frames only for artifact chunks (README §3.4)"
  }
}
```

## Messages

| Message | Direction | Fixtures |
|---|---|---|
| `frame.Hello` | device → controller | 1 accept, 1 reject |
| `frame.Challenge` | controller → device | 1 accept, 0 reject |
| `frame.Proof` | device → controller | 1 accept, 0 reject |
| `frame.Ready` | controller → device | 1 accept, 1 reject |
| `frame.TurnGrant` | controller → device | 2 accept, 2 reject |
| `frame.GrantAck` | device → controller | 2 accept, 0 reject |
| `frame.Execute` | controller → device | 2 accept, 3 reject |
| `frame.Renew` | controller → device | 1 accept, 0 reject |
| `frame.Receipt` | device → controller | 3 accept, 1 reject |
| `frame.StatusQuery` | controller → device | 1 accept, 0 reject |
| `frame.Status` | device → controller | 1 accept, 0 reject |
| `frame.Cancel` | controller → device | 1 accept, 0 reject |
| `frame.Revoke` | controller → device | 1 accept, 0 reject |
| `frame.Stop` | device → controller | 1 accept, 0 reject |
| `frame.OriginReceipt` | device → controller | 1 accept, 0 reject |
| `frame.Approve` | device, local only | 1 accept, 1 reject |
| `artifact_chunk.header` | device → controller | 1 accept, 0 reject |
| `enroll.request` | owner → DA | 2 accept, 1 reject |
| `device_service.response` | DA → owner | 1 accept, 1 reject |
| `device_services.list.response` | DA → owner | 1 accept, 0 reject |
| `controller_keys.response` | public | 1 accept, 0 reject |
| `devices.list.request` | controller → DA | 1 accept, 1 reject |
| `devices.list.response` | DA → controller | 1 accept, 0 reject |
| `error.response` | DA → any caller | 1 accept, 0 reject |
| `case.grant` | test vectors | 14 accept, 2 reject |
| `case.execute` | test vectors | 25 accept, 8 reject |
| `case.renew` | test vectors | 6 accept, 1 reject |
| `case.revoke` | test vectors | 4 accept, 1 reject |
| `case.approval` | test vectors | 7 accept, 1 reject |
| `case.enroll` | test vectors | 13 accept, 2 reject |
| `vectors.canonical` | test vectors | 1 accept, 0 reject |
| `vectors.hashes` | test vectors | 1 accept, 0 reject |
| `vectors.signatures` | test vectors | 1 accept, 0 reject |
| `vectors.public_keys` | test vectors | 1 accept, 0 reject |

## State machines

- **`ledger`**: states `not_started`, `started`, `completed`, `failed_no_effect`, `unknown`, `refused`; terminal `completed`, `failed_no_effect`, `unknown`, `refused`.
- **`connection`**: states `closed`, `hello_sent`, `challenged`, `ready`, `status_exchanged`; terminal (none).
- **`enrollment`**: states `absent`, `active`, `revoked`; terminal `revoked`.

## Parameters (frozen)

```
{
  "admission_ms": 15000,
  "approval_ms": 60000,
  "heartbeat_ms": 5000,
  "authority_window_ms": 15000,
  "skew_ms": 30000,
  "dedupe_days": 7,
  "grant_max_ms": 1800000,
  "preauth_ms": 10000,
  "connections_per_ip_per_minute": 10,
  "max_payload_bytes": 1048576,
  "execute_per_second": 10,
  "execute_per_turn": 600,
  "protected_prompts_per_minute": 3,
  "denials_before_auto_refuse": 3,
  "status_max_commands": 256,
  "output_max_code_points": 65536,
  "artifact_max_bytes": 8388608,
  "artifacts_max": 16,
  "reconnect_backoff_min_ms": 1000,
  "reconnect_backoff_max_ms": 30000
}
```

## Reserved migration numbers

- **0180** — WS-1: atum_private.device_services, atum_private.cloud_controller_signing_keys (reserved as 0176 in C0; renumbered because 0174-0177 were taken by other lanes).

No SQL ships in C0; these numbers are reserved so the lanes do not collide. If another lane lands first, renumber at merge — the migrations are additive and independent.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
