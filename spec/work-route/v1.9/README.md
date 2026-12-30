# `atum.work-route/1.9`: the owner's saved Mac order

This additive amendment extends `atum.work-route/1.8` (base pin `9abfe8888d4eeb8cc99ce08207ee448bb93ea8ce9809d7a3e5dde22cbd1a22bb`). Every `/1` through `/1.8` shape, rule and fixture is carried unchanged. It adds two operations for `REQ-MULTIMAC-T3-FAILOVER-01`, both on `POST /api/matrix/v1/device-services` with the owner's bearer.

## Operations

| Operation | Exact request keys | Answer |
|---|---|---|
| `work_relay_priority_read` | `operation` | `{revision, deviceOrder}` |
| `work_relay_priority_set` | `operation`, `expectedRevision`, `deviceOrder` | the stored `{revision, deviceOrder}` |

`deviceOrder` holds 0 to 16 unique lowercase device service ids, first choice first. The owner is always the signed-in principal. A request that names an owner, or any other key, is refused.

- Revision 0 with an empty order means no order was ever saved. A cleared order keeps its positive revision. Both mean Automatic.
- A set applies only when `expectedRevision` is the stored revision. A successful set answers the next revision, or the same one when the order did not change.
- The order ranks Macs that are already eligible. It never makes a Mac eligible, never chooses who pays, and never reaches company Work.
- A Mac chosen on the assistant's own Work selection stays exclusive and is not affected by the order.

## Refusals

| Status | Body | Meaning |
|---|---|---|
| 400 | `matrix_400`, reason `invalid` | Wrong keys, revision or order |
| 403 | `matrix_403` | The owner may not order one of these devices. The answer does not name it or say why |
| 409 | `matrix_409`, reason `matrix_conflict` | The order changed since it was read. Nothing was written |
| 503 | `matrix_503`, reason `unavailable` | The order could not be read or the stored value is malformed |

A client must never treat a refusal as Automatic. It keeps the last order it showed and says the order could not be loaded or saved.

## Database functions

Both are `security definer` and granted to `service_role` only.

- `atum.work_relay_priority_read(p_owner uuid) returns jsonb` answers `{revision, deviceOrder}`, and `{"revision":0,"deviceOrder":[]}` when no row exists.
- `atum.work_relay_priority_set(p_owner uuid, p_input jsonb) returns jsonb` takes `{expectedRevision, deviceOrder}`. A stale revision raises SQLSTATE `PT409`, message `matrix_conflict`, detail `selection_revision`. A bad shape raises `matrix_invalid`. An ineligible device raises `matrix_denied` with no device id in the message or detail.

## Checks

```bash
pnpm --filter @atum/protocol build
node spec/work-route/author-pack-1.9.mjs --check
python3 spec/_tools/contract_pack.py spec/work-route/v1.9
node spec/_tools/contract_pack.mjs spec/work-route/v1.9
```
