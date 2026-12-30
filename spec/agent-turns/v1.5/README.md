# `atum.agent-turns/1.5`: say it once, word it in each viewer's language

- **Row:** Owner direction 2026-11-10: some language text is hard coded; an English Mac shows the Vietnamese working indicator (LOCALE-HARDCODED-1110).
- **Base:** `atum.agent-turns/1.4` at `spec/agent-turns/v1.4`, pinned `a14261fbeca1a3aeada0be006e2f135f63561bcaa36e3fc45c39da777bdc0d33`. Every execution, requeue, authority, outcome and presentation rule from 1 through 1.4 remains unchanged.
- **Scope:** presentation only. The durable turn ledger, claim, lease, fence, Stop and final `io.atum.result` remain authoritative; no descriptor confers authority.
- **Providers:** the Mac executor; the cloud controller.
- **Consumers:** atum-app desktop; atum-mobile; web and other Matrix clients.
- **Checked by:** `pnpm verify:s1-contracts` and the `@atum/protocol` agent-turns 1.5 tests.

## Why

1.4 fixed what the working line is. The text is still one sentence in the producer's language, so an English Mac shows "Đang chạy tác vụ…" when the agent runs on a controller or a Mac whose language is Vietnamese. 1.5 keeps that readable sentence as the `body` (every client, Element X included, can show it) and adds a small semantic descriptor beside it. A client that understands the descriptor words it in its own current language, with no new Matrix event and no edit when the viewer changes language. A client that does not, or a descriptor it does not trust, shows `body`.

## 1. The working line's descriptor (A12, A13)

`io.atum.presentation` is an optional TOP-LEVEL content key: `{"version":1,"code":"…","args":{…}}`. The closed `io.atum.progress` object is unchanged, including profile `atum.agent-turns/1.3`. The descriptor is a sibling of the marker on originals and on both the outer edit and inside `m.new_content`.


| code | args | marker `kind` / `phase` | words |
|---|---|---|---|
| `tool_activity` | `activity`: `web\|read\|write\|run\|delegate\|look\|draw` | `todo` / `working` | "Running a task…" |
| `todo_progress` | `done` 0–100, `total` 1–100, `done ≤ total` | `todo` / `working` | the generated wrapper over the checklist (the item text stays authored) |
| `first_learning` | none | `todo` / `working` | the first-run learning line |
| `heartbeat` | `elapsed_minutes` 1–1440 | `heartbeat` / `working` | "Still working · 3 min" |
| `device_wait` | none (the Mac is the marker's `device`) | `device` / `waiting` | "Waiting for {device}…" |
| `touch_id` | none (the Mac is the marker's `device`) | `touch_id` / `waiting` | the Touch ID wait |

The category is the one of 1.4 A8 and the clients' existing classifier. The descriptor never carries a raw tool name, tool argument, tool result, path, identifier or a sentence written by the agent or a person: the narration and the todo item text have no key and always stay authored text. The device name is the marker's existing `device`: the owner-visible name of the Mac, at most 80 characters, one line, control characters stripped by the publisher.

**Consumer rule.** Render the descriptor only when `version` is 1, `code` is known, `args` match the table exactly (no other key, in range, `done ≤ total`) and the code pairs with the marker's `kind` and `phase`. Anything else, including an absent descriptor, means render `body`. An unknown version or code is never an error: a later minor adds codes and a client that predates them keeps the body. The working line stays transient, private and silent (1.4 A7).

## 2. Terminal outcomes (A14)

`io.atum.result.status` is the code of a notice that says an outcome in words. The notice carries every code of `atum.agent-home/1.9` `status_code` (22 codes) and `device_unreachable`, the persistent notice of 1.4 A11. The top-level sibling `io.atum.result_details` carries only what the sentence interpolates: `devices` (up to 8 Mac names, at most 80 characters each: the Macs that may have run it, the Mac a turn resumes on, the Mac that is unreachable), `routine_title` (a scheduled routine that did not finish: the owner's own name for it, one line, no quote marks, at most 60 characters), `attachment` (`unsupported`|`unreadable`) and `resume` (the agent carries on when the Mac is back). `details` has no other key: no identifier, path or raw reason. `stopEvent` is unchanged.

**Answer and warning.** An answer that ends with an appended warning (`memory_not_saved`, `saved_to_drive`, `saved_as_copy`, `save_unconfirmed`) is the answer text, then `\n\n`, then the sender's wording of the code. The top-level sibling `io.atum.result_warning {version:1, from}` carries the number of Unicode scalar values of the event's body before that separator. A client keeps those scalars byte for byte and may replace only what follows with its own wording; when `from` is absent, past the end, or not on a separator followed by text, it shows the whole body. When an answer is split into parts, `io.atum.result_warning` rides only on the part that holds the warning (the last), and is counted in that part's body.

## 3. Scheduled and standing lines (A15)

The daily-allowance heads-up, a missed reminder and a routine that did not finish are not outcomes of a turn: they are posted by the agent on a schedule. They carry `io.atum.status` (`{"version":1,"code","details"?}`, the same codes and details) and never `io.atum.result`, which clients of every older version read as an answer marker. The body is the sender-language fallback.

The dedicated AgentTurns.notice API requires a reply relation and is not a consumer of reply-less scheduled lines. Generic timeline readers accept them as ordinary Matrix messages.

## 4. The body language

The body is rendered in the account's explicit language when one is known, else the first confirmed supported language a client reported, else the documented default Vietnamese; never from the time zone or a consent language. A retry of the same Matrix transaction carries the same body. The language bridge that gives the cloud controller that language is a platform concern, not part of this wire contract.

Publishers MUST strip control characters and newlines from every details string, use owner-visible one-line names only, and never put paths in details string values. New details name bounds count Unicode scalar values (80 per device, 60 per routine title), as both pack validators do; Zod uses a scalar-count refinement rather than its UTF-16-counting .max(). Existing pre-1.5 bounds are unchanged. Consumer envelopes retain unknown/malformed optional descriptors; only producer/conformance validation uses the closed descriptor union.

## 5. Compatibility and security

Every 1.3 and 1.4 fixture is carried unchanged. Older content readers render `body` and ignore top-level `io.atum.presentation`, `io.atum.result_details`, `io.atum.result_warning` and `io.atum.status`; existing closed nested objects retain their published shape; a redaction still removes a progress line. Descriptors are validated against room, sender and binding exactly as the notices that carry them (a person's literal "Stopped." is not a system status). Nothing here carries tool arguments, results, credentials or text from other rooms.
