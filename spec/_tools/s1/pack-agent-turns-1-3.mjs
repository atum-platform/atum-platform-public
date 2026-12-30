// atum.agent-turns/1.3 — the reliability-first presentation amendment.
// It follows 1.2's requeue text and adds the progress/waiting line plus the owner's
// public-by-default receipt/typing choice. This pack is presentation only: leases,
// turn-ledger state and final outcomes remain the execution authority.
import { arr, bool, constant, enumOf, int, obj, ref, str } from './lib.mjs'

const BASE_DIR = 'spec/agent-turns/v1.2'

export const PROGRESS_MIN_EDIT_MS = 3_000
export const PROGRESS_HEARTBEAT_MS = 180_000
export const PROGRESS_MAX_EDITS = 48
export const DEVICE_STEP_PROGRESS_MS = 5_000
export const WAITING_DEVICE_TIMEOUT_MS = 7_200_000
export const TOUCH_ID_TIMEOUT_MS = 60_000

const PROGRESS_PHASES = ['working', 'waiting', 'settled']
const PROGRESS_KINDS = ['interim', 'todo', 'heartbeat', 'device', 'touch_id', 'settled']

const TYPES13 = {
  event_id: str(2, 1024, '[$][!-~]+'),
  progress_phase: enumOf(PROGRESS_PHASES),
  progress_kind: enumOf(PROGRESS_KINDS),
  progress_marker: obj({
    profile: constant('atum.agent-turns/1.3'),
    scope: constant('owner_private'),
    phase: ref('progress_phase'),
    kind: ref('progress_kind'),
    revision: int(0, PROGRESS_MAX_EDITS)
  }, {
    device: str(1, 80),
    heartbeat: bool
  }),
  progress_content: obj({
    msgtype: constant('m.notice'),
    body: str(1, 1000),
    'io.atum.progress': ref('progress_marker')
  }, undefined, true),
  reply_relation: obj({
    'm.in_reply_to': obj({ event_id: ref('event_id') })
  }),
  replace_relation: obj({
    rel_type: constant('m.replace'),
    event_id: ref('event_id')
  })
}

const DIRECTIONS13 = {
  progress_to_owner_room: {
    description: 'One redacted progress notice in the agent owner private chat. It is presentation, never an outcome or execution authority.',
    forbidden_fields: ['io.atum.result', 'leaseToken', 'accessToken', 'refreshToken', 'token', 'credential', 'password', 'toolArguments', 'toolResult']
  },
  conformance: {
    description: 'Worked policy and state-machine examples; not a wire payload.',
    forbidden_fields: ['leaseToken', 'accessToken', 'refreshToken', 'credential', 'password']
  }
}

const MESSAGES13 = {
  'presentation.progress_notice': {
    direction: 'progress_to_owner_room',
    schema: obj({
      msgtype: constant('m.notice'),
      body: str(1, 1000),
      'm.relates_to': ref('reply_relation'),
      'io.atum.progress': ref('progress_marker')
    }, undefined, true)
  },
  'presentation.progress_notice_edit': {
    direction: 'progress_to_owner_room',
    schema: obj({
      msgtype: constant('m.notice'),
      body: str(1, 1002),
      'm.new_content': ref('progress_content'),
      'm.relates_to': ref('replace_relation'),
      'io.atum.progress': ref('progress_marker')
    }, undefined, true)
  },
  'presentation.receipt_policy': {
    direction: 'conformance',
    schema: obj({
      ownerDefaultReceipt: constant('m.read'),
      ownerOffReceipt: constant('m.read.private'),
      ownerTypingDefault: constant(true),
      agentGroupTarget: constant('addressed_or_admitted'),
      cumulative: constant(true)
    })
  },
  'presentation.progress_vectors': {
    direction: 'conformance',
    schema: obj({
      vectors: arr(obj({
        name: str(1, 120),
        private: bool,
        elapsedMs: int(0, 86_400_000),
        edits: int(0, 10_000),
        decision: enumOf(['publish', 'hold', 'settle', 'drop'])
      }), { min: 1, max: 32 })
    })
  }
}

