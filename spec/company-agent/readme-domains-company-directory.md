# atum.company-directory/1 — scoped native people lookup

Frozen first pack. Reuse canonical company workspace/member directory and current
membership authority; no copied people database or public user search. Controller
POST /api/matrix/v1/cloud/controller/company-agent/directory uses Atum-Company-Wire: 1,
proposed P5 migration 0428 after 0425. Built-not-live contract.

Host-bound context/authorityId/operationId supplies company, agent and any current
member delegation. query/opaque cursor/limit alone come from model arguments.
Return company-visible member/service identities (opaque memberRef, displayName,
role and disclosed title) only. Do not expose personal email/phone, private DM
membership/history, credentials or another company's roster. Never infer rights
from a returned role; role is descriptive directory data, not a grant.

Read authority is checked before existence/profile disclosure and on every page,
including revocation between pages. Page, partial, empty, denied and unavailable
stay distinct. A stale cursor/snapshot cannot restore removed membership. Service
identities are explicitly typed, not human employees; labels may be localized.
Private CoS lookup cannot impersonate another member or borrow a personal contact
graph. Replies still obey destination disclosure rules before publication.

Verify current directory route via native people adapter and real SQL, Unicode
names/search, opaque pagination, empty vs denied, stale/revoked membership and
cross-company isolation. Schema fixtures reject undeclared personal email. This
read-only capability has no mutation/pair-erasure operation or new model tool in
core; it is one company-plugin people factory.
