# atum.company-erasure-witness/1 — S5 D5

Built-not-live. This is independent of paused 0442 `nativeWitness` and does not
add a company-host operation. D1 owns the later authenticated transport.

## Adopted implementation

Extend `company-private-cos-erasure-{worker,runtime}.ts` and 0404's durable intent,
settle, backup and tombstone state. No new cleanup controller, scheduler or queue.
Native backup layout is S2 `packages/cloud-computer/backup/runner.py:publish`:
`{owner}/{agent}/{restore|work}/{generation}/{private.zip|persona.zip|work.zip|manifest.json}`.
Generation is an opaque decimal string (Python nanoseconds exceed JS's safe
integer range). Enumerate the **entire exact owner/agent prefix**, including
orphan parts, current/noncurrent versions and delete markers. Do not decrypt,
parse an archive or infer completeness from the presence of a manifest.

## Witness (closed JSON schema beside this file)

```json
{
  "profile": "atum.company-erasure-witness/1",
  "operation_id": "39000000-0000-4000-8000-000000000001",
  "scope": {"kind":"pair","company_id":"31000000-0000-4000-8000-000000000001","pair_id":"34000000-0000-4000-8000-000000000001","incarnation":2},
  "runtime": {"host_id":"35000000-0000-4000-8000-000000000001","runtime_generation":4,"agent_id":"32000000-0000-4000-8000-000000000001"},
  "items": [{"kind":"home","ref":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"deleted","observed_at":"2026-11-13T00:00:00Z"}],
  "complete": false,
  "issued_at": "2026-11-13T00:00:00Z"
}
```

- `operation_id` is immutable: replay has the same effect and canonical payload.
  New observations require a new UUID. D1 must persist/return the latest witness
  per exact runtime; it must not discard the historical immutable receipts.
- `company_id` is the organization principal, never a human/personal home.
  `pair_id` is 0395's membership-incarnation UUID, present only for `pair`.
  `incarnation` is that pair's membership epoch; for company scope it is the
  platform-published company lifecycle incarnation. No admission is inferred
  from a higher number. Rejoined pairs have different identities/storage.
- `host_id` is the G12 computer UUID. The **injected D1 verifier**, not the
  eraser, authenticates its enrolled host credential/physical incarnation and
  exact retired runtime generation/agent. A revoked process credential is not
  a cleanup credential. Missing verifier, unknown host or authentication outage
  stays pending. Witnesses cannot enroll their own host or add expected items.
- `home`/`local_snapshot` refs are `sha256:` plus a path hash. Trusted provisioning
  records enumerate home, persona and identity roots, including state/session
  DBs and WAL/SHM, memory, skills, kanban, cron/execution DBs, media, staging and
  restored copies. Hashing a path is naming, **not** evidence of deletion.
- `backup_object.ref` is exact `s3://bucket/key`; `version` is mandatory and is
  the exact data version or delete-marker identity. A marker hiding a data
  version does not erase that version. Every remaining version blocks; no
  prefix-delete acknowledgement or elapsed retention deadline counts.
- `derived.ref` is an exact namespace ID (recall/search/index/cache), not an
  arbitrary query or source text. Private data never appears in witness bodies.
- `complete` is informational and **never trusted**. `pending`, `failed`, a
  missing expected item, unknown inventory or an unexpected item blocks. Valid
  unexpected observations are durably recorded, not silently discarded.
- Timestamps are RFC3339 with timezone. Observations cannot postdate issuance;
  issuance cannot be in the future. Observations and issuance must follow the
  latest recorded local cleanup fence, preventing pre-cleanup absence from
  certifying a later erasure. A stale witness cannot cover a new runtime,
  snapshot, restored copy or membership incarnation.

## Platform-owned expected inventory / lifecycle

0470 extends the **existing intent** with `native_inventory` and verification
evidence. Its service-only inventory registration is for trusted provisioning,
backup-publication and derived-index records; **never populate it from the host
witness**. It is revisioned, append-only within one scope, and sealed only when
all producers supplied complete inventory. Native G12 generations are retained
independently by a database trigger, including generations preceding removal.
Registration must cover every recorded native generation/home root. A new
generation or higher rejoin epoch invalidates old verification and reopens
pending work. New inventory/late snapshots reset storage settle and verification.

The same storage/witness adapter handles `company` and `pair`; the existing 0404
due-retired-pair authorization remains the only automatic deletion source. This
slice does **not** invent shared-company retention, authorize deletion on Stop,
or activate a new company deletion policy. The coordinator must bind a future
authorized company lifecycle to this adapter rather than start another eraser.

State matrix:

| State | Coverage / gate |
|---|---|
| authorized | Existing exact retired home/agent/incarnation; no deletion yet |
| fenced_pending, local required | Existing teardown/write fence plus independently authenticated D1 local evidence; no self-ACK |
| fenced_pending, native pending | All recorded native generations and platform expected home/snapshot/backup-version/derived items; missing/unknown/failed blocks |
| fenced_pending, storage settle | Legacy `v1/owner/agent/` and S2 backup prefix, all versions/markers, independently empty; 24 hours, reset on reappearance |
| fenced_pending, backup pending | Recorded and late pre-cleanup DLM snapshots, policy/tag health; unknown and overdue never complete by timeout |
| verified_complete | Fresh native inventory revision, both independent empty checks, settled backup inventory, existing tombstone; no live authority restored |

The final SQL gate checks the inventory revision again. Restart reclaims durable
state and rereads host evidence; a prior verification flag is insufficient.
Tombstones remain monotonic read/restore fences even when late copies reopen
physical-erasure work. `agent_home_restore` already refuses any tombstoned home;
0470 also refuses a native runtime restart for that erased agent. Never restore
the platform database without carrying its erasure/tombstone ledger forward.

## D1 assembly requirements

1. Authenticate enrolled host + physical incarnation + retired runtime binding;
   inject `NativeErasureWitnessVerifier` into the existing runtime sweep. No
   default verifier accepts witnesses. Persist stable witness operation receipts.
2. Publish independent exact provisioning/snapshot/derived inventories and S2
   manifest/part bucket/key/**VersionId** receipts before sealing. Register late
   and restored copies even after a previous physical-completion receipt.
3. Feed the existing trusted local cleanup/write-fence acknowledgement only after
   stopping/fencing all writers and checking those local roots. This worker
   never emits `local_cleanup` or host evidence.
4. Supply the configured native backup bucket and reviewed exact-prefix eraser
   permissions. Missing configuration/inventory fails closed; no IAM mutation.
5. Preserve current platform tombstones across backup restore. D1's real host,
   backup-publication and authenticated-transport E2E is still an activation gate.