const MACHINES13 = {
  client_progress: {
    states: ['sent', 'working', 'answered', 'terminal_unanswered'],
    initial: ['sent'],
    terminal: ['answered', 'terminal_unanswered'],
    transitions: [
      ['sent', 'working', 'progress_shown'],
      ['working', 'working', 'progress_edited'],
      ['working', 'working', 'progress_settled'],
      ['sent', 'answered', 'final_answer'],
      ['working', 'answered', 'final_answer'],
      ['sent', 'terminal_unanswered', 'terminal_status'],
      ['working', 'terminal_unanswered', 'terminal_status']
    ]
  },
  device_wait: {
    states: ['idle', 'routed', 'working', 'waiting_unreachable', 'waiting_touch_id', 'resumed', 'expired', 'ended'],
    initial: ['idle'],
    terminal: ['expired', 'ended'],
    transitions: [
      ['idle', 'routed', 'mac_selected'],
      ['idle', 'ended', 'turn_ended'],
      ['routed', 'working', 'work_started'],
      ['routed', 'ended', 'turn_ended'],
      ['working', 'waiting_unreachable', 'device_unreachable'],
      ['working', 'waiting_touch_id', 'touch_id_required'],
      ['waiting_unreachable', 'resumed', 'device_reconnected'],
      ['waiting_touch_id', 'resumed', 'touch_id_approved'],
      ['waiting_touch_id', 'expired', 'wait_timeout'],
      ['resumed', 'working', 'work_started'],
      ['waiting_unreachable', 'expired', 'wait_timeout'],
      ['working', 'ended', 'turn_ended'],
      ['waiting_unreachable', 'ended', 'turn_ended'],
      ['waiting_touch_id', 'ended', 'turn_ended'],
      ['resumed', 'ended', 'turn_ended']
    ]
  }
}

const PARAMETERS = {
  progress_min_edit_ms: PROGRESS_MIN_EDIT_MS,
  progress_heartbeat_ms: PROGRESS_HEARTBEAT_MS,
  progress_max_edits_per_turn: PROGRESS_MAX_EDITS,
  progress_body_max_chars: 1000,
  progress_private_chat_only: true,
  device_step_progress_ms: DEVICE_STEP_PROGRESS_MS,
  waiting_device_timeout_ms: WAITING_DEVICE_TIMEOUT_MS,
  touch_id_timeout_ms: TOUCH_ID_TIMEOUT_MS
}

const steps = (...edges) => ({ steps: edges.map(([from, to, event]) => ({ from, to, event })) })
const marker = (kind, phase, revision, extra = {}) => ({
  profile: 'atum.agent-turns/1.3', scope: 'owner_private', phase, kind, revision, ...extra
})

