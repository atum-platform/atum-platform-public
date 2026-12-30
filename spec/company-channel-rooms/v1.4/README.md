# `atum.company-channel-rooms/1.4`: role-gated room mentions

Status: frozen additive manager plan. Base: `atum.company-channel-rooms/1.3`
at `4e374762abfe3f75547acf8d81021e861a0795d5e0061fc621991127a2bb40ba`. Older managers continue negotiating their exact earlier plan.

Version 1.4 changes the target plan and acknowledgement schema version to 5.
Each plan adds the exact, sorted `roomMentionUserIds` whose current company or
channel moderation role may send a Matrix room mention. Conversation targets
always carry an empty list: direct and group direct messages have no channel-wide
audience.

The manager gives only those users power level 50 and sets
`m.room.power_levels.notifications.room` to 50. State, invite, kick, ban,
redact and archived-posting thresholds remain 100, so room-mention eligibility
does not grant moderation or state authority. The manager reads the power event
back and acknowledges the exact list. Matrix's `.m.rule.is_room_mention` then
rechecks sender power on every notification.

`@here` is not represented by this contract. It depends on a bounded presence
projection and remains part of the separate presence work.
