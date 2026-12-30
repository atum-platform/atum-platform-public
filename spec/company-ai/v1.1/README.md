# `atum.company-ai/1.1`

Status: frozen additive first proactive mode for the company Studio Assistant.
The frozen mention-only `atum.company-ai/1` messages remain byte-identical.

The current company executor claims one platform-authorized channel scan at a
time. A claim exposes the already-bound company/channel/room and fixed bounds
of 20 events and 8,000 characters; it never exposes a company conversation or
human DM. Claims are fenced by the existing Company AI lease, expire after two
minutes, run no more than once per two-hour cadence, and admit at most 12 source
checks per company-local day.

Settlement either advances the channel watermark with no offer or identifies
one unmentioned Matrix event. The Shell re-fetches the exact event and proves
the sender's current company membership/channel admission plus the CoS's current
room membership before SQL sees it. A valid offer becomes an ordinary Release B
Company AI run, reusing its queue, wallet funding, scoped context, outbox and
publication fence. The platform admits at most two offers per company-local day
and retains a seven-day finding digest to suppress repeats.

Quiet hours are 21:00–08:00 in the current company owner's recorded IANA time
zone. A missing zone defers. The independent per-company proactive setting
defaults on and can be disabled without disabling mention replies. There is no
global rollout-policy change in this migration.

Released by `@atum/protocol` 0.7.54 and migration
`0338_agent_team_awareness.sql`; the frozen `/1` digest remains unchanged.
