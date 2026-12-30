# Company service custody v1

Status: implementation contract for the next disabled source slice, not operated
acceptance. Company room manager and CoS are separate accounts/devices. No
personal enrollment, owner recovery handoff, company task grant or model charge
is introduced by this contract. Full funded-turn architecture is retained in
`atum-app:docs/research/2026-10-03-company-cos-first-turn-opus.md`.

The current controller credential authenticates every operation. The server
derives company, role, service principal, MAS subject, Matrix user and a stable
device/runtime UUID from the existing company service registration. An active
organization and service principal are required for new work. Operator-set
company hosting consent is explicit and disabled by default. Only ciphertext is
stored for recovery; company members/admins cannot call these controller routes.

## Parallel MECE workstreams

| Owner | Scope | Dependency |
| --- | --- | --- |
| A | Migration0173, private service devices/custody/hosting, controller RPCs and pgTAP | This typed contract;0171 is reserved for Store pets PR429 |
| B | Isolated CompanyServiceRuntime, service-owned identity recovery, session/provider consumer and focused tests in atum-app | Typed fixtures; real acceptance needs A and CO |
| CO | HTTP adapter/shared composition, contract/lineage allocation, real seams, assembly and one review | A and B assemble before hosted acceptance |

No worker opens a PR, pushes CI or commissions a review. This is a separately
mergeable dependency before company funded-turn authority. Audience epoch/CAS,
every-use company model admission and the accounting company variant are the
subsequent funded-turn slice; all Company activation remains closed meanwhile.

## State matrix

Assignments unavailable means stop admission and expire authority at the last
successful provider observation plus90 seconds; SQL renewals cannot extend this
local deadline. It is never an empty-success page. An assignment-only
`providerState` is active, unavailable, or withdrawn. A withdrawn entry stops
immediately; an unavailable entry preserves only already-observed bounded
authority, and does not hide other companies. A whole-page transport failure
also cannot refresh any observation. Empty means no services assigned. Initial
device is creating/trust pending. Known committed session is active; this alone
does not prove crypto custody. Unknown create stays creating/pending and cannot
create again without explicit operator recovery. Unknown rotate becomes revoking with its known session retained
for cleanup. Missing/corrupt active custody becomes recovery_needed. Revoked
devices cannot execute. A known revoked session may be explicitly replaced. The
only exception for an unknown initial create is a service-role operator reset
after provider investigation has attested that the exact pending device and
operation have no MAS session; it creates a new device and store generation so
late responses are fenced. It is unavailable once custody or a trusted identity
has existed.

## SQL interface

`company_service_assignments(controller,digest)` returns schemaVersion1 and at
most100 active registered service bindings. Each binding has executorId (a new
service-runtime UUID), companyId, role (manager|cos), servicePrincipal, userId,
deviceId, state (creating|rotating|active|revoking|revoked), storeGeneration,
trust (pending|active|recovery_needed), custodyGeneration. Internal issuer,
masUser and known sessionId are returned only for the HTTP adapter and removed
before controller responses. Excess capacity refuses rather than truncates.
The HTTP assignment projection adds the required providerState field after
fresh per-service MAS status and Matrix-user checks. Operational trust/session
bindings do not carry this observation field. Project discovery performs no MAS
fanout and reuses only SQL current-authority and ordered workspace locking.

`company_service_controller(controller,digest,executor,input)` is private-table
authority with a closed operation-specific JSON input. Every mutating operation
serializes workspace -> device. Current controller digest remains mandatory.

- plan: returns the exact stored binding, including internal MAS/session fields.
- lease-acquire: holderId UUID; creates a fresh opaque lease token with generation
  when free/expired. An active lease is not recreated by retry.
- lease-renew/release: holderId plus exact leaseToken; renew retains the term,
  release returns held=false. Lease lifetime is90 seconds. Responses are
  held=false or held=true with executorId, holderId, leaseToken, leaseGeneration,
  acquiredAt, expiresAt. No new engine starts without a known held term.
- session-begin: action=create|rotate, holderId, leaseToken. Returns exact binding
  and operationId/action. Consume create once before external MAS POST. Rotate
  requires the existing known active session. A pending operation refuses replay.
- session-finish: operationId, holderId, leaseToken, sessionId, expiresAt (UTC
  timestamp). Commits only the exact live operation/term/device, expiry bounded
  to one hour, and never stores an access token.
