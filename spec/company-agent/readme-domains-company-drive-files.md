# atum.company-drive-files/1.3 — native service/delegate immutable files

Frozen focused additive minor over /1.2; protected v2 reference, immutable revision,
company-owned OpenCloud Space, reserve/upload/status/publish/download and ingress
lifecycle are reused. Existing human messages remain byte-identical. New controller
POST /api/matrix/v1/cloud/controller/company-agent/files uses Atum-Company-Wire: 1.3.
Proposed P5 migration 0428 depends on current P2/0425 authority, not board/chats data.

Host supplies context/authorityId/operationId. Reserve takes only immutable file
metadata; server derives company and destination from authority. Name, MIME,
size, sha256 and protected audience/file/revision reference are bound as one
immutable object. Publish/status/download require that exact reference and current
company/source/destination rights, not a guessed UUID, Matrix mxc, URL, member rank
or personal Google token. Do not treat project-reader custody as general agent
file authority. Recheck at platform and ingress immediately before every byte I/O,
including cached reads/previews and revoke/expiry mid-stream.

Reserve returns opaque uploadSessionId; stream bytes through existing native
ingress without credentials in Matrix/model output. Publish only after immutable
size/hash verification. Download returns short-lived opaque grantId, never a
provider URL/token/resource ID. Read actual PDF/text/image bytes, verify size and
SHA-256, materialize a local audience-private file, then call native document/media
tools. Bounded text excerpts are not evidence of full-file support. Status
reserved/uploading/ready/failed remains distinct from unavailable/denied. Expired or
revoked grants cannot serve cached bytes. Private temp materializations follow
home cleanup/erasure; shared file objects stay in company retention.

Company service and current member_delegate reads/writes use existing domain ACLs.
A private CoS's authorized shared upload creates a company-retained shared.record,
with both member and CoS provenance; pair purge excludes the file and audit but
deletes private copies/caches. A member cannot target a channel/conversation they
cannot write. Ordinary private home files stay private unless deliberately
published by an authorized task. No hidden transcript is uploaded.

Unknown provider mutation replies use original operation ID, deterministic file
identity and status/stat/hash reconciliation; never blindly repeat upload/publish
under a new ID. Conflict/authority failures propagate typed bridge results. Test
real immutable PDF/text/image bytes, wrong hash/size, cross-pair/company/target,
revocation between grant and I/O, restart, unknown-publish read-back and pair-purge
shared retention. No new Drive store or personal connector fallback.
