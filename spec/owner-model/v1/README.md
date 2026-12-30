# Owner model v1

Profile `atum.owner-model/1`. O0 is descriptive and operator-only: it grants no new
capability, starts no company-created/hired agent, and changes no owner, wallet,
ledger primitive, purchase wrapper or existing home. Unknown versions require an
update before allocation. Frozen packs remain byte-identical.

Adopted from the owner-approved 2026-11-11 rearchitecture, round 3. `created`,
`hired`, member DMs and management described below are contracts for later slices,
not O0 capabilities. Storage stays separate: assistants for people, CoS and pairs
for existing company agents; O2 will add a neutral company binding. No store merge.

### 2.3 Entities

| Entity | Definition | Stored as |
|---|---|---|
| **Owner** | A principal that can own things: a **person** (`human`) or a **company** (`organization`) | `atum.principals` (unchanged) |
| **Agent** | A principal of kind `agent` with its own Matrix account, handle and profile, and **exactly one owner for life** | `atum.matrix_agents(owner, principal)` (unchanged) |
| **Agent role** | Person: `main` (the primary agent), `agent` (the others). Company: `main` (the Chief of Staff), `private` (a member's private CoS), `created` (made by the company), `hired` (from the Marketplace) | Person: `assistants.is_default`. Company: which record the row is in, and `origin` on the company agent record (§4.1) |
| **Member** | A person admitted to a company as owner, admin or member | `company_memberships`; the owner on the workspace row (`P:0277:175-187`) |
| **Audience** | The exact set of people who may see what an agent retains in one place | Personal: the owner. Company: a channel audience, one member's DM with a company agent, or one member's private pair |
| **Home** | One memory scope = one (agent, audience) | `agent_home_placements`; `company_agent_homes` (`T:0442`) |
| **App bot** | An app's proxy account, installed by an owner | `matrix_agents.app_id` (`P:0139`). Outside this plan |
| **Pet** | A companion with no principal, no tools and no owner data | `P:0331`. Personal only; unchanged |

Correction to round 1: 0442 has exactly two audience kinds, a channel and a private pair (`T:0442:81-99`). There
is no multi-member conversation audience today, for anyone.

### 2.4 What an owner owns

```
                     OWNER  =  a person  |  a company          (atum.principals)
   ┌───────────┬───────────────┬───────────┬────────────────┬────────────────┬──────────────┐
 Wallet       Agents          Drive       Cloud computer    Hires / Store    Connections
 one          0..n            one         one record;       entitlements     owner-level
 (ledger)     │               (broker)    one room per      (by principal)   (person: Google, plans,
              │                           home                               Macs · company: none yet)
              ├─ main      person: primary agent        company: Chief of Staff
              ├─ agents    person: created (3rd+ paid)  company: created (3rd+ paid) · hired (listing price)
              └─ private   —                            company: one private CoS per member
```

| Building block | Person | Company | One mechanism |
|---|---|---|---|
| Wallet | Personal Protons | Company Protons; owners and admins fund it (`P:0392`, `P:0322`, `P:0369`) | `ledger.principal_accounts` |
| Agents | Primary + created; third onward is a confirmed hire | CoS + private CoS per member + **created** (third onward is a confirmed hire) + Marketplace hires | `matrix_agents`; one definition format, one create flow, one management call, one roster |
| Drive | The person's whole Drive (owner-approved, `TT:§7` Q1) | Company files only, no broader than the audience | Workspace broker |
| Cloud computer | One; a room per agent | One; a room per (agent, audience) | `CC:§2.12` |
| Payer of a turn | The agent's owner | The agent's owner (the company); never the member who asked | Admission ledger |

Rule 1. **An agent has exactly one owner, and the payer, Drive, connections and computer of its turns are that
owner's.** Nothing is resolved from the person who happens to be speaking.

### 2.5 Who may instruct whom

```
PERSON                                         COMPANY
owner ──▶ every one of their agents            owner / admin ──▶ create, hire, retire, fund, set budgets
no one else, ever                              member ──▶ CoS and company agents in channels they are in
(in a group: only the owner triggers;                  ──▶ their own private CoS
 full powers while the owner is the                    ──▶ a company agent, by DM
 only human, reply-only otherwise)             nobody ──▶ another member's private CoS, or another member's
                                                          DM with a company agent
main agent ──▶ manages the owner's other       CoS ──▶ manages created and hired agents, only when the person
agents through the platform (§3)                       who asked is an owner or admin; never private pairs
```

- Personal rules are today's (contract `P:spec/cloud-group/v1`).
- Company rules are today's: a channel turn acts as the company service; a private turn acts as that member's
  delegate with rights no broader than the member's (`P:spec/company-agent/v1.1/README.md`).
- The platform checks every instruction against current authority. The model never supplies owner, payer, role
  or audience.

### 2.6 Data boundaries

```
 PERSONAL SPACE  — Gmail, calendar, Macs, Messages, browser, the person's Drive, personal agents' memory
        │   ✗ nothing here is reachable from a company agent, home, room or wallet
        ▼
 COMPANY SPACE   — channels, company files, board, brain, company agents' homes (one per audience)
        ▲
        │   ✓ a member's own personal agent may read the company chats that member can see (today; kept)
```

- **Down is closed** means: no *implicit* path. A company agent never uses a member's personal identity, wallet,
  token, connector, device, plan or Store entitlement. A person may still deliberately share a document into a
  channel or write company output; that is an ordinary, attributed act and stays allowed.
- **Up stays open, as today.** Personal agents are aware of the chats their owner can see, company channels
  included, re-checked against current membership (`P:0338:163-190`). What a member's personal agent learned
  stays in its memory after the member leaves, as a person's own notes would.
- **Inside a company, audiences are walls.** One home per audience. A company-wide role never opens another
  audience's home: the Chief of Staff managing an agent acts on its definition, not on its homes. A hand-off
  carries only the task text the requester may share and returns to the audience it came from.
- **Drive.** Personal agents get the owner's whole Drive (the grant-scope change is `TT` K6, platform work in
  that plan). Company agents get company files only, and in each run no more than the run's audience may see: a
  channel's files in a channel run, the member's visible files in a DM. Credential and secret exclusions stay.