export function buildAgentTurns13({ base }) {
  const b = base(BASE_DIR)
  const baseContract = b.contract ?? JSON.parse(b.files.get('contract.json').toString('utf8'))
  if (baseContract.contract_id !== 'atum.agent-turns' || baseContract.version !== '1.2') {
    throw new Error(`${BASE_DIR} is not atum.agent-turns/1.2`)
  }

  const fixtures = {}
  const add = (file, kind, value, expect = 'accept', violation) => {
    const path = `fixtures/${file}`
    fixtures[path] = { ...kind, value, expect, ...(violation ? { violation } : {}) }
  }
  const message = name => ({ message: name })
  const machine = name => ({ machine: name })

  const original = {
    msgtype: 'm.notice',
    body: 'Mình sẽ kiểm tra lịch và tóm tắt các việc cần làm.',
    'm.relates_to': { 'm.in_reply_to': { event_id: '$owner-question' } },
    'io.atum.progress': marker('interim', 'working', 0)
  }
  add('progress-original.content.json', message('presentation.progress_notice'), original)

  const edit = {
    msgtype: 'm.notice',
    body: '* Đã kiểm tra lịch\n✓ Đọc lịch\n• Tóm tắt',
    'm.new_content': {
      msgtype: 'm.notice',
      body: 'Đã kiểm tra lịch\n✓ Đọc lịch\n• Tóm tắt',
      'io.atum.progress': marker('todo', 'working', 1)
    },
    'm.relates_to': { rel_type: 'm.replace', event_id: '$progress-root' },
    'io.atum.progress': marker('todo', 'working', 1)
  }
  add('progress-edit.content.json', message('presentation.progress_notice_edit'), edit)
  add('progress-heartbeat.content.json', message('presentation.progress_notice_edit'), {
    ...edit,
    body: '* Vẫn đang làm · 3 phút',
    'm.new_content': { msgtype: 'm.notice', body: 'Vẫn đang làm · 3 phút', 'io.atum.progress': marker('heartbeat', 'working', 2, { heartbeat: true }) },
    'io.atum.progress': marker('heartbeat', 'working', 2, { heartbeat: true })
  })
  add('progress-settled.content.json', message('presentation.progress_notice_edit'), {
    ...edit,
    body: '* Đã tóm tắt xong',
    'm.new_content': { msgtype: 'm.notice', body: 'Đã tóm tắt xong', 'io.atum.progress': marker('settled', 'settled', 3) },
    'io.atum.progress': marker('settled', 'settled', 3)
  })
  add('progress-result-rejected.content.json', message('presentation.progress_notice'), {
    ...original,
    'io.atum.result': { transaction: 'forbidden' }
  }, 'reject', 'forbidden_field')
  add('progress-group-rejected.content.json', message('presentation.progress_notice'), {
    ...original,
    'io.atum.progress': { ...original['io.atum.progress'], scope: 'group' }
  }, 'reject', 'const')

  add('receipt-policy.vector.json', message('presentation.receipt_policy'), {
    ownerDefaultReceipt: 'm.read', ownerOffReceipt: 'm.read.private', ownerTypingDefault: true,
    agentGroupTarget: 'addressed_or_admitted', cumulative: true
  })
  add('progress-policy.vectors.json', message('presentation.progress_vectors'), { vectors: [
    { name: 'private first narration publishes', private: true, elapsedMs: 0, edits: 0, decision: 'publish' },
    { name: 'groups never receive progress', private: false, elapsedMs: 10_000, edits: 0, decision: 'drop' },
    { name: 'edits are throttled for three seconds', private: true, elapsedMs: 2_999, edits: 1, decision: 'hold' },
    { name: 'the edit cap settles the line', private: true, elapsedMs: 3_000, edits: PROGRESS_MAX_EDITS, decision: 'settle' },
    { name: 'quiet work gets a heartbeat after three minutes', private: true, elapsedMs: PROGRESS_HEARTBEAT_MS, edits: 1, decision: 'publish' }
  ] })

  add('client-progress-answer.sequence.json', machine('client_progress'), steps(
    ['sent', 'working', 'progress_shown'],
    ['working', 'working', 'progress_edited'],
    ['working', 'working', 'progress_settled'],
    ['working', 'answered', 'final_answer']
  ))
  add('client-progress-not-answer.sequence.json', machine('client_progress'), steps(
    ['sent', 'answered', 'progress_shown']
  ), 'reject', 'transition')
  add('device-step.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'working', 'work_started'],
    ['working', 'ended', 'turn_ended']
  ))
  add('device-end-before-work.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'ended', 'turn_ended']
  ))
  add('device-unreachable-resume.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'working', 'work_started'],
    ['working', 'waiting_unreachable', 'device_unreachable'],
    ['waiting_unreachable', 'resumed', 'device_reconnected'],
    ['resumed', 'working', 'work_started'],
    ['working', 'ended', 'turn_ended']
  ))
  add('device-unreachable-expire.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'working', 'work_started'],
    ['working', 'waiting_unreachable', 'device_unreachable'],
    ['waiting_unreachable', 'expired', 'wait_timeout']
  ))
  add('device-touch-id.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'working', 'work_started'],
    ['working', 'waiting_touch_id', 'touch_id_required'],
    ['waiting_touch_id', 'resumed', 'touch_id_approved'],
    ['resumed', 'ended', 'turn_ended']
  ))
  add('device-touch-id-expire.sequence.json', machine('device_wait'), steps(
    ['idle', 'routed', 'mac_selected'],
    ['routed', 'working', 'work_started'],
    ['working', 'waiting_touch_id', 'touch_id_required'],
    ['waiting_touch_id', 'expired', 'wait_timeout']
  ))
  add('device-wait-before-route.sequence.json', machine('device_wait'), steps(
    ['idle', 'waiting_unreachable', 'device_unreachable']
  ), 'reject', 'transition')

  const contract = {
    contract_id: 'atum.agent-turns',
    version: '1.3',
    status: 'frozen',
    base: {
      contract: 'atum.agent-turns/1.2',
      path: BASE_DIR,
      sha256: b.digest,
      rule: 'additive text and presentation amendment: every /1, /1.1 and /1.2 execution shape and rule stays; 1.3 adds progress, waiting and receipt presentation only'
    },
    row: 'Reliability-first program §9.1–§9.2 and §16.4 contract 1 (2026-10-18)',
    providers: ['the Mac executor', 'the cloud controller'],
    consumers: ['atum-app desktop', 'atum-mobile', 'web and other Matrix clients'],
    parameters: PARAMETERS,
    amendments: [
      { id: 'A1', sections: ['receipts', 'typing'], change: 'the owner uses public m.read and public typing by default, controlled by one account privacy setting; off uses m.read.private and no public typing; an agent receipt in a group targets only a message addressed to or admitted by that agent, and cumulative receipts never reveal unrelated group reading' },
      { id: 'A2', sections: ['progress'], change: 'one redacted m.notice rich reply in the owner private chat carries io.atum.progress and is edited in place; groups never receive it; edits are at least 3000 ms apart, at most 48 per turn, at most 1000 characters, and never duplicate the final answer' },
      { id: 'A3', sections: ['client_turn'], change: 'progress_shown, progress_edited and progress_settled keep client_turn working; only the final m.text answer or a terminal status ends what the owner is owed; progress never suppresses the no-reply banner and never becomes the roster preview' },
      { id: 'A4', sections: ['progress'], change: 'message.interim and todo tool completion update the same line; after 180000 ms without new interim text a heartbeat may say only that work continues and elapsed minutes, with no tool names' },
      { id: 'A5', sections: ['device_wait'], change: 'ordinary Mac-routed steps post no separate wait notice; after 5000 ms they may update the progress line with the selected Mac; unreachable and Touch ID waits are published only after a real Mac is selected, name that Mac, resume on reconnect or approval, and an unreachable follow-up expires after 7200000 ms' },
      { id: 'A6', sections: ['settlement'], change: 'the progress root remains after the answer collapsed to its final line, edits are drained before the final answer, and queued or late edits are dropped after settlement' }
    ],
    types: TYPES13,
    directions: DIRECTIONS13,
    messages: MESSAGES13,
    invariants: [],
    state_machines: MACHINES13
  }

  return { dir: 'spec/agent-turns/v1.3', contract, fixtures, readme: readme(contract) }
}

