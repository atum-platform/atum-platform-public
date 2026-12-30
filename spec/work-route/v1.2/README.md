# `atum.work-route/1`: the Work route contract

Self-work plan (`atum-app` `docs/plans/2026-11-21-self-work.md`), slice A, lane P0. This is the contract between a
cloud agent, the platform and the **Work gate** on an owner's Mac (§6, §8.5, §11, §16.8 of the plan). Lanes P
(platform route), G (the gate) and C (cloud `work` profile) build only on fields declared here. The pack is data
only: it creates no route, endpoint, token, tunnel, migration or production read. `spec/_tools` checks it with two
independent readers; `pnpm verify:work-route-contract` runs both, a focused relation test and the protocol mirror.

## Decision D20 (owner, 2026-11-21, option 2)

**One Atum service token at the Cloudflare edge for the Work route, and one shared Work Access application.** The edge
proves "this is the Atum platform", never which agent or which Mac. The Mac tells assistants apart by the **grant**
alone and revokes them with its own counters (proved in S0-3: about 0.25 ms cutoff, calls in flight fenced). Edge-level
per-agent revocation is **not used**. The edge switches that exist: remove one Mac's Work route; rotate or disable the
platform token (every Mac at once). Consequences written into this pack:

- The assertion's `common_name` must be one of the enrollment's `accessClientIds` (one, or two during a rotation; a
  third is refused). It no longer maps to an agent. The reserved `agent_mismatch` code is therefore not produced; it stays
  in the enum so a later per-agent mode (decision D20 option 1) is additive.
- The agent is the one the grant names. The caller never names an agent, account, device, room or provider.
- The shared token's secret reaches cloud computers only through the cloud stager's credential channel. No message in
  this pack carries it.

## The wire

`POST /agent/mcp` on the Work hostname, nothing else. MCP, plain request and reply: no stream, no session id.

| JSON-RPC method | Served as |
|---|---|
| `initialize`, `ping`, `tools/list` | `work.rpc.request`. `tools/list` returns exactly the six tools |
| `tools/call` | `work.tools_call.request`: `name` and `arguments` are paired per tool |
| a notification | HTTP 202, empty body |
| anything else | HTTP 400 `bad_request` |

Headers: `CF-Access-Client-Id` and `CF-Access-Client-Secret` (the shared edge token), `Authorization: Bearer <grant>`.
Replies carry `Cache-Control: no-store`, the body's `gateId` and `X-Gate-Id: <deviceServiceId>.<accountId>.<routeEpoch>`.
Identity match is device and account equal to the enrollment record; the epoch must never be **behind** the recorded one.

**Two layers.** Admission failures are HTTP errors with a `work.gate.error` body and are never receipts. Every tool
outcome, a refusal included, is HTTP 200 with a tool result: `structuredContent` is the answer, `isError` is true unless
its class is `ok`, `accepted`, `none` or `pending`, and `content` is one short plain-words text block. Consumers read
`structuredContent` only.

### Admission order (first failure answers)

