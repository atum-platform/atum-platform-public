# S0.N profile allowlist inventory — 2026-11-03

Evidence baselines: platform `a05b346891`, app plan tree `610636a9a518`.
This is an implementation acceptance checklist, **not a claim these consumers
have been changed**. S0 owns contracts only. P1/C1b/C2b/D1b must consume the new
packs and prove the full chain, including negative cross-profile/payer cases.
Historical numbered migrations and frozen /1 packs are immutable: implement
successor SQL in the coordinator-reserved block, never edit old migrations.

New run profiles: `atum.company-ai/2`, `atum.company-private-cos/2`.
Common runtime: `atum.company-agent/1`, `runtime: cloud_agent`, `toolProfile: peer`.
Funding minor: `atum.company-funding/2.2`. This is not a grant profile itself.
Old `/1` grant decoders remain for recovery only. A broad `/company-*/` prefix
match is forbidden; new profiles need exact, discriminated schemas.

| Repository / consumer | Current allowlist or coupling | Required acceptance and owner |
| --- | --- | --- |
| Platform `services/gateway/atum_gateway/cloud.py:114–136` (especially 127–131) | Exact old grant key set, /1 profile pair, private/channel test, `tools == []` | P1: version-select native grant projection; both /2 profiles with matching audience, payer, task, lease and admission ID; peer tool profile, multi-call reserve/charge. Preserve /1 recovery parser. No gateway tool-policy validation. |
| Platform `0399_company_ai_gateway_grants.sql:4–22`, `atum.company_funding_check_v2` | Company-channel/private scope kinds and live reservation authority | P1/0422: retain both live company scope branches for native reservations and revoke linked grants on authority loss; no new personal fallback. This is a funding admission dependency, not a profile string allowlist. |
| Platform `0399_company_ai_gateway_grants.sql:25–43`, `atum.cloud_model_grant_check` | Delegates to pre-0399 check, then maps company reservation to cloud admission | P1/0422: underlying /2 check AND wrapper preserve funding vs admission identity. Native projections use `slice.fundingReservationId` and `slice.cloudAdmissionReservationId`; never remap the wrong ID or omit live check. |
| Platform `0399_company_ai_gateway_grants.sql:50–66`, `atum.matrix_store_cloud_model_binding` | Explicit /1 pair bypasses personal Store entitlement | P1/0422: both /2 profiles enter checked company branch and return company-wallet binding. This second function is mandatory; passing live check alone is insufficient. |
| Platform `0323_company_ai_execution.sql:717,1059` | /1 channel grant projection/dispatch and one-completion grant shape | P1/0422–0424: /2 native projection, immutable peer slice, lease/home dispatch, effects and accounted recovery; preserve legacy journals. |
| Platform `0395_company_private_cos.sql:1544` and dispatch/controller branches | /1 private live-check projection, restricted sandbox, old budgets and capability versions | P1: /2 grant/dispatch/capability, full peer bounds, pair/incarnation authority and purge compatibility. No blanket private reduced allowance. |
| App `packages/cloud-controller/src/broker/model-grants.ts:53,90,106–107,194–205` | Union/constants for /1, shared `maxRequests == 1`, all company `maxConcurrent == 1` | C1b: both /2 profiles and peer defaults 1000/8, company funding, full token bounds; reject forged personal authority. |
| App `packages/cloud-controller/src/executor/task-executor.ts:395–425` | Exact private profile keys; `company_private_cos_restricted`, /1 grant and no tools/attachments/jobs/domain ports | C1b: exact new native binding schema for channel AND private, peer tools/callbacks and home hooks, authority before hydrate; retain isolated /1 recovery branch. No permissive key/prefix bypass. |
| App `packages/cloud-controller/src/company-ai/{contract,client,model,execution,host}.ts` | /1 constants and `company_cited_answer`, grant decode/runtime assembly | C1b: /2 wire selection, common dispatch and new native capability; old broker answer path recovery only. |
| App `packages/cloud-controller/src/company-private-cos/{client,contract}.ts` | `capability13`, pack pin, exact schemas and supported-profile negotiation | C1b/C2b: /2 capability schemaVersion 5, wire 2, native dispatch 2 and new pack pin; keep /1.x lifecycle decoders only where explicitly used. |
| App `packages/cloud-controller/src/company-private-cos/{native,execution,authority}.ts`, `controller/company-private-cos-composition.ts` | Restricted sandbox constant, default-empty toolsets and member budgets | C1b/C2b: full peer native profile, company-funded slice and private home/incarnation live fencing; no personal fallback. |
| App `apps/desktop/shared/matrix-company-private-cos.ts:14–40` and capability validators | /1.x supported profiles and wire 1.3 | C1b owns shared schema; D1b consumes: recognize /2 capability/dispatch while preserving pair identity and display/DM contracts; unsupported is update-required. |
| Platform `packages/protocol/src/{company-ai,company-private-cos,company-funding}.ts` and app vendored spec/validators | Frozen /1 constants, exact tools-empty schemas and old private capability body | S0 adds explicit new schemas in `company-agent.ts`, exports via index; C1b vendors packs. Do not repoint old constants/current bodies to /2 before runtime activation. |

Acceptance matrix (P1 + C1b): for EACH new profile exercise live check -> Store
binding -> gateway reserve -> charge -> dispatch -> executor hydrate -> two model
rounds/native tool -> settle -> receipt. Include unknown charge separately from
unknown mutation, expired lease, cross-company payer, channel/private mismatch,
new-key rejection by legacy parser, and exact native-key rejection of injected
personal fields. Test both company-funded grants after /1 compatibility remains
installed. C2b adds independent homes/concurrent CAS and no wipe on join/leave;
D1b adds exact thread/DM progress/interim/final and Stop. Runtime acceptance is
pending downstream lanes; no outage remediation is claimed by this design commit.

Reproduce inventory with `rg -n 'atum.company-(ai|private-cos)/1|company_cited_answer|company_private_cos_restricted'`
over platform gateway, protocol and migrations plus `git grep` over app controller
and desktop shared at the evidence tree. Domain adapters must use server-derived
company authority rather than introducing another profile allowlist.