function readme(c) {
  return `# \`atum.agent-turns/1.3\`: progress, waiting and public-by-default receipts

- **Row:** ${c.row}.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every execution, requeue, authority and outcome rule from 1 through 1.2 remains unchanged.
- **Scope:** presentation only. The durable turn ledger, claim, lease, fence, Stop and final \`io.atum.result\` remain authoritative.
- **Providers:** ${c.providers.join('; ')}.
- **Consumers:** ${c.consumers.join('; ')}.
- **Checked by:** \`pnpm verify:s1-contracts\` and the \`@atum/protocol\` agent-turns 1.3 tests.

## 1. Receipts and typing

The owner's single privacy switch is on by default: owner reads use public \`m.read\` and owner typing is public. When off, reads use \`m.read.private\` and public typing is not sent. Agent receipts remain public. In a group, an agent targets only an owner message addressed to or admitted by that agent; cumulative receipts must never reveal that it read unrelated group messages.

## 2. One progress line

Before a multi-step task, the agent may post one short, redacted \`m.notice\` rich reply in its private chat with the owner. It carries \`io.atum.progress\` so clients keep the turn working rather than treating the notice as an answer. \`message.interim\`, todo completion and honest device waits edit that same event with \`m.replace\`.

- private owner chat only; groups use receipt and typing only;
- at least ${PROGRESS_MIN_EDIT_MS} ms between edits and at most ${PROGRESS_MAX_EDITS} edits per turn;
- body at most 1000 characters after redaction;
- a quiet heartbeat after ${PROGRESS_HEARTBEAT_MS} ms names only elapsed work, never tools;
- progress never carries \`io.atum.result\`, never suppresses the no-reply banner and never becomes the roster preview;
- the final answer is a new \`m.text\`; before it, queued edits drain, the line settles to its last useful line, and later edits are dropped.

The cap of ${PROGRESS_MAX_EDITS} leaves room in one 50-event continuity page for the progress root and final answer while staying well inside the four-page continuity window.

## 3. Device waits

An ordinary Mac step posts no standalone “waiting” line. After the router selects a real Mac and the step lasts more than ${DEVICE_STEP_PROGRESS_MS} ms, the shared progress line may name the action and Mac. An unreachable or locked Mac gets one honest line after selection, never a past-tense “waited” line. Reconnect resumes the same turn. An unreachable follow-up expires after ${WAITING_DEVICE_TIMEOUT_MS} ms; Touch ID waits are bounded by ${TOUCH_ID_TIMEOUT_MS} ms.

## 4. State and compatibility

\`client_progress\` proves that progress leaves the client turn working until a final answer or terminal status. \`device_wait\` proves that no wait can be announced before a Mac is selected and that reconnect/approval resumes the same turn. Older clients render the standard \`m.notice\` and safely ignore \`io.atum.progress\`.

## 5. Security and privacy

The forwarder applies Hermes redaction before publication. Progress carries no tool arguments, results, credentials, message bodies from other rooms or execution authority. The marker says only presentation phase/kind, revision and optionally the selected device's owner-visible name.
`
}