| # | Check | Answer | HTTP |
|---|---|---|---|
| 1 | host is this Mac's Work hostname | `wrong_host` | 404 |
| 2 | path is `/agent/mcp` | `no_route` | 404 |
| 3 | method is POST | `method_not_allowed` | 405 |
| 4 | no `Origin` header | `origin_header` | 403 |
| 5 | no cookie, or exactly `CF_Authorization` equal to the assertion | `cookie` | 403 |
| 6 | assertion header present | `no_assertion` | 401 |
| 7 | assertion valid (RS256, kid, issuer, audience string or array, exp, nbf if present, service token, `common_name` in `accessClientIds`) | `bad_assertion` | 401 |
| 8 | bearer present | `no_grant` | 401 |
| 9 | grant known (SHA-256 against the Mac's store) and not past `expiresAt` | `unknown_grant` | 401 |
| 10 | grant's route epoch and agent generation are current | `revoked` | 403 |
| 11 | entitlement list fresh | `stale_entitlements` | 503 |
| 12 | body at most 65,536 bytes | `body_too_large` | 413 |
| 13 | body is JSON-RPC | `bad_request` | 400 |
| 14 | method is served | `bad_request` | 400 |
| 15 | tool is one of the six | `tool_not_allowed` | 403 |

The typed detail of a bad assertion goes to the gate's log, never the wire. Cloudflare's own refusals (403 with no
`X-Gate-Id`) never reach the Mac.

## The six tools (assistant `send` is deferred)

| Tool | Arguments | Answer | Rule |
|---|---|---|---|
| `launch` | `requestId`, `projectId`, `task`, `ownerEvent`, `notAfter` | `launch_answer` | The gate builds the T3 call itself (`work.t3.launch_call`) |
| `interrupt` | `threadId` | `interrupt_answer` | Only a thread this agent launched under its current T3 session |
| `read` | `threadId` | `read_answer` | Environment-wide (D14); T3's own read body passes through under `t3` |
| `wait` | `threadId`, `timeoutMs` at most 50,000 | `wait_answer` | `no_run_yet` until the launch's own run exists |
| `list` | `limit`, `cursor` | `list_answer` | Environment-wide; `mine` marks this agent's threads |
| `request` | `requestId`, `action` `status` or `void` | `request_answer` | The status of an id, or void it |

Forbidden in any body (`agent_to_gate`): an agent, account, device, gate, counter, room, `grant`, provider,
`modelSelection`, `workspaceStrategy`, `title`, `scratch`, `attachments`, `delegatedFrom`, `environmentId`,
`runtimeMode`, headers or any secret-like key. An unknown field is refused, not trimmed.

## Outcome classes and receipts

| Receipt (the Mac's row) | Class in the answer | Meaning |
|---|---|---|
| none | `none` | No row: a status answer; the helper may launch. Not retired |
| admitted | `pending` | The gate holds it; T3 may have it once `forwarded` is set |
| admitted | `ambiguous` | Session replaced, deadline passed or setting changed, thread not found. `cause` says which |
| launched | `accepted` | The thread exists. T3 reports the terminal status; the report may be missing |
| refused / rejected / void | `refused` | Decided before a thread could exist; `reason` names it |
| revoked | `revoked` | A revocation cut it off after admission. The answer never carries a thread |
| none | `unavailable` | **Not a receipt.** Provider not ready, or the homeserver cannot be reached. Nothing claimed, id not retired, owner message unused |
| none | `revocation_pending` | **Not a receipt.** A stop is still owed in this scope |

Refusal reasons: `unknown_field`, `invalid_field`, `expired`, `deadline_too_long`, `params_mismatch`, `balance_empty`,
`event_already_used`, `owner_event_not_found`, `owner_event_redacted`, `owner_event_not_owner`,
`owner_event_wrong_room`, `owner_event_too_old`, `owner_event_future`, `owner_event_undecryptable`,
`owner_event_device_not_owner`. T3 typed refusals (receipt `rejected`, no thread, the event claim released):
`t3_invalid_request`, `t3_model_unavailable`, `t3_runtime_mode_escalation_denied`, `t3_invalid_mode_limit`,
`t3_unauthorized`, `t3_schema_error`. Thread tools refuse with `not_in_ledger`, `thread_from_earlier_session` or
`invalid_arguments`, answer `revoked` (never content) when a revocation cut the call, and pass T3's own typed code as
`t3_error`.

Launch checks after admission, in order (`launch_order` in `contract.json`): an existing row answers first; then shape,
deadline open, deadline bound, no stop owed, provider ready, balance, owner event verifiable, owner event valid,
event unused. Then one durable write (claim on the event plus the `admitted` row), a counter re-check, the durable
`forwarded` mark, and only then T3. The thread id is known before the launch (`work.vector.thread_id`);
`paramsHash` is SHA-256 of `JSON.stringify([projectId, task, ownerEvent])` (`work.vector.params_hash`).

State machines: `receipt` (the Mac's row; rows move forward only), `request_record` (the cloud's durable record; the
retired states are `not_sent`, `refused`, `void`, `revoked` and, until reconciled, `unknown`), `revocation` (steps 1 to 6).

## Grants, counters, enrollment

- The **Mac mints the grant** (32 random bytes, base64url, 43 characters), keeps only its SHA-256 (`work.grant.record`),
  and hands the bearer to the platform (`work.grant.carry`), which stores it only as ciphertext in the agent credential
  channel and delivers it in `work.agent.enrollment`. One live grant per (agent, Mac). It cannot be minted by the platform.
- **Two counters on the Mac, forward only.** The route epoch (every agent, one account) and an agent generation (one
  agent). `revocation_scopes` in `contract.json` says which event moves which; a platform message never carries one.
- **Enrollment facts** (`work.enrollment.facts`): hostname, URL, team domain, Work application audience tag,
  `accessClientIds`, session duration, the socket path the Mac reports (at most 100 bytes), the gate id, and
  `workGrant` once the person accepted the Work screen (D9). Lane P carries these as an optional `work` block in an
  additive minor of `device-service`; the existing packs stay frozen.

## Revocation delivery over the account sync

The Mac pulls (`work.sync.pull`), the platform answers with the entitled agents and the platform-made changes since the
Mac's applied sequence (`work.sync.page`: `agent_added`, `agent_removed` with scope `owner` or `this_mac`,
`device_revoked`), and the Mac acknowledges (`work.sync.ack`) **after** the cutoff is durable (`appliedSeq`) and reports
`settledSeq` only when every row in scope is stopped or settled (step 6). Mac-made events are told to the platform with
`work.mac.event`. Changes apply in order with no gap; a page whose head is behind the Mac's applied sequence is a
regression and makes the list stale. A Mac that was offline applies everything it missed before the gate serves.

## Constants

All in `parameters` of `contract.json` and mirrored in `@atum/protocol` (`work-route.ts`). **Provisional** values are
proposals for the load-bearing review and for measurement; changing one is an amendment, never an in-place edit.

| Constant | Value | Status |
|---|---|---|
| `entitlement_freshness_bound_seconds` | 300 | **provisional** (plan: 5 minutes; the real sync delay is U37, unmeasured) |
| `entitlement_sync_interval_seconds` | 60 | **provisional** (plan: at least every minute) |
| `launch_deadline_seconds` | 120 | **provisional** (plan: two minutes) |
| `clock_skew_tolerance_seconds` | 60 | **provisional** |
| `owner_event_max_age_seconds` | 900 | **provisional** (the plan names no number; it must cover a cloud turn before the delegation) |
| `grant_lifetime_seconds` | 2,592,000 | **provisional** (the plan says a grant can expire; no value was named) |
| `socket_path_max_bytes` | 100 | **provisional** (macOS limit about 104 including the terminating NUL) |
| `assertion_session_duration_seconds` | 3,600 | **provisional** (lab value; the product sets the shortest Cloudflare allows) |
| `entitled_agents_max` | 256 | **provisional** |
| `task_max_code_points` | 16,000 | **provisional** |
| `wait_max_milliseconds` | 50,000 | fixed by the edge's idle limit (about 100 s) |
| `request_body_max_bytes` | 65,536 | as proved in S0-3 |

## What changed against revision 7 of the plan, and what is open

Everything below is for the load-bearing review; the contract is built so each is a one-line amendment.

1. **D20 option 2** changes §6.1, §6.3, §11.2 ("Who is calling") and §16.8's contract list: the token-to-agent map is
   gone, replaced by `accessClientIds`; `agent_mismatch` is reserved, not produced.
2. **Admission errors are HTTP, tool outcomes are 200.** S0-3's stub used HTTP codes for grant failures and S0-4's
   used 200 with a class. This pack takes both, split by layer, so "an answer with the gate's id that is not about the
   row is not a receipt" is a type, not a judgement.
3. **`revoked` reaches an agent two ways**: as an in-flight silence (a tool result, carrying the row's receipt, never a
   thread) and as an admission `revoked` (HTTP 403) on a later call with the dead grant. The latter names no request.
   A cloud helper that sent a launch byte and then sees it treats the request as **revoked**, conservatively. Open: whether
   the platform should also tell the helper per request, from the Mac's acknowledgement.
4. **A launch cut off before the forward settles as `revoked`**, not `refused/revoked_before_forward` as the S0-4
   prototype did, because plan §11.4 defines the Revoked class by "cut off after the gate admitted it".
5. **New codes**: `deadline_too_long` (the Mac bounds `notAfter` so a caller cannot buy a long deadline),
   `owner_event_future`, `balance_empty`, `params_mismatch` also on a changed `notAfter`, `unavailable` also for a homeserver
   that cannot be reached (S0-4 refused instead), `invalid_arguments`, `thread_from_earlier_session`.
6. **Grant lifetime and rotation** (30 days, replacement on re-mint) are new; the plan only says a grant can expire.
7. **Open, not decided here**: the MCP protocol revision and SDK version the gate pins (U13); how the shared edge
   token's secret reaches each cloud computer under D20 (stager, U33); the `work` surface's `disabled` state (U12);
   the revocation sync's real delay (U37, lane P); whether the platform keeps the grant ciphertext per agent or per
   cloud computer.

## Amendment 1.1: settlement reports (owner, 2026-11-21)

`atum.work-route/1.1` is an additive minor over `atum.work-route/1` (`base` in `contract.json` pins it; v1 and every inherited
fixture stay byte for byte). It closes open point 3 above: after a revocation the Mac queues a content-free settlement report per
settled request, and the platform now receives it and lets the cloud helper read it.

| Message | Direction | Rule |
|---|---|---|
| `work.mac.settlements` | Mac to platform | `{deviceServiceId, accountId, routeEpoch, reports}`, 1 to 64 reports, each `stop_report`: agent, request id, the epoch and generation admitted under, scope, outcome, the Mac's revocation id, time |
| `work.mac.settlements.reply` | platform to Mac | `{deviceServiceId, accepted, ignored}`. A 2xx clears the batch on the Mac |
| `work.agent.settlements` | platform to agent | `{settlements}`: the agent's own recent reports, newest first, at most 64, none older than 30 days. The read names nothing, like `work.agent.enrollment` |

- **Content-free.** A report carries no thread id, no text, no owner event and no call (`mac_to_platform_settlement` still forbids all of
  them); a request id is the one correlation the platform learns. It is an opaque random id the platform's own agent chose.
- **Idempotent, scoped.** Keyed by (Mac, agent, request id). A repeat changes nothing and is acknowledged. A report for an agent never named to
  that Mac is ignored. The Mac's current `routeEpoch` is stale-checked like every Work operation; no report may carry a higher epoch at admit.
- **A revoked Mac may report.** The device-revoked case is exactly when stops are reported.
- **The agent read** returns only that agent's reports on its owner's Macs, with the runtime credential the enrollment read uses; the stager that stages the
  agent's credentials reads it and stages it beside the enrollments. The helper filters by its own request ids, checks request id, device and agent generation against the
  enrollment it pinned, and then moves a request record that was `unknown` or `revoked` to `stopped`, `never_sent` or `nothing_started`.
  The request_record machine is unchanged. Absence is never proof of a stop.
- **Constants** (new, provisional like the rest): `settlement_reports_max` 64, `settlement_retention_days` 30.
- device-service 1.7 is unchanged: the Work operations are `operation` values of the same route and are not enumerated there.

## Amendment 1.2: subscriptions (owner, 2026-11-22)

`atum.work-route/1.2` is an additive minor over `atum.work-route/1.1` (`base` in `contract.json` pins it; v1, v1.1 and every
inherited fixture stay byte for byte). It carries gates 4a (the plan is connected on a Mac) and 4b (a cloud agent may use it) of the
self-work plan, §10.2 and §10.3. Codex (a ChatGPT plan) is the only plan; Claude and Antigravity cannot be named.

| Message | Direction | Rule |
|---|---|---|
| `work.mac.subscription` | Mac to platform | `{deviceServiceId, accountId, routeEpoch, provider: "codex", state: connected \| disconnected, observedAt}`. A boolean and a time: never a token, login, email or plan name |
| `work.mac.subscription.reply` | platform to Mac | `{deviceServiceId, provider, state, observedAt, recordedAt}` as recorded (an older report is acknowledged and changes nothing) |
| `work.consent.set` / `work.consent.revoke` | owner's app to platform | The assistants and Macs named, and `alsoWhenScheduled`; or the provider alone. The account is the session's |
| `work.consent.record` | platform to owner's app | The record: state `on`/`off`, scope, revision, `grantedAt`, `revokedAt`. Default off, revision 0 |
| `work.subscription.state` | platform to owner's app | The record plus the plan fact of each Mac (`connected`, `disconnected`, `stale`) |
| `work.consent.snapshot` | platform to Mac | Inside `work.sync.page` (`consent`): this Mac's slice of the record, for a pull that says `contract: "1.2"` |
| `work.agent.subscriptions` | platform to agent | The agent's own entries: `consented`, `connected`, `consentRevision`, `appliedRevision` per Mac. Names nothing |

- **Default off, revocable, recorded.** No record means no. A revoke is immediate on the platform and reaches each Mac on its next pull.
- **Revocation fits the existing sync.** A 1.2 pull adds `contract: "1.2"`; the page adds a state snapshot (no sequence, no gap rule); the ack adds `consentRevision`.
  A pull that does not say 1.2 is answered as before.
- **The Mac fails closed.** A consent snapshot older than `consent_freshness_bound_seconds` (300) refuses plan launches; Atum launches are unaffected.
- **The launch names the plan, nothing else.** `launch` gains the optional `plan: "codex"`. The provider, model and instance stay the gate's. New refusal reasons:
  `plan_consent_stale`, `plan_consent_off`, `plan_switch_off`, `plan_not_scheduled`. The `plan_launch` vector pins the order.
- **Constants** (new, provisional like the rest): `subscription_fact_refresh_seconds` 3600, `subscription_fact_max_age_seconds` 86400,
  `consent_freshness_bound_seconds` 300, `consent_agents_max` 256, `consent_devices_max` 32.
- device-service 1.7 is unchanged: these are `operation` values of the same route.
