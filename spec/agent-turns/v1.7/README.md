# `atum.agent-turns/1.7`: which Mac served the turn

Frozen additive personal profile (owner 2026-12-03, "go with your judgement on all"). Base: `atum.agent-turns/1.6`, `9fc19bfc6a4cd8d1f22e383360287160300c004859e98d8a48a4168083f5a7d9`. Every earlier
schema, rule and fixture is unchanged, including private-only personal publication. Company scope is **not** covered (deferred: room-wide visibility).

## The served marker

A new **top-level sibling** `io.atum.served` on three personal contents of the agent's private chat with its owner:

- the final answer (`m.text`);
- the fallback-answered notice (`m.notice`), which always says `cloud`;
- the progress notice of a turn that is running (`io.atum.progress` is unchanged beside it).

```json
{"version": 1, "place": "mac", "deviceServiceId": "<the owner's own Mac, lowercase UUID>"}
{"version": 1, "place": "cloud"}
```

The object is closed: no name, no path, no thread or session, no credential. `place: "mac"` always carries `deviceServiceId` and `place: "cloud"` never does.
A client maps the id to a name with the device registry and `plans.machines` it already holds, so two Macs with the same name never collide. The marker is
correlation metadata, not authority (the same stance as the 1.6 public ids): it sits in the owner's private DM only.

## Who writes and who reads

- **Producer** (the agent's provider): a turn answered by a relay on a Mac records that Mac's `deviceServiceId` from the staged server configuration. A turn answered by
  the managed fallback records `cloud`. A Mac the owner named that cannot serve is never replaced by another Mac: the answer is the fallback's, marked `cloud`.
- **Consumers** (desktop and iPhone): the latest `io.atum.served` in the agent's private DM decides the agent's Mac icon. While a turn runs, the progress notice's marker
  shows the Mac running it. With no marker yet the client predicts the first online Mac of the platform's Automatic order (`atum.work-route/1.5`).
- **Older clients** ignore the unknown top-level key (the 1.5 consumer rule), so there is no negotiation. A reader that finds anything but exactly the shape above
  treats the marker as absent (fail closed to the prediction).

No new RPC, no polling and no platform state: the marker rides the Matrix sync the clients already run.
