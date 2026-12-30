# Device service 1.8

Adds the optional `power` block to the Mac's `Hello` (`frame.Hello`, `body.power`): `{keepAwake: boolean}`, closed. It says whether the Mac keeps itself
awake (the Mac's own keep-awake setting; on by default there). The Mac re-sends Hello on every reconnect and a change of the setting forces a reconnect, so the
fact stays fresh without a new message type. Absent means "not reported": a 1.7 Mac keeps working and the platform treats it as a desktop-class Mac with keep-awake
not reported off, or a laptop with it off (spec/work-route/v1.5, the Automatic ranking). The block carries no identity, no secret and no content. The platform
stores the fact through the signed-in owner's own Work operation `work_power_report`. Versions 1.3 to 1.7 and every inherited fixture remain immutable.
The inherited frame profile stays 1.2.