- **Private CoS, precisely** (owner answer 4: absolute). A member's instructions, notes, history, memory and
  profile are readable and changeable by that member only. No owner, admin, agent or management call can read,
  export, target or individually instruct a private pair, and a shared roster never lists another member's
  pair. Two existing, company-level settings remain with owners and admins: the company notes every CoS
  inherits (`P:0432:77-92`) and each member's budget (`P:0395:133-139`). This plan adds no other influence.
  The same wall covers management requests (R2-1): when an owner or admin asks their own private CoS to manage
  company agents, the company sees the effect and the people involved; that the request was made in a private
  chat, what was said, any refusal and any pending proposal stay with that member (§3.5, §3.6, §3.8).

### 2.7 Personal and company differ only in policy

| Policy | Person | Company | Where it lives |
|---|---|---|---|
| Who may instruct | Owner only | Members, by role and audience | Room rules; `company_role_v13`; admissions |
| Audiences per agent | One | One per channel, per member DM, per private pair | `agent_home_placements`; `T:0442` + O3a |
| Personal sources (Google, Macs, plans) | Yes | No | Contracts |
| Starter grant | 50,000 (first 100) / 10,000 | 20,000 for a verified person's first company | `P:0151:35-48`; `P:0360:27-31` |
| **Price of a created agent** | First two free; third onward 60,000 Protons / 30 days; agents that existed when the rule was applied are free; the Founder exempt | **Same rule, same policy row** (decision 2): first two created free; third onward the same price, from the company wallet. No grandfathering (none exist). No Founder exemption (A4) | `P:0314:30-36`; O3b |
| Price of a Marketplace hire | Listing price | Listing price, no seat fee (owner 11-10) | Marketplace; `P:0420` |
| Subscription models | Yes, additive, with fallback | No | `P:0433` |
| Spend limits | Per-agent daily cap + notice. Not a hard ceiling: the call that crosses it is allowed, and a zero cap refuses nothing (`P:0268:23-33`) | Company daily limit, per-requester limit, private-pair allowance, enforced at reservation | `P:0268–0270`; `P:0323:38-57`; `P:0395:133-139` |
| Who sees the balance | The person, in Settings | Owners and admins only | `P:0167:182-195` |
| Who confirms money | The person | An owner or admin | `P:0314`; `P:0420:42-52` |

