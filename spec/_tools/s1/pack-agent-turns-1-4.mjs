// atum.agent-turns/1.4 — the owner's 2026-10-20 "agent chat feels like Grok-bot / Dot" amendment.
// It is additive over 1.3: every 1.3 shape and fixture stays byte for byte. 1.3 settled the progress
// line to its last text and kept it; 1.4 makes it transient (redacted when the turn ends, hidden by
// clients once it has ended), adds interim agent messages (an `io.atum.interim` m.text) and states
// when the typing indicator is on. Presentation only: the turn ledger, lease, fence, Stop and the
// final `io.atum.result` stay the execution authority.
import { arr, bool, constant, enumOf, int, obj, ref, str } from './lib.mjs'
import { buildAgentTurns13 } from './pack-agent-turns-1-3.mjs'

const BASE_DIR = 'spec/agent-turns/v1.3'

export const INTERIM_MIN_GAP_MS = 20_000
export const INTERIM_BODY_MAX_CHARS = 1_000
export const TYPING_TIMEOUT_MS = 30_000
export const TYPING_RENEW_MS = 20_000

const PERSISTENT_NOTICES = ['device_unreachable', 'out_of_protons', 'trial_ended', 'routine_not_run', 'interrupted_work']

export function buildAgentTurns14({ base }) {
  const v13 = buildAgentTurns13({ base })
  const contract = structuredClone(v13.contract)
  if (contract.version !== '1.3') throw new Error(`${BASE_DIR} is not atum.agent-turns/1.3`)

  contract.version = '1.4'
  contract.base = {
    contract: 'atum.agent-turns/1.3',
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: 'additive presentation amendment: every /1 through /1.3 shape, rule and fixture stays; 1.4 makes the progress line transient, adds interim agent messages and states the typing window'
  }
  contract.row = 'Owner direction 2026-10-20: agent chat should feel like Grok-bot / Dot (acknowledge, keep working, transient progress)'
  contract.parameters = {
    ...contract.parameters,
    interim_min_gap_ms: INTERIM_MIN_GAP_MS,
    interim_body_max_chars: INTERIM_BODY_MAX_CHARS,
    typing_timeout_ms: TYPING_TIMEOUT_MS,
    typing_renew_ms: TYPING_RENEW_MS
  }

  contract.types.interim_content = obj({
    msgtype: constant('m.text'),
    body: str(1, INTERIM_BODY_MAX_CHARS),
    'io.atum.interim': constant(true)
  }, undefined, true)

  contract.directions.interim_to_owner_room = {
    description: 'An interim remark from the agent in its private chat with the owner: an ordinary agent message that is not the answer.',
    forbidden_fields: ['io.atum.result', 'io.atum.progress', 'leaseToken', 'accessToken', 'refreshToken', 'token', 'credential', 'password', 'toolArguments', 'toolResult']
  }

  contract.messages['presentation.interim_message'] = {
    direction: 'interim_to_owner_room',
    schema: structuredClone(contract.types.interim_content)
  }
  contract.messages['presentation.transient_policy'] = {
    direction: 'conformance',
    schema: obj({
      privateOnly: constant(true),
      redactAtSettle: constant(true),
      clientHidesEnded: constant(true),
      notifies: constant(false),
      rosterPreview: constant(false),
      editedMarker: constant(false),
      persistentNotices: arr(enumOf(PERSISTENT_NOTICES), { min: PERSISTENT_NOTICES.length, max: PERSISTENT_NOTICES.length, unique: true })
    })
  }
  contract.messages['presentation.interim_vectors'] = {
    direction: 'conformance',
    schema: obj({
      vectors: arr(obj({
        name: str(1, 120),
        private: bool,
        redacted: bool,
        first: bool,
        sinceLastMs: int(0, 86_400_000),
        duplicatesAnswer: bool,
        decision: enumOf(['publish', 'hold', 'drop'])
      }), { min: 1, max: 32 })
    })
  }
  contract.messages['presentation.typing_policy'] = {
    direction: 'conformance',
    schema: obj({
      startsAt: constant('take'),
      stopsAt: constant('answer_or_terminal'),
      renewMs: int(1_000, 60_000),
      timeoutMs: int(1_000, 120_000),
      deviceStepKeepsTyping: constant(true),
      personWaitPausesTyping: constant(true)
    })
  }

  contract.state_machines.transient_line = {
    states: ['none', 'visible', 'hidden', 'redacted'],
    initial: ['none'],
    terminal: ['redacted'],
    transitions: [
      ['none', 'visible', 'progress_shown'],
      ['none', 'hidden', 'loaded_ended'],
      ['visible', 'visible', 'progress_edited'],
      ['visible', 'hidden', 'turn_ended'],
      ['hidden', 'hidden', 'progress_edited'],
      ['visible', 'redacted', 'redaction_landed'],
      ['hidden', 'redacted', 'redaction_landed']
    ]
  }

  contract.amendments = [
    ...contract.amendments,
    { id: 'A7', sections: ['progress'], change: 'supersedes A6: the progress line is transient. It is redacted by its publisher once the turn has settled and drained, and a client hides any progress line (and any retired fixed "waiting/waited for your Mac" status line) whose turn has ended before the redaction lands, and renders no tombstone for a redacted agent message; it never notifies, never reads edited and never becomes the roster preview' },
    { id: 'A8', sections: ['progress', 'device_wait'], change: 'tool activity, the todo list and every wait (a slow Mac step, an unreachable Mac before it is an outcome, Touch ID) share the one progress line; an answered wait returns the line to its previous text rather than saying it waited' },
    { id: 'A9', sections: ['interim'], change: 'the agent first interim remark of a turn is a real m.text message marked io.atum.interim:true (the acknowledgement); later remarks are also real messages, at most one per 20000 ms, redacted text only, dropped when they duplicate the answer; interim messages are never the answer and never suppress the no-reply banner' },
    { id: 'A10', sections: ['typing'], change: 'typing is on from the moment the agent takes a message until its answer or a terminal status, renewed every 20000 ms inside the 30000 ms Matrix timeout, and stays on while a Mac does a step; it pauses only while the agent waits for the person' },
    { id: 'A11', sections: ['notices'], change: 'only a real outcome persists as a notice: an unreachable Mac with the way out, out of Protons, trial ended, a routine that could not run, and the interrupted-work verification; text that only says the agent is working, waiting or waited is transient' }
  ]

  const fixtures = { ...v13.fixtures }
  const add = (file, kind, value, expect = 'accept', violation) => {
    const path = `fixtures/${file}`
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`)
    fixtures[path] = { ...kind, value, expect, ...(violation ? { violation } : {}) }
  }
  const message = name => ({ message: name })
  const machine = name => ({ machine: name })
  const steps = (...edges) => ({ steps: edges.map(([from, to, event]) => ({ from, to, event })) })

  const interim = { msgtype: 'm.text', body: 'Để mình xem video này rồi tóm tắt nhé.', 'io.atum.interim': true }
  add('interim-message.content.json', message('presentation.interim_message'), interim)
  add('interim-later.content.json', message('presentation.interim_message'), {
    ...interim, body: 'Video dài 40 phút, mình đang đọc phần phụ đề.'
  })
  add('interim-result-rejected.content.json', message('presentation.interim_message'), {
    ...interim, 'io.atum.result': { transaction: 'forbidden' }
  }, 'reject', 'forbidden_field')
  add('interim-progress-rejected.content.json', message('presentation.interim_message'), {
    ...interim, 'io.atum.progress': { profile: 'atum.agent-turns/1.3' }
  }, 'reject', 'forbidden_field')
  add('interim-unmarked-rejected.content.json', message('presentation.interim_message'), {
    msgtype: 'm.text', body: interim.body
  }, 'reject', 'missing')

  add('transient-policy.vector.json', message('presentation.transient_policy'), {
    privateOnly: true, redactAtSettle: true, clientHidesEnded: true, notifies: false, rosterPreview: false, editedMarker: false,
    persistentNotices: PERSISTENT_NOTICES
  })
  add('interim-policy.vectors.json', message('presentation.interim_vectors'), { vectors: [
    { name: 'the first remark is the acknowledgement', private: true, redacted: true, first: true, sinceLastMs: 0, duplicatesAnswer: false, decision: 'publish' },
    { name: 'a later remark waits for the rate limit', private: true, redacted: true, first: false, sinceLastMs: INTERIM_MIN_GAP_MS - 1, duplicatesAnswer: false, decision: 'hold' },
    { name: 'a later remark after twenty seconds publishes', private: true, redacted: true, first: false, sinceLastMs: INTERIM_MIN_GAP_MS, duplicatesAnswer: false, decision: 'publish' },
    { name: 'a remark that repeats the answer is dropped', private: true, redacted: true, first: false, sinceLastMs: 60_000, duplicatesAnswer: true, decision: 'drop' },
    { name: 'unredacted text fails closed', private: true, redacted: false, first: true, sinceLastMs: 0, duplicatesAnswer: false, decision: 'drop' },
    { name: 'groups get no interim remark', private: false, redacted: true, first: true, sinceLastMs: 0, duplicatesAnswer: false, decision: 'drop' }
  ] })
  add('typing-policy.vector.json', message('presentation.typing_policy'), {
    startsAt: 'take', stopsAt: 'answer_or_terminal', renewMs: TYPING_RENEW_MS, timeoutMs: TYPING_TIMEOUT_MS,
    deviceStepKeepsTyping: true, personWaitPausesTyping: true
  })

  add('transient-line-live.sequence.json', machine('transient_line'), steps(
    ['none', 'visible', 'progress_shown'],
    ['visible', 'visible', 'progress_edited'],
    ['visible', 'hidden', 'turn_ended'],
    ['hidden', 'redacted', 'redaction_landed']
  ))
  add('transient-line-history.sequence.json', machine('transient_line'), steps(
    ['none', 'hidden', 'loaded_ended']
  ))
  add('transient-line-late-edit.sequence.json', machine('transient_line'), steps(
    ['none', 'visible', 'progress_shown'],
    ['visible', 'hidden', 'turn_ended'],
    ['hidden', 'hidden', 'progress_edited']
  ))
  add('transient-line-reappears.sequence.json', machine('transient_line'), steps(
    ['hidden', 'visible', 'progress_shown']
  ), 'reject', 'transition')

  return { dir: 'spec/agent-turns/v1.4', carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) }
}

function readme(c) {
  return `# \`atum.agent-turns/1.4\`: acknowledge, keep working, transient progress

- **Row:** ${c.row}.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every execution, requeue, authority, outcome and presentation rule from 1 through 1.3 remains unchanged unless a numbered amendment below says it supersedes one.
- **Scope:** presentation only. The durable turn ledger, claim, lease, fence, Stop and final \`io.atum.result\` remain authoritative.
- **Providers:** ${c.providers.join('; ')}.
- **Consumers:** ${c.consumers.join('; ')}.
- **Checked by:** \`pnpm verify:s1-contracts\` and the \`@atum/protocol\` agent-turns 1.4 tests.

The shape is Hermes's own gateway: \`display.interim_assistant_messages\` (interim remarks are real messages), a typing indicator kept alive for the whole turn, and \`tool_progress\` edited in place then removed (\`cleanup_progress\`).

## 1. Acknowledge: interim agent messages (A9)

The agent's first interim remark of a turn (Hermes \`message.interim\`) is posted as an ordinary \`m.text\` in the agent's private chat with the owner and carries \`io.atum.interim: true\`. It notifies like any message and stays in history. Later interim remarks that say something to the person are also real messages.

- redacted text only, produced by Hermes's own redaction; a publisher that did not receive redacted text publishes nothing (fail closed);
- at most one interim message per ${INTERIM_MIN_GAP_MS} ms; a remark that arrives sooner is held (the newest held remark may publish when the gap opens) and a remark held when the turn ends is dropped;
- never a duplicate of the answer: a remark whose words repeat, or are contained in, the answer is dropped;
- body at most ${INTERIM_BODY_MAX_CHARS} characters; private owner chat only (a group gets receipt and typing only);
- an interim message never carries \`io.atum.result\` or \`io.atum.progress\`, is never the answer for the 180000 ms no-reply banner, and a client may use the marker to tell it from the answer.

## 2. Typing (A10)

Typing is on from the moment the agent takes a message until its answer or a terminal status. It is renewed every ${TYPING_RENEW_MS} ms inside the ${TYPING_TIMEOUT_MS} ms Matrix timeout. A Mac doing a step, slow or not, keeps typing on; it pauses only while the agent waits for the person (an approval, Touch ID, a clarifying question), the v1.1 \`waiting\` state. No status line exists merely to say "working".

## 3. One transient working line (A7, A8)

Tool activity (by category, never arguments or results), the todo checklist and every wait ("Waiting for the MacBook…", Touch ID, uploading) share the one \`io.atum.progress\` notice of 1.3 §2, edited in place and shown under the typing indicator as a light, muted row. An answered wait returns the line to its previous text; it never says "waited".

When the turn ends the line disappears:

- **publisher:** after the final answer text is known and queued edits are drained, the publisher redacts the progress root (a standard redaction of its own event) before it publishes the answer; later edits are dropped. This supersedes 1.3 A6, which kept the root collapsed to its last line.
- **client:** a client hides a progress line whose turn has ended even before the redaction lands. A turn has ended for a line once any later message from the same agent is neither a progress line nor an interim message (the answer, an outcome notice, a terminal status), or the line's marker says \`phase: settled\`. This also hides the settled lines of 1.3 and the retired fixed "waiting/waited for you on your Mac" status lines already in history. A hidden line stays hidden (\`transient_line\`: \`hidden\` is never followed by \`visible\`).
- **removed lines leave no trace:** a redacted message sent by an agent renders nothing (no "message deleted" tombstone): an agent removes only its own working lines and a duplicated interim remark. A redacted message from a person still renders as deleted.
- it never notifies, never reads "(edited)", never becomes the roster preview and never counts as an answer.

## 4. Answers and real outcomes (A11)

The answer is a new message and notifies. Only a real outcome persists as a notice: an unreachable Mac with the way out, out of Protons, trial ended, a routine that could not run, and the interrupted-work verification. Those are ordinary notices without \`io.atum.progress\`, so clients never hide them as transient.

## 5. Compatibility and security

Older clients render an interim message as a normal agent message, render a progress notice as the 1.3 notice and ignore \`io.atum.interim\`; a redaction removes a progress line for them too. Nothing here confers execution authority. As in 1.3, publishers apply Hermes redaction before publication; interim messages and the progress line carry no tool arguments, results, credentials or text from other rooms.
`
}