- session-abandon: exact operationId and known sessionId/nullable expiresAt;
  preserves a known session as revoking, even after organization withdrawal.
- session-revoked: exact known sessionId; after confirmed MAS revoke marks revoked.
  This cleanup does not restore execution authority.
- custody-get: held term; returns executorId, schemaVersion1, generation and
  sealed base64url ciphertext or null. No plaintext key is stored/returned.
- custody-put: held term, expectedGeneration and sealed ciphertext (maximum8192
  encoded bytes); initial generation CAS, write-once thereafter. Exact known ciphertext replay is idempotent; a changed envelope never overwrites the published recovery identity.
- trust: held term, storeGeneration, state=active|recovery_needed. Active requires
  current active session and a durable custody envelope. Trusted controller
  reports active only after exact SDK identity and recovery readiness. A report
  of recovery_needed immediately prevents future readiness.

`company_service_projects(controller,digest)` returns schemaVersion1 and at most100 companyId/projectId pairs whose hosting and both service roles are currently registered/active. It reuses assignments workspace locks and refuses excess capacity.

`company_service_hosting_set(company,enabled)`, `company_service_device_revoke(company,role,device,session,confirmed)`, `company_service_device_replace(company,role,device,storeGeneration)`, and `company_service_device_reset_unpublished_create(company,role,device,storeGeneration,operation,providerAbsent)` are service-role operator operations with no human/controller HTTP mutation.

Revoke begins with `confirmed=false` and records exact MAS confirmation only
afterward. Replacement requires that recorded revoked state and exact old
device/generation. It advances device/store generation while preserving the
principal and any write-once recovery envelope. A known first session that was
revoked before custody publication is deliberately replaceable with custody
generation zero. A durable `identity_published` bit is set on the first trusted
identity; it prevents treating a later failed create as disposable.

The unpublished-create reset is a last-resort operator action. Before calling
it, stop the assigned controller and establish that the original provider POST
has settled before investigating MAS for the exact service subject, old device
and pending operation, revoke every matching session if any exists, and call
the function only with `providerAbsent=true` when none exists. The function
requires the exact creating/create operation, old device and store generation,
no known session, no custody envelope, and no identity ever published. It stores
the abandoned operation privately, creates a new device/store generation and
clears the old lease before a fresh one-shot create can begin. A timeout,
provider error, controller restart or ordinary retry is never evidence for this
reset.
All private tables have RLS and no CRUD grants. Only the intended service RPCs
are executable; authenticated/anon/ledger roles have no custody grant.

## Controller HTTP and consumer

Existing `/api/matrix/v1/cloud/controller/company-services` namespace:
GET assignments and bounded company/project IDs (`projects`); POST `<executor>/lease`, `/session`, `/custody`, `/trust`.
No Origin, cookies, query, principal or company actor headers. Role/company/user
are never accepted as request identity. Fresh MAS status and exact Matrix mapping
are checked before session begin and after the external mutation. The adapter
returns the access token only after SQL finish. Known rejected sessions are
abandoned and revoked; unknown create is not retried. Successful responses are
no-store. MAS subjects, operator credentials and raw exceptions never escape.

Reuse SdkTokenSink/SessionKeeper/engine host/sealed IndexedDB unchanged with the
service-runtime binding. Service recovery key is generated, encrypted and stored
by CAS before SDK cross-signing/backup publication. Restore uses that exact key;
it never uses a human owner device or personal escrow. A sealed device/generation
marker plus existing encrypted store is required for an already-active device.
The manager and CoS command sinks feed the existing CompanyRoomReconciler.

## Acceptance

Run real SQL lifecycle/privilege/lease contention and real typed HTTP-byte seams.
Run pinned MAS/Synapse engines with runtime sessions: stable device and crypto
identity survive restart; rotation is ACKed; unknown create makes one POST;
the first recovery PUT may commit with a lost reply and still finish publication
with the same key; transient failures retry with5-to60-second capped backoff
without marking cryptographic recovery needed; stale engine exits cannot stop
their replacements; blocked polling expires locally despite server renewals;
missing/corrupt active store refuses; explicit recovery preserves cross-signing;
company/controller/service retirement fences readiness and publication. Removing
the original creating admin does not give it key custody or withdraw the company
service. Include raw room permission and positive/negative removal proof. Record
source, disposable proof and operated acceptance separately; no flag activation
or public-release claim follows from unit tests alone.
