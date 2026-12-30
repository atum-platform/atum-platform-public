# `atum.company-channels/1`: Team Space channels

Status: frozen data contract for the first Team Space collaboration slice. It
adds no SQL, route admission, runtime process, deployment, production state or
Company AI capability.

This contract supersedes `atum.team-space/1` and `company-rooms/2` only where
they require one encrypted room per project. It does not edit either frozen
pack. A channel has its own stable UUID and may optionally belong to one
project. New channel rooms are plain Matrix room-version 11 rooms with shared
history, invitation-only joins and no guests. Existing encrypted rooms retain
their original policy and are not downgraded.

Platform company membership is authority. Matrix room membership, a Space,
cached state, a project link or knowledge of a room ID grants nothing. The
authenticated native actor is derived from the MAS bearer. The client cannot
name an actor, controller, manager, room, generation, payer or agent.

The first release supports company-wide channels. Every active company member
is in the authoritative channel roster. Restricted channels are deliberately
absent until their first product consumer and disclosure are implemented.
Channel names are trimmed Unicode strings from 1 to 80 code points; no ASCII
restriction is permitted.

One shared, fenced room manager performs room creation and roster/power-state
reconciliation. It has no model, transcript, timeline, generic-send, wallet,
tool or sandbox interface. It is not the chief of staff. `m.room.create`
carries immutable `io.atum.company_channel.v1` metadata naming the company,
channel and stable manager user. The manager alone has power 100; humans have
power 0.

Room creation is one immutable attempt: `new -> unknown -> bound -> ready`.
Only a first observed `begin_create` may authorize Matrix creation. A lost
response never returns `unknown` to `new`; recovery searches for the exact
immutable binding. `ready` requires the exact current active-member roster and
current company/channel generations. An authority change returns the room to
reconciliation, not to creation.

The native projection returns a room ID only while ready. Loading, missing,
reconciling, failed and unavailable remain distinct in consumers. Every success
and failure is `Cache-Control: no-store`; raw SQL/provider errors and private
manager identity material never cross the native boundary.

Removing a company member immediately withdraws new domain, search, file and
agent grants, then remains visibly `revoking` until the manager has banned the
person from every registered active company channel. Matrix may retain events
the former member could read before leaving; removal prevents later room events
and does not claim erasure of delivered plaintext. Readmission uses a fresh
company invitation and restores no restricted/project grant automatically.

The first implementation keeps the reserved Team Space migration ownership:
0174 logical channels and native projection; 0195 legacy service convergence;
0196 removal/readmission completion; 0197 manager assignment and room
provisioning. Rehearse source history with 0173 applied and held before any
production apply. Rollback disables code/routes/flags first and retains
uncertain external effects for forward reconciliation.
