# `atum.company-drive-files/1.2`: admission- and participation-scoped files

Status: frozen successor to `atum.company-drive-files/1.1` at pin
`7122a12d42d59dd42e0816cbe19f843180e6e83bc5219a237011d7ed7d9e94d0`. No provider call, route, SQL, preview worker, migration,
deployment or activation is included.

The organization-owned OpenCloud Space, protected non-bearer Matrix reference,
native ingress streaming, immutable revision, no raw Matrix media fallback and
uncertain-effect recovery from 1.1 remain unchanged.

## Explicit audience target

Version 2 protected references replace the channel-only field with a closed
audience union:

- `{kind:"channel",channel_id,visibility:"public"|"private"}`
- `{kind:"conversation",conversation_id}`

A conversation is never encoded as a fake channel. Company ID, target kind/UUID,
file ID, immutable revision, name, content type, size and hash are signed/checked
as one reference. The Matrix marker is still not a bearer grant.

## One live predicate

Every reserve, upload write, status, publish, download grant, ingress byte read,
thumbnail and preview checks active company membership at the current admission
epoch and then:

- channel target: current active channel admission at that epoch;
- conversation target: current conversation participation at that epoch.

Admin/owner rank, Matrix membership, room history, a copied reference, cached
directory, hidden conversation state, project membership, OpenCloud membership,
provider resource ID and knowledge of the file UUID grant nothing.

Authority is checked both by platform and Drive ingress immediately before I/O.
SQL revocation therefore denies the next byte fetch while Matrix/Space cleanup
remains pending. Readmission uses a new epoch and does not revive an old channel
or conversation file grant. Already delivered bytes/screenshots cannot be
recalled.

## Publish and replay

The v2 lifecycle is fully closed:

- `reserve-v2.request/response` binds company, target, viewer admission epoch,
  audience generation, immutable metadata/hash and an opaque upload session ID;
- `publish-v2.request/response` rechecks the same authority and returns the
  ready protected reference;
- `status-v2.request/response` returns only reserved/uploading/ready/failed and
  never a provider resource;
- `download-grant-v2.request/response` returns a short-lived opaque grant ID
  bound to viewer epoch and audience generation, never a URL or token;
- `preview.request/response` binds the file, target generation, viewer epoch and
  transform version. Public-channel, private-channel and conversation reserve
  fixtures exercise the same closed union.

Reserve/open/publish retain actor-scoped request IDs and immutable normalized
input. Publish verifies that the room binding belongs to the exact audience
target and current generation. A target-kind/UUID change conflicts; it never
rebinds the file. Lost provider replies use the deterministic Space/file identity
and stat/hash reconciliation, not a blind second write.

Adding people to a conversation creates another conversation target and grants
no access to the old target's files. No automatic file/reference copy occurs.
Archive/read-only state blocks new channel uploads while existing admitted users
may retain reads according to the C2 channel contract.

## Scoped previews

Preview identity and cache keys include file/revision, company, target kind/UUID,
target audience generation, viewer membership admission epoch and preview
transform version. Cache lookup never uses a URL alone. A cached object is served
only after a fresh audience check; cache storage is private and no-store at the
native boundary.

Preview responses never expose OpenCloud resource IDs, signed provider URLs,
credentials or a reusable bearer in renderer/Matrix content. Link unfurls use the
same predicate and emit nothing for an unauthorized recipient. Cross-target and
cross-epoch preview cache hits are rejected.
After any authority-generation or membership-epoch change, stale file and
preview requests are refused; reusing the numeric old epoch after readmission
does not restore authority.

## Compatibility and rollback

The v1/v1.1 channel-only message family remains byte-identical and is valid only
for admitted legacy public channels while compatibility is enabled. Private
channels and conversations require v1.2 references and routes. Unsupported
clients omit those files rather than widening access or falling back to `mxc`.

Rollback disables new reserve/preview operations first and retains files,
references, target bindings, publication receipts and uncertain effects. It never
reinterprets a restricted target as company-wide.

Closed reasons add `audience_revoked`, `target_mismatch`, `admission_epoch_stale`, `audience_generation_stale`,
`preview_scope_mismatch` and `preview_unavailable` to the existing envelope.

## Required traces

- A company member cannot read a public-channel file before joining.
- Private-channel metadata/reference copies grant nothing.
- Nonparticipant owner/admin cannot read a conversation file.
- Removal denies the next platform and ingress byte fetch.
- Readmission does not revive an old target grant.
- Expanded conversation has no old file grant.
- Preview cache keys differ by audience target, generation and viewer epoch.
- No protected v2 event contains Matrix `url` or encrypted `file` fallback.
