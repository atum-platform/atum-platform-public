# `atum.company-channel-rooms/1.3`: company avatar reconciliation

Status: frozen additive manager plan. Base: `atum.company-channel-rooms/1.2`
at `1c1495bf078cad9ddab6690943d795376bca54b1e0358f5e6907f33189d5d6a4`. The assigned manager negotiates the highest plan version it
implements; 1.2 stays byte-for-byte unchanged for older managers.

Version 1.3 changes only the target plan and acknowledgement schema version to
4. Plan metadata adds `avatarUri` and `avatarRevision`. A channel target carries
the company's durable `mxc://` URI and positive revision, or `null`/`0` before
the company has a logo. A conversation target always carries `null`/`0` because
conversation identity comes from its participants.

The manager applies a channel avatar with its power-level-100 Matrix session as
`m.room.avatar`, reads it back, then echoes the exact `avatarRevision` in the
reconciliation request. A stale revision is rejected and left pending. The
default channel is included by the ordinary company channel work scan, so
`#chung` converges without a client room write. The contract creates no Matrix
company `m.space`; none exists in the current Team Space lifecycle.
