# `atum.company-board/1`: one evidence-backed board per company

Status: frozen Release B board contract. Every company has exactly one master
board, provisioned automatically and backfilled idempotently. Its five columns
are fixed and ordered: **Suggested · To do · In progress · Blocked · Done**.
Projects are optional filter tags, never separate boards or access grants.

Cards carry an opaque display key, owners/participants, optional due value,
status, source citations, optional source thread, publication scope, revision,
archival state and field-level provenance. Provenance distinguishes human and
Chief-of-Staff origin and retains exact channel/file or board-mutation evidence.
A restricted-channel card stays on the master board but is absent—including
its title, counts, project tag, activity and reminders—from unauthorized reads.
Owner/admin rank never bypasses channel admission.

Native routes under `/api/matrix/v1/companies/{companyId}/board` list the
permission-filtered board, read one card and execute closed
`create|patch|accept|archive|undo` commands. Actor, origin, source, publication
scope and authority generations are server-derived. `Undo` is an append-only
compensating mutation against the current revision; it never deletes audit or
restores revoked evidence. Suggested changes become binding only through
`Accept` or another authorized human mutation.

Done is human authority: a current assignee or admitted owner/admin must issue
an exact native command or uniquely linked Matrix completion signal. CoS may
apply that signal, but bot/model success, reactions, files, time passage and
other members cannot complete work. The mutation event retains the human
completion authority.

Controller seams are `/company-board/{work|evidence|reminders}`. Evidence
processing and reminders are declared capabilities on the existing company CoS
identity, not model tools or new assistants. Due and one overdue reminder target
the linked source thread; source-less manual tasks use per-recipient Board
attention. Suggested, Done, archived or source-invalid cards are ineligible.
Reminder identity is one per card due revision and kind, and template delivery
makes no model call.

P1 implements the platform board authority and handlers. R1/R2 consume work,
evidence and reminder seams. D1 consumes the strict native handlers; D2 renders
only authorized card/page projections and contextual Accept/Undo actions.