One mechanism each; the settings differ by owner kind. The one place decision 2 makes them equal is the created-
agent price, which is read from one row so that it cannot drift.


**Liveness is layered** (F6). The check never asks "is this agent active" as one question:

| Layer | Records | "Runnable" means |
|---|---|---|
| Principal | `atum.principals` | state active |
| Identity | `matrix_agents`; identity jobs | bound |
| Registry | assistant; CoS row; pair; company agent | assistant active · CoS enabled · pair preparing or ready with a current membership · company agent active |
| Enrolment | enrolment and executor | not revoked, kind matching the registry source |
| Run | admission and reservation | funded |

Records that are not runnable have their own obligations and are not violations: a retired assistant whose
principal stays active (production has 9); a retired pair waiting for its purge date; a purged pair with its
receipt; an identity job in `desired` or `attention`. An active agent principal with no binding and no job is
reported as information (production has 1) and is not deleted or reclassified by this plan.

**Check rules**

| # | Rule |
|---|---|
| V1 | Every agent binding's owner is a person or a company |
| V2 | Every runnable agent appears in exactly one registry source, in a runnable state |
| V3 | Source matches owner kind. A runnable pair's member has a current membership of that company at the pair's incarnation. A retired pair has its retirement and purge dates; a purged one has its receipt |
| V4 | Exactly one main agent per person who has active agents; at most one CoS per company |
| V5 | Every enrolment and home names an existing (owner, agent) binding, with a kind that matches the registry source. Where 0442 is applied: each audience and home belongs to that company and agent; a private audience's incarnation is a pair of the same agent; lease epochs only rise; no held lease on a retired pair or agent |
| V6 | Payer lineage (B3): the reservation's agent is owned by the reservation's owner; `wallet` ⇒ a person and a hold on that person; `company_wallet` ⇒ a company, a hold on that company, and a funding reservation, task and run that name the same company, agent and requester; the task's grants name the same owner, agent and executor |
| V7 | Every personal seat's owner is a person who owns that assistant. Before O3b no company has a hire operation at all. From O3b, company hire operations and seat periods match one to one, both ways: each operation has exactly one seat-period row with the same company, amount and reference; each seat period has exactly one operation; no period has two; no agent is runnable on a paid seat without a current paid period |
| V8 | Personal allowance claims are on people; company starter claims are on companies |
| V9 | No personal automation row (sweep state, warm-up, brief or routine seed, execution default, job projection, personal seat) refers to an agent owned by a company |
| V10 | (from O3d) Every company job has its audience, a delegate member at an incarnation, and payer = the company |
| V11 | (from O3b/O3c) B19 and B20 hold for every company agent |
| V12 | No open hold is older than its reservation's deadline plus a margin |
| V13 | Every consumed proposal has exactly one action and one confirming human session; no pending proposal is past its expiry. Every finished paid action has exactly one charge, equal to its quote, or none where it finished free. No action is still authorised or awaiting funds past its expiry |
| V14 | Every live principal has a canonical handle |
| V15 | (where Apple 0439 and 0440 are applied) Every ledger operation with an Apple reference credits a person, never a company or an agent, and matches one Apple transaction row of the right shape for its environment |
| V16 | (from O4 step 2) Every proposal that began in a private run is visible to its requester only, unless a human session shared it. The shared proposal and action tables have no column that can hold a pair, run, room or home of a request |

