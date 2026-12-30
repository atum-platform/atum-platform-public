# `atum.company-channel-rooms/1.2`: channel-or-conversation room targets

Status: frozen C3 successor. Base `atum.company-channel-rooms/1.1` pin
`4229b7ff453067acca1f9d3c99577cf5a676ba99517537c335ed1d94f909859f`. No implementation or live effect is included.

The exact plan, exclusion independence, possible-grant accounting, witnesses,
fencing, room policy and recovery rules from 1.1 remain mandatory. This version
replaces the channel-only target pair with a closed target union:

- `{kind:"channel",channelId}` for C2 channels;
- `{kind:"conversation",conversationId,conversationKind,participantSetDigest}`
  for company DMs/group DMs.

Target kind and stable UUID are authority identity. A conversation is never
encoded as a fake channel. The immutable Matrix create event for a conversation
binds company ID, conversation UUID, kind and participant-set digest. Bind and
recovery reject a room carrying the other target kind or digest.

Both plan and reconciled request/response messages carry that exact target.
Every 1.1 plan field remains present inside the union: exact desired recipients,
exclusions (with optional historical `userId`), `unresolvedAdmissions`,
`possibleGrants` with `memberRef`, admission epoch and
`acknowledged|issued|uncertain` source, generations, action, metadata and exact
witness arrays. A conversation never borrows a channel ID for reconciliation.
Identity-less exclusions with no Matrix user ID are skipped; mapped exclusions
continue despite unrelated unmapped admissions. Issued and uncertain grants
remain live until their user IDs are witnessed banned.
Accepted and missing-witness reconciliation fixtures cover both channel and
conversation targets, so neither side of the union can bypass the same
possible-grant and exclusion witness relations.

Conversation desired recipients are exact current participants at their recorded
membership admission epochs. Removal and epoch changes become exclusions.
Acknowledged joins plus issued/uncertain invitations remain possible grants until
witnessed banned. Nonparticipant owner/admin rank adds no recipient.

If removal leaves at least two effective participants the conversation may remain
posting-enabled; below two it becomes read-only. Adding participants is never a
plan update for the old target: it is a different conversation target and room.
No history or file reference is copied.

Old 1.1 managers are incapable of conversation targets. C3 activation therefore
advances the assignment epoch, retires the old session's Matrix mutation authority
and requires 1.2 plan readback. Rollback retains targets, bindings, possible grants
and exclusion work and never recasts a conversation as a channel or Personal room.

Closed errors add `unsupported_target_kind` and `participant_digest_mismatch` to
the 1.1 reasons. Native clients and models never receive manager plan identities.
