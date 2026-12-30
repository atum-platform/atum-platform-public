# `atum.mobile-native-api/1.7`: Phase 2 Company Work `Atum-Company-Work: 1` Capability Profile & Teammate Route Admission (amendment to `/1.6`)

- **Row:** `REQ-SPACE-WORK-SPLIT-01` Phase 2 — Shared Company `T3 Work` coding sessions (`P0-pack`).
- **Base:** `atum.mobile-native-api/1.6` at `spec/mobile-native-api/v1.6`, pinned `6bf637bf63763509eccbd5decc713bdfdf4ede5523e7c517c172dbaf8b297e59`. `/1` through `/1.6` remain byte-unchanged.
- **Dependency:** `atum.company-work/1` at `spec/company-work/v1`, pinned `ea76cb7fee5e2e4ba2ffccdc61c5922f15fee125c747ab65e9235985fb525ffc`.
- **Binding Gate `G-ACP` Verdict (`W1c` `bb908b1435`, 2026-12-14):** HOLD `AllowOnce` — `allowOnce` is strictly `false` in v1.
- **Status:** frozen.

## 1. `Atum-Company-Work: 1` Capability Profile on `GET /api/matrix/v1/company-capabilities` (§10.4)

When a caller sends `GET /api/matrix/v1/company-capabilities` with request header `Atum-Company-Work: 1`, Platform returns its own standalone capability response (never appending a block to legacy responses):

```json
{
  "schemaVersion": 1,
  "companies": {
    "<companyId>": {
      "contract": "atum.company-work/1",
      "entitled": true,
      "enabled": true,
      "allowOnce": false
    }
  }
}
```

### Precedence & Isolation Rules (mandatory)

1. **`Atum-Company-Work` + `Atum-Company-Invites` together → `400` (`company_work_invites_header_conflict`).**
2. **`Atum-Company-Work: 1` with any `Atum-Company-Wire` header or none:** returns the identical Work capability response; the wire header does not alter it.
3. **`Atum-Company-Work` absent:** existing `company-capabilities` paths (`F-1`, `F-2`) run unchanged and perform zero new lookups.
4. **Flag off (`ATUM_COMPANY_WORK_ENABLED=false`):** returns `{ "schemaVersion": 1, "companies": {} }`.
5. **Membership & lookup failure:** `companies` lists only active company memberships of the caller. A failed entitlement lookup omits that company while keeping other entitled companies intact and never alters any legacy response.
6. **Fail closed:** missing, unknown, or undecodable entries are treated as off. `allowOnce` is strictly `false` in v1.

## 2. Teammate Route Admission (§10.2)

Configured native clients (`ios_domain`, `ios_combined`, and Desktop native clients) are admitted to the Company Work teammate routes under `/api/matrix/v1/companies/{companyId}/work/**` with unchanged `/1`, `/1.3`, `/1.5`, and `/1.6` MAS introspection, configured-client separation, no-cookie, no-`Origin`, `Cache-Control: no-store`, and server-derived principal rules, requiring header `x-atum-company-work-contract: 1`:

| Route | Method | Contract (`atum.company-work/1`) |
|---|---|---|
| `/api/matrix/v1/company-capabilities` (`Atum-Company-Work: 1`) | `GET` | `platform.capabilities.response` |
| `/api/matrix/v1/companies/{companyId}/work` | `GET` | `platform.work_summary.response` |
| `/api/matrix/v1/companies/{companyId}/work/settings` | `PUT` | `platform.settings.request` → `.response` |
| `/api/matrix/v1/companies/{companyId}/work/host` | `PATCH` | `platform.host_authority.request` → `.response` |
| `/api/matrix/v1/companies/{companyId}/work/host` | `DELETE` | empty body → `platform.host_release.response` |
| `/api/matrix/v1/companies/{companyId}/work/host/abandon` | `POST` | `platform.host_abandon.request` → `.response` |
| `/api/matrix/v1/companies/{companyId}/work/host/erase` | `POST` | `platform.host_erase.request` → `.response` |
| `/api/matrix/v1/companies/{companyId}/work/assertion` | `POST` | `platform.assertion.request` → `.response` |
| `/api/matrix/v1/companies/{companyId}/work/tickets` | `POST` | `platform.ticket.request` → `.response` (`AllowOnce`/`Answer` refused `403 kind_not_enabled`) |
| `/api/matrix/v1/companies/{companyId}/work/actions?thread=` | `GET` | `platform.actions.response` |

`GET /api/work/company/jwks` is unauthenticated (`platform.jwks.response`). Rollout flag and entitlement are enforced on every teammate route (not only advertised).

## 3. App Review Freeze Comparison Vectors (`F-1`–`F-4`, §16)

`fixtures/vectors/company-capabilities-f1-f4.vectors.json` pins deterministic bodies, status codes and digests. `scripts/verify-company-work-legacy.mjs` replays F-1 and F-2 through the existing Shell handler with fixed configuration and isolated dependencies. F-3 and F-4 are reference expectations for the new profile. A missing entitlement is omitted. An explicit negative entitlement is distinct from a missing result. Full release acceptance still requires the integrated route checks.

## 4. Verification

```bash
pnpm verify:company-work-contract
```
