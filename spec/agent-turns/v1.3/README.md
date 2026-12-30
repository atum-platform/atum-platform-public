# `atum.agent-turns/1.3`: progress, waiting and public-by-default receipts

- **Row:** Reliability-first program §9.1–§9.2 and §16.4 contract 1 (2026-10-18).
- **Base:** `atum.agent-turns/1.2` at `spec/agent-turns/v1.2`, pinned `8862ea0688af8b1b1f59f21998bebbdfc3c87d21f0ceaf370266b6450b5a3c96`. Every execution, requeue, authority and outcome rule from 1 through 1.2 remains unchanged.
- **Scope:** presentation only. The durable turn ledger, claim, lease, fence, Stop and final `io.atum.result` remain authoritative.
- **Providers:** the Mac executor; the cloud controller.
- **Consumers:** atum-app desktop; atum-mobile; web and other Matrix clients.
- **Checked by:** `pnpm verify:s1-contracts` and the `@atum/protocol` agent-turns 1.3 tests.

## 1. Receipts and typing

The owner's single privacy switch is on by default: owner reads use public `m.read` and owner typing is public. When off, reads use `m.read.private` and public typing is not sent. Agent receipts remain public. In a group, an agent targets only an owner message addressed to or admitted by that agent; cumulative receipts must never reveal that it read unrelated group messages.

## 2. One progress line

Before a multi-step task, the agent may post one short, redacted `m.notice` rich reply in its private chat with the owner. It carries `io.atum.progress` so clients keep the turn working rather than treating the notice as an answer. `message.interim`, todo completion and honest device waits edit that same event with `m.replace`.

- private owner chat only; groups use receipt and typing only;
- at least 3000 ms between edits and at most 48 edits per turn;
- body at most 1000 characters after redaction;
- a quiet heartbeat after 180000 ms names only elapsed work, never tools;
- progress never carries `io.atum.result`, never suppresses the no-reply banner and never becomes the roster preview;
- the final answer is a new `m.text`; before it, queued edits drain, the line settles to its last useful line, and later edits are dropped.

The cap of 48 leaves room in one 50-event continuity page for the progress root and final answer while staying well inside the four-page continuity window.

## 3. Device waits

An ordinary Mac step posts no standalone “waiting” line. After the router selects a real Mac and the step lasts more than 5000 ms, the shared progress line may name the action and Mac. An unreachable or locked Mac gets one honest line after selection, never a past-tense “waited” line. Reconnect resumes the same turn. An unreachable follow-up expires after 7200000 ms; Touch ID waits are bounded by 60000 ms.

## 4. State and compatibility

`client_progress` proves that progress leaves the client turn working until a final answer or terminal status. `device_wait` proves that no wait can be announced before a Mac is selected and that reconnect/approval resumes the same turn. Older clients render the standard `m.notice` and safely ignore `io.atum.progress`.

## 5. Security and privacy

The forwarder applies Hermes redaction before publication. Progress carries no tool arguments, results, credentials, message bodies from other rooms or execution authority. The marker says only presentation phase/kind, revision and optionally the selected device's owner-visible name.
