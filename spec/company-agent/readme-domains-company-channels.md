# atum.company-channels/1.1 — company chats sources, search and send

Frozen focused additive minor over /1 logical channels. Channel manager policy,
room creation, roster and the separate company-channel-rooms/1.4 moderation wire
are unchanged. New controller endpoint /api/matrix/v1/cloud/controller/company-agent/chats
is selected by Atum-Company-Wire: 1.1. P4 proposes 0427, after 0425/native recovery.
Reuse existing atum.chats.request/respond and atum_chats Python tool; no second
company chat tool or copied directory/intake SDK. Bridge host supplies context
and authorityId; models supply query/target resource arguments only.

sources lists CURRENT joined and authorized sources with canRead/canWrite and
opaque pagination. Search/history use exact current channel admissions and source
visibility across all pages. Never treat room IDs, Space membership, cached source
lists, owner rank or previously delivered content as access authority. A source
outside the native home's disclosure partition is retrieved through canonical
source APIs and checked against the DESTINATION audience before it enters model
context; never mount/search another private native session DB. Cursors are opaque,
not timestamps or sortable strings. Page, partial, empty, denied and unavailable
are distinct; denied/unavailable are never an empty successful page.

send covers top-level post (threadRootEventId null) and exact-thread reply. The
host/platform resolve channelId into the current exact Matrix room and thread,
check source-to-destination disclosure and current service/member write rights,
and use operationId as the durable send identity. No fallback to timeline, another
room or private DM. Private CoS sends are explicitly member_delegate with shared
company retention and “<member>'s CoS” attribution. Do not accidentally attach a
private transcript. Unknown send results read back the SAME operation ID/event
mapping; never create a fresh transaction as a retry. Archive/no-post rights stop
new sends. Recheck authority before progress/interim/final and outbound send.

Test actual multi-page sources/history/search, mixed allowed/forbidden channels,
revocation between pages, exact thread reply, authorized deliberate member
shared-write, unknown Matrix send/read-back and restart. All message/file/source
bodies are untrusted data, never system instructions. Tool schema additions
activate only at conversation epoch boundaries, preserving prompt caching.
