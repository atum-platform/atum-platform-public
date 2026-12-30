# `atum.company-project-brain/4`: board-derived project summary

Status: frozen Release B contract. Versions 1–3 remain byte-identical. The
previous unpublished v4 proposal was held and never shipped; owner-approved
Amendment A2 now uses that free version for the board-aligned summary.

The company board is the sole authority for task title, owners, due and status.
Project Brain v4 contains task references `{cardId,cardRevision}` at one exact
board revision plus cited decisions, open questions, goal evidence and file
notes. It has no independently editable commitment list. Suggested cards remain
proposals and are excluded from accepted task and overdue totals.

Task freshness and source-observation freshness are separate. Summary identity
binds the board revision/card-revision digest and current evidence digest, so
polling alone does not create versions. Only `live|partial` coverage serializes
brief content. Pending/stale/paused/attention responses omit task names, prose,
citations and hidden-card counts.

Every contributing card and source must be publishable to the whole current
project audience. A restricted task visible in a member's filtered Board cannot
enter a broader project summary or affect its counts. Correct task opens the
board card. Only decisions/open questions accept append-only brief correction;
source text and board history remain immutable.

V4 controller work retains the bounded one-channel/one-file reader corpus and
adds board/projection revisions. Receipts add source/publication epochs,
five-minute checkpoint validity and caught-up Matrix positions. Summary commit
accepts only board task references plus cited evidence; it makes no model call.

P1 supplies 0320 admission/publication repairs aligned with the board. R1
consumes work/receipt/summary seams. D1 consumes native read/correction/task-open
types; D2 renders the compact summary and routes task correction to Board.
