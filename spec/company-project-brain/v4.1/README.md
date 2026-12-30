# `atum.company-project-brain/4.1`

Status: frozen additive controller extension. `atum.company-project-brain/4`
stays byte-identical and answers every unnegotiated or `4`-negotiated caller
exactly as before. `4.1` is selected by
`X-Atum-Company-Project-Brain: 4.1`; the existing v4 work, receipt and summary
messages remain schema 4.

The revision closes the three controller facts R1 cannot derive from v4 work:

- **Project snapshot.** `GET /cloud/controller/company-project-readers/{executorId}/project-snapshot`
  returns the current project display name, board/projection revisions,
  accepted and Suggested task vectors, and the exact
  `cardRevisionDigest` that `company_project_summary_commit_v4` compares. The
  vector and digest come from the same board projection SQL that serves the
  summary commit, so a snapshot cannot disagree with the commit it feeds.
  `boardRevision` and `projectionRevision` are the current values; a reader that
  fetched work earlier must commit the snapshot values rather than the older
  work values.
- **Trusted source checkpoint.** `GET /cloud/controller/company-project-readers/{executorId}/source-checkpoint`
  returns numeric `observedStreamPosition`/`factsStreamPosition`, `observedAt`
  and a `checkpointValidUntil` no more than five minutes ahead. The Shell takes
  the position from a read-only Matrix client sync as the assigned reader
  (`next_batch` numeric prefix) followed by the exact room-state read, stores it
  through the platform-only record RPC, and refuses rather than inventing a
  position when the reader session, homeserver or room access is unavailable.
  A stored checkpoint older than five minutes is refreshed before it is served.
- **Exact v2 file grant.** `POST /cloud/controller/company-project-readers/{executorId}/file-grant`
  accepts the schema-4 v2 request and returns the exact protected file
  reference, Drive origin, short-lived grant token (the grant UUID) and
  millisecond expiry. `company_project_reader_file_grant_v4` returns epoch
  seconds; the adapter publishes milliseconds and never widens the file
  authority.

Every request is bound to the controller credential and the current work
identity (`companyId`, `projectId`, `executorId`, authority/source/publication
generations and assignment epoch). A different company, project or executor is
denied with no task, source or file metadata. The snapshot and checkpoint
reads do not require a lease; the summary and file grant still require the
current v2 lease.

`4.1` is implemented by `@atum/protocol` 0.7.53 and migration
`0329_company_reader_controller_facts.sql`. A caller that does not negotiate
`4.1` receives no new endpoint, and the frozen `/4` pack digest
`5204596756aee7ece87f3b9690e516f88f0b4e4aab87adc23fa48a561f340c77` is
unchanged.
