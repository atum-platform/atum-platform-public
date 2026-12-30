# Company CoS profile 1.1 — protocol 0.10.0

Card-first profile endpoints: GET/POST `/api/matrix/v1/companies/{companyId}/ai/profile`
and `/private-cos/profile`. These are explicit opt-in seams: strict frozen company-ai/1
and private-cos/1 readers keep using their existing endpoints. A legacy literal reader
cannot accept a renamed string; projecting the frozen literal is deliberate until it
opts into the card profile. Existing capability advertisements remain frozen.

The mobile JSON Schema exports are generated from the exact TypeScript Zod schemas.
Profile writes accept only listed fields, require a UUID request ID and expected
profile revision, and return the stored profile. SQL derives authority from the
MAS actor, never a body-supplied member. Private edits additionally fence membership
incarnation, and null nameOverride resumes live company-name inheritance. Company
notes are readable by every active member; memberNotes are own-pair only. Handles
are nullable until assigned and cannot be changed through these writes (S3).

Names in views are bounded to 128 characters (120 company characters plus ` CoS`
fit). Custom writes use only the prod-present 80-character display-name/safe-memory
rule; adding held assistant-name migrations does not change this authority. The
write schemas cap displayName/nameOverride at 80 characters. **S5 must send changed
fields only**: an unchanged server-generated default can exceed the custom-write
limit and must be omitted from a notes/avatar-only patch.

`canManage` remains owner-only, matching the company AI enable/disable authority.
Only the opt-in company profile view adds `canEditProfile` (owner/admin). Members
have neither permission. Private profile writes remain own-pair only.

Deployed private-CoS controller seams remain on their literal `Chief of Staff`
contract: work.displayName, room-plan.roomName, greeting pill/token and 0395 greeting
text are unchanged. Effective names are consumed internally by Shell identity_plan
and company_ai_assignment_work for MAS provisioning and by the opt-in card views.
S4 must introduce a controller contract/capability bump and update every verifier
before those name-bearing controller/room/greeting seams can become dynamic.

The #general welcome has no creator identifier, markdown link or unavailable-card
promise. It asks about the company, with at most 120 name characters plus fixed
en/vi copy, bounded below the existing 240-character database check. ja/zh/zh-hant
fall back to English. Notes max 16,000 characters; avatars are nullable Matrix mxc
references. No controller prompt, tool or Matrix profile-sync changes ship here.
