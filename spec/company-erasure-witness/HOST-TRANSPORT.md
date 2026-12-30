# S5 enrolled-host witness transport

Built locally, awaiting coordinator assembly and activation. This additive host
transport uses POST `/api/matrix/v1/cloud/host/company`. The frozen D0 process
request schema stays closed. The server accepts a host Authorization bearer,
`X-Atum-Computer`, `X-Atum-Incarnation`, `X-Atum-Company-Host: 1` and the existing
`X-Atum-Host-Bridge-Contract: atum.s2.host-bridge/1.0.0`. A runtime-credential
header on an erasure request refuses. Browser cookies/origin and controller
headers refuse. Both the enrollment file and G12's current host enrollment must
match the physical incarnation. No process credential or controller is renewed.

## Witness and receipt

The request is exactly the D1 follow-up envelope.

```json
{"profile":"atum.company-host/1","operationId":"<witness UUID>","effectId":"<same UUID>","call":{"operation":"erasure.witness","payload":{"witness":{},"physicalIncarnation":"<host incarnation UUID>","inventoryRevision":1}}}
```

`witness` must satisfy the closed v1 schema. The immutable receipt is exactly
`{profile:'atum.company-erasure-witness/1',operationId,witnessDigest,
inventoryRevision,physicalIncarnation,localCleanup:true}`. Responses echo the
bridge contract and use no-store JSON. Invalid responses refuse acknowledgment.

Canonicalization adopts the existing D5 worker's `canonicalJson` implementation.
Validate the closed wire witness first, recursively sort every object's keys
using JavaScript default string ordering, serialize keys and scalar values with
`JSON.stringify`, preserve array order, and emit no whitespace. SHA-256 hashes
the UTF-8 bytes of that JSON string, with lowercase hexadecimal output. Keep wire
snake_case keys. Preserve strings exactly, including timestamp spelling. The
`complete` value participates in the immutable digest but carries no authority.
Reordering object keys preserves the digest. Changing an array order, timestamp
spelling or observation requires a new witness UUID. This replaces the proposed
fixture-field-order serialization in D1 notes with D5's existing canonical form.
The D1 producer must use this canonicalization when validating receipts.

0472 retains canonical bytes, full witness and immutable receipt. A replay checks
current enrollment and inventory authority before returning the same receipt.
Changed payload/incarnation/revision under an existing UUID refuses. Retained G12
company/agent/host/generation/physical incarnation must join a retired D5 intent
and its independent sealed inventory at the exact revision. Unknown generations
and invented company lifecycles refuse. The adopted D5 intent currently authorizes
retired pairs. A future shared-company lifecycle needs its own authorized intent.

## Native local cleanup acknowledgement

The same host route accepts a closed acknowledgement referencing a stored witness.

```json
{"profile":"atum.company-host/1","operationId":"<UUID>","effectId":"<same UUID>","call":{"operation":"erasure.local_cleanup","payload":{"witnessOperationId":"<stored witness UUID>","physicalIncarnation":"<host incarnation UUID>","inventoryRevision":1}}}
```

The root producer calls this only after fencing writers and observing all exact
local home/snapshot roots absent or deleted. The server requires each independent
local inventory item to have a successful observation between the existing fence
and witness issuance. Each inventoried runtime generation needs its own host ACK
at the current revision. Once covered, this feeds 0404's existing write-fence,
local-cleanup and expected-backup fields. The earliest acknowledged local
observation becomes the local evidence floor, preserving witness validity across
the ACK round trip. Backup deadlines continue to represent health expectations.
A witness receipt's `localCleanup:true` records transport acceptance. Only the
separate authenticated cleanup operation feeds the cleanup fence.

## D5 consumer

`company_host_erasure_witnesses` supplies the latest persisted receipt per exact
runtime at the current inventory revision, with current enrolled incarnation and
retained G12 history. Historical receipts remain immutable. The default sweep
injects `companyHostErasureVerifier`. D5 independently recomputes digests and
checks scope, runtime, every expected item, unknown observations, timestamps,
backup versions, storage settle and revision. `complete` never closes an intent.
Inventory registration is a separate trusted producer port and is never populated
from witness assertions. Real root-producer inventory publication and physical
writer-fencing proof remain coordinator activation gates.

## Local reproduction

Use Node 24 and a checkout-local frozen pnpm install with lifecycle scripts
disabled. Run `bash scripts/test-company-host-erasure-native.sh` for disposable
Homebrew PG17 replay, focused pgTAP, rollback/reapply, occupied rollback refusal,
and real Shell → SQL → D5 adapter proof. It binds loopback port 55673 and removes
its data directory on exit. `WITNESS_RED=1` omits 0472 to reproduce SQL RED.
Full pgTAP uses `ATUM_NATIVE_PGTAP_PORT=55674
ATUM_NATIVE_PGTAP_MIGRATION_MAX=0472 bash scripts/test-generic-pgtap-native.sh`.