The views behind the check use no object created only by 0404, 0432, Apple 0439 or 0440, 0441 or 0442 unless it
is present; rules that need them switch on when they are. Presence is decided by the objects themselves, never
by a migration number (§7.5).


## Executable representation and authority

`packages/protocol/src/owner-model.ts` exports OwnerKind, OwnerAgentRole and
CanonicalHomeIdentity with strict Zod validators. A canonical home is
(owner principal, agent principal, audience, home ID, generation). A company
audience carries its partition and disclosure epoch; it does not project a
member ID. Identity is not permission. The service resolves current authority.
Existing HomeRef and company-agent home schemas remain unchanged.

`atum_private.owner_model_owners`, `owner_model_registry`, `owner_model_agents`
are service-only operator views, never client roster projections. The latter
keeps principal, binding/job, registry, enrolment/executor, home and admission
layers separate. `atum.owner_model_check()` returns rule, severity, owner and
agent principal only. Information is not a violation. Run it inside
`BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY`.

The named `atum-owner-model-daily` pg_cron job runs at 02:17 UTC (09:17 Vietnam),
records one run and its rows, and feeds `atum.owner_model_health()` (counts only)
to the existing monitor. Missing, invalid or >26-hour-old results fail health.
Applying SQL alone does not deploy the monitor; the coordinator must roll out
that reader before accepting the alert proof in production.

## Behaviour-contract format

Each case names `caseId`, Table A behaviour, owner kind, agent role, preconditions,
actor and audience, operation, expected result, denied alternatives, and evidence.
Evidence records immutable source revision, home ID/generation, tool-list and
prompt hashes, grants and Matrix identity. Hash differences need a reason;
behavioural assertions decide parity. A mocked or source-only case never certifies
live capability. Record `pending_canary` until the coordinator runs P9.

See baseline.json for every B/C Table A cell's source claim. O0 cannot certify
live turns from this worker: production access and app work are outside its scope.

## Financial proof and reversal

`python3 scripts/owner-model-proof.py snapshot` uses psql's existing environment
and one read-only repeatable-read data snapshot. Store its private output with
mode 0600. `diff before.json after.json` replays the set difference of pgledger
entries by exact identity, per account (signed amounts); it never treats sequence
or time as commit order. Changed ancillary tables are separately reported and
require explanation. A posting proof alone cannot establish payer intent: V6 and
B24's behavioural tests remain necessary. Every ledger function, grants and
constraints, all system accounts, Apple tables, purchase/token gates and the
current matrix_wallet_history definition are captured. No Apple code is changed.

O0 reversal unschedules and drops diagnostics, functions and views. It refuses
no product rows because it introduces none (§7.4). Existing financial history is
never dropped. Native tests retain a bound CoS and O0 diagnostic rows through
forward → back → forward.

## Operator and runtime evidence commands

The coordinator can run `scripts/sql/owner-model-capabilities.sql` in a read-only
session to inventory distinguishing objects and separate sequential history from
timestamp-versioned history. This worker has not queried production.

`node scripts/owner-model-evidence.mjs path/to/cases.mjs` runs real-import case
modules with isolated temporary homes, refuses failed/missing evidence, and emits
prompt/tool hashes with identity/grants/home evidence. Case modules own their
behavioural assertions. `owner-model-evidence.test.mjs` verifies the harness with
real filesystem I/O; it is not a live PA/PO/CoS canary. The app/gateway case modules
and P9 live evidence must be supplied by their owning lanes.

A snapshot diff with traffic exits nonzero until reviewed posting intent is supplied
via `--expected-postings path.json` (account/amount objects). Ancillary changes
always remain visible and need a separate explanation. The native snapshot test
holds an earlier transaction uncommitted, commits a different-source transaction,
and verifies both visibility sets and a deliberately wrong intended account.
