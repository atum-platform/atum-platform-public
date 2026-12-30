// atum.agent-turns/1.5 — the owner's 2026-11-10 "some language text is hard coded" amendment
// (backlog LOCALE-HARDCODED-1110). Audit: _atum-ops-scratch-1019/audits/2026-11-10-locale-hardcoded-audit.md.
// It is additive over 1.4: every 1.4 shape and fixture stays byte for byte. 1.4 says WHAT a client shows
// while an agent works; 1.5 lets the publisher say it as a semantic descriptor beside the readable body,
// so every client words the template copy in ITS OWN current language (an English desktop and a Japanese
// phone read the same Matrix event in their own words), and so a terminal outcome is a code plus bounded
// details rather than a sentence only the sender's language can read.
//
//   * `io.atum.presentation` — top-level closed `{version:1, code, args}` descriptor.
//   * `io.atum.result_details` — top-level closed details; existing result objects stay unchanged.
//   * `io.atum.result_warning` — top-level `{version:1, from}` answer/warning scalar offset.
//   * `io.atum.status` — scheduled/standing line `{version:1, code, details?}`.
// Strict old nested objects stay unchanged. Old content readers ignore top-level extensions.
// Dedicated AgentTurns.notice is not a reader for result-bearing notices or reply-less scheduled lines.
import { arr, bool, constant, enumOf, int, obj, ref, str } from './lib.mjs'
import { buildAgentTurns14 } from './pack-agent-turns-1-4.mjs'

const BASE_DIR = 'spec/agent-turns/v1.4'

export const PRESENTATION_VERSION = 1
export const PRESENTATION_ELAPSED_MINUTES_MAX = 1_440
export const PRESENTATION_TODO_COUNT_MAX = 100
export const RESULT_ROUTINE_TITLE_MAX_CHARS = 60
export const RESULT_DEVICE_NAME_MAX_CHARS = 80
export const RESULT_DEVICES_MAX = 8
export const RESULT_WARNING_FROM_MAX = 65_536

// The tool categories of agent-turns/1.4 A8 ("tool activity, by category, never arguments or results"); the
// same seven the desktop and the cloud controller already classify tool names into.
export const TOOL_ACTIVITIES = ['web', 'read', 'write', 'run', 'delegate', 'look', 'draw']

// The closed descriptor codes and the (kind, phase) of the progress marker each one may ride on.
export const PRESENTATION_PAIRING = {
  tool_activity: { kind: 'todo', phase: 'working' },
  todo_progress: { kind: 'todo', phase: 'working' },
  first_learning: { kind: 'todo', phase: 'working' },
  heartbeat: { kind: 'heartbeat', phase: 'working' },
  device_wait: { kind: 'device', phase: 'waiting' },
  touch_id: { kind: 'touch_id', phase: 'waiting' }
}

// The 22 codes of atum.agent-home/1.9 `status_code` (the codes the cloud controller's status outbox seals),
// the four of them that ride beside a real answer's text, and the one persistent notice that is not an outbox
// status (agent-turns/1.4 A11 "an unreachable Mac with the way out").
export const RESULT_STATUS_CODES = [
  'stopped', 'failed', 'deadline', 'couldnt_confirm', 'unfunded', 'trial_expired', 'queue_full',
  'memory_not_saved', 'couldnt_verify_mac', 'resuming_on_device', 'attachment_unsupported', 'thread_unsupported',
  'saved_to_drive', 'saved_as_copy', 'save_unconfirmed', 'reply_unreadable',
  'turn_limit', 'reminder_missed', 'stuck', 'access_final', 'daily_cap', 'daily_cap_warning'
]
export const ANSWER_STATUS_CODES = ['memory_not_saved', 'saved_to_drive', 'saved_as_copy', 'save_unconfirmed']
export const NOTICE_STATUS_CODES = [...RESULT_STATUS_CODES, 'device_unreachable']

const progressDescriptor = (code, args) => obj({
  version: constant(PRESENTATION_VERSION),
  code: constant(code),
  args
})

export function buildAgentTurns15({ base }) {
  const v14 = buildAgentTurns14({ base })
  const contract = structuredClone(v14.contract)
  if (contract.version !== '1.4') throw new Error(`${BASE_DIR} is not atum.agent-turns/1.4`)

  contract.version = '1.5'
  contract.base = {
    contract: 'atum.agent-turns/1.4',
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: 'additive presentation amendment: every /1 through /1.4 shape, rule and fixture stays; 1.5 adds the optional presentation descriptor beside the progress marker, bounded details beside result statuses, the answer/warning split and the scheduled status line, so each client words template copy in its own language'
  }
  contract.row = 'Owner direction 2026-11-10: some language text is hard coded; an English Mac shows the Vietnamese working indicator (LOCALE-HARDCODED-1110)'
  contract.parameters = {
    ...contract.parameters,
    presentation_version: PRESENTATION_VERSION,
    presentation_elapsed_minutes_max: PRESENTATION_ELAPSED_MINUTES_MAX,
    presentation_todo_count_max: PRESENTATION_TODO_COUNT_MAX,
    result_routine_title_max_chars: RESULT_ROUTINE_TITLE_MAX_CHARS,
    result_device_name_max_chars: RESULT_DEVICE_NAME_MAX_CHARS,
    result_devices_max: RESULT_DEVICES_MAX,
    result_warning_from_max: RESULT_WARNING_FROM_MAX
  }

  // --- the working line's descriptor -----------------------------------------------------------------------
  contract.types.tool_activity = enumOf(TOOL_ACTIVITIES)
  contract.types.presentation_descriptor = {
    anyOf: [
      progressDescriptor('tool_activity', obj({ activity: ref('tool_activity') })),
      progressDescriptor('todo_progress', obj({
        done: int(0, PRESENTATION_TODO_COUNT_MAX),
        total: int(1, PRESENTATION_TODO_COUNT_MAX)
      })),
      progressDescriptor('first_learning', obj({})),
      progressDescriptor('heartbeat', obj({ elapsed_minutes: int(1, PRESENTATION_ELAPSED_MINUTES_MAX) })),
      progressDescriptor('device_wait', obj({})),
      progressDescriptor('touch_id', obj({}))
    ]
  }
  // Keep the published strict marker unchanged; validate producer metadata at content level.
  contract.types.progress_content.optional = { 'io.atum.presentation': ref('presentation_descriptor') }
  for (const name of ['presentation.progress_notice', 'presentation.progress_notice_edit']) {
    contract.messages[name].schema.optional = {
      ...contract.messages[name].schema.optional, 'io.atum.presentation': ref('presentation_descriptor')
    }
  }

  // --- terminal outcomes -------------------------------------------------------------------------------------
  contract.types.uuid = str(undefined, undefined, '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')
  contract.types.transaction = str(1, 255, '[!-~]+')
  contract.types.result_status_code = enumOf(RESULT_STATUS_CODES)
  contract.types.answer_status_code = enumOf(ANSWER_STATUS_CODES)
  contract.types.notice_status_code = enumOf(NOTICE_STATUS_CODES)
  contract.types.result_details = obj({}, {
    // couldnt_confirm: the Macs that may have run it; resuming_on_device and device_unreachable: the Mac.
    devices: arr(str(1, RESULT_DEVICE_NAME_MAX_CHARS), { min: 1, max: RESULT_DEVICES_MAX }),
    // failed on a scheduled routine: the owner's own routine name, one line, no quote marks.
    routine_title: str(1, RESULT_ROUTINE_TITLE_MAX_CHARS),
    // attachment_unsupported: refused for a kind (unsupported), or on a controller that reads attachments (unreadable).
    attachment: enumOf(['unsupported', 'unreadable']),
    // device_unreachable: true when the agent carries on when the Mac is back, false when the owner must act now.
    resume: bool
  })
  contract.types.result_status_marker = obj({
    status: ref('notice_status_code')
  }, {
    invocation: ref('uuid'),
    transaction: ref('transaction'),
    stopEvent: str(2, 1024, '[$][!-~]+')
  })
  contract.types.answer_result_marker = obj({
    invocation: ref('uuid'),
    transaction: ref('transaction'),
    status: ref('answer_status_code')
  })
  contract.types.result_warning = obj({ version: constant(1), from: int(1, RESULT_WARNING_FROM_MAX) })
  contract.types.status_line_marker = obj({
    version: constant(PRESENTATION_VERSION),
    code: ref('notice_status_code')
  }, {
    details: ref('result_details')
  })

  const FORBIDDEN = ['io.atum.progress', 'io.atum.interim', 'leaseToken', 'accessToken', 'refreshToken', 'token', 'credential', 'password', 'toolArguments', 'toolResult']
  contract.directions.result_status_to_room = {
    description: 'A terminal or standing outcome notice from the agent in a room: a status code and bounded details beside a readable body. The body stays the sender-language fallback; a client words the code in its own language.',
    forbidden_fields: FORBIDDEN
  }
  contract.directions.answer_to_room = {
    description: 'An answer from the agent whose text ends with an appended localized warning (saved to Drive, saved as a copy, not confirmed, memory not saved). `io.atum.result_warning.from` separates the answer from the warning.',
    forbidden_fields: FORBIDDEN
  }
  contract.directions.scheduled_status_to_room = {
    description: 'A scheduled or standing line from the agent that is not the outcome of a turn (the daily-allowance heads-up, a missed reminder, a routine that did not finish). It never carries io.atum.result, so no client reads it as an answer.',
    forbidden_fields: ['io.atum.result', ...FORBIDDEN]
  }

  const replyRelation = ref('reply_relation')
  contract.messages['presentation.result_status_notice'] = {
    direction: 'result_status_to_room',
    schema: obj({
      msgtype: constant('m.notice'),
      body: str(1, 1000),
      'io.atum.result': ref('result_status_marker')
    }, { 'm.relates_to': replyRelation, 'io.atum.result_details': ref('result_details') }, true)
  }
  contract.messages['presentation.answer_with_warning'] = {
    direction: 'answer_to_room',
    schema: obj({
      msgtype: constant('m.text'),
      body: str(1, 65_536),
      'm.relates_to': replyRelation,
      'io.atum.result': ref('answer_result_marker'),
      'io.atum.result_warning': ref('result_warning')
    }, undefined, true)
  }
  contract.messages['presentation.scheduled_status_line'] = {
    direction: 'scheduled_status_to_room',
    schema: obj({
      msgtype: enumOf(['m.text', 'm.notice']),
      body: str(1, 1000),
      'io.atum.status': ref('status_line_marker')
    }, undefined, true)
  }
  contract.messages['presentation.descriptor_vectors'] = {
    direction: 'conformance',
    schema: obj({
      vectors: arr(obj({
        name: str(1, 160),
        kind: ref('progress_kind'),
        phase: ref('progress_phase'),
        descriptor: { type: 'object', additional: true },
        decision: enumOf(['render', 'fallback'])
      }), { min: 1, max: 64 })
    })
  }
  contract.messages['presentation.warning_split_vectors'] = {
    direction: 'conformance',
    schema: obj({
      vectors: arr(obj({
        name: str(1, 160),
        body: str(1, 65_536),
        warning_from: int(0, 1_000_000),
        decision: enumOf(['split', 'whole'])
      }), { min: 1, max: 32 })
    })
  }

  contract.amendments = [
    ...contract.amendments,
    { id: 'A12', sections: ['progress', 'presentation'], change: 'content may carry an optional closed io.atum.presentation descriptor {version:1, code, args}; the wire profile stays atum.agent-turns/1.3 with the strict marker unchanged so 1.3 and 1.4 content readers ignore the top-level extension and keep rendering body; an absent descriptor, an unknown version or code, malformed or oversized args, or a code that does not pair with the marker kind and phase means: render body' },
    { id: 'A13', sections: ['presentation'], change: 'the descriptor codes are tool_activity {activity: web|read|write|run|delegate|look|draw}, todo_progress {done,total}, first_learning {}, heartbeat {elapsed_minutes}, device_wait {} and touch_id {} (the Mac is the marker device); the descriptor never carries a raw tool name, argument, result, identifier or text the agent or a person wrote, and the agent narration and todo item text have no key and stay authored text' },
    { id: 'A14', sections: ['result'], change: 'io.atum.result.status covers every status code of atum.agent-home/1.9 on a notice, plus device_unreachable, with top-level io.atum.result_details (devices, routine_title, attachment, resume); an answer that ends with an appended warning carries io.atum.result_warning {version:1, from}, the scalar offset of the "\\n\\n" that starts the warning, so a client keeps the answer byte for byte and may replace only the warning' },
    { id: 'A15', sections: ['scheduled'], change: 'a scheduled or standing line that is not a turn outcome carries io.atum.status {version:1, code, details?} and never io.atum.result, which old clients read as an answer marker' }
  ]

  const fixtures = { ...v14.fixtures }
  const add = (file, kind, value, expect = 'accept', violation) => {
    const path = `fixtures/${file}`
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`)
    fixtures[path] = { ...kind, value, expect, ...(violation ? { violation } : {}) }
  }
  const message = name => ({ message: name })

  const marker15 = (kind, phase, revision, presentation, extra = {}) => ({
    profile: 'atum.agent-turns/1.3', scope: 'owner_private', phase, kind, revision, ...extra,
    ...(presentation ? { presentation } : {})
  })
  const descriptor = (code, args = {}) => ({ version: PRESENTATION_VERSION, code, args })
  const reply = { 'm.in_reply_to': { event_id: '$owner-question' } }
  const progress = ({ presentation, ...marker }) => ({ 'io.atum.progress': marker, ...(presentation ? { 'io.atum.presentation': presentation } : {}) })
  const original = (body, m) => ({ msgtype: 'm.notice', body, 'm.relates_to': reply, ...progress(m) })
  const edit = (body, m) => ({
    msgtype: 'm.notice',
    body: `* ${body}`,
    'm.new_content': { msgtype: 'm.notice', body, ...progress(m) },
    'm.relates_to': { rel_type: 'm.replace', event_id: '$progress-root' },
    ...progress(m)
  })

  // The reported symptom: a Vietnamese body for a started terminal tool, with the descriptor every client words itself.
  add('progress-presentation-tool-activity.content.json', message('presentation.progress_notice'),
    original('Đang chạy tác vụ…', marker15('todo', 'working', 0, descriptor('tool_activity', { activity: 'run' }))))
  add('progress-presentation-tool-activity-edit.content.json', message('presentation.progress_notice_edit'),
    edit('Đang tra cứu trên web…', marker15('todo', 'working', 1, descriptor('tool_activity', { activity: 'web' }))))
  add('progress-presentation-todo.content.json', message('presentation.progress_notice_edit'),
    edit('Đang đọc…\n✓ Đọc lịch\n• Tóm tắt', marker15('todo', 'working', 2, descriptor('todo_progress', { done: 1, total: 2 }))))
  add('progress-presentation-first-learning.content.json', message('presentation.progress_notice'),
    original('Mình đang làm quen với bạn…', marker15('todo', 'working', 0, descriptor('first_learning'))))
  add('progress-presentation-heartbeat.content.json', message('presentation.progress_notice_edit'),
    edit('Vẫn đang làm · 3 phút', marker15('heartbeat', 'working', 3, descriptor('heartbeat', { elapsed_minutes: 3 }), { heartbeat: true })))
  add('progress-presentation-device-wait.content.json', message('presentation.progress_notice_edit'),
    edit('Đang chờ MacBook của Minh…', marker15('device', 'waiting', 4, descriptor('device_wait'), { device: 'MacBook của Minh' })))
  add('progress-presentation-touch-id.content.json', message('presentation.progress_notice_edit'),
    edit('Đang chờ bạn xác nhận Touch ID trên Mac mini.', marker15('touch_id', 'waiting', 5, descriptor('touch_id'), { device: 'Mac mini' })))
  add('progress-presentation-unknown-activity-rejected.content.json', message('presentation.progress_notice'),
    original('Đang chạy tác vụ…', marker15('todo', 'working', 0, descriptor('tool_activity', { activity: 'teleport' }))), 'reject', 'variant')
  add('progress-presentation-raw-tool-name-rejected.content.json', message('presentation.progress_notice'),
    original('Đang chạy tác vụ…', marker15('todo', 'working', 0, descriptor('tool_activity', { activity: 'run', tool: 'terminal' }))), 'reject', 'variant')
  add('progress-presentation-oversize-heartbeat-rejected.content.json', message('presentation.progress_notice_edit'),
    edit('Vẫn đang làm', marker15('heartbeat', 'working', 3, descriptor('heartbeat', { elapsed_minutes: PRESENTATION_ELAPSED_MINUTES_MAX + 1 }), { heartbeat: true })), 'reject', 'variant')
  add('progress-presentation-future-version-rejected.content.json', message('presentation.progress_notice'),
    original('Đang chạy tác vụ…', marker15('todo', 'working', 0, { version: 2, code: 'tool_activity', args: { activity: 'run' } })), 'reject', 'variant')

  const vectorOf = (name, kind, phase, desc, decision) => ({ name, kind, phase, descriptor: desc, decision })
  add('presentation-descriptor.vectors.json', message('presentation.descriptor_vectors'), { vectors: [
    vectorOf('a tool category renders', 'todo', 'working', descriptor('tool_activity', { activity: 'run' }), 'render'),
    vectorOf('a todo count renders', 'todo', 'working', descriptor('todo_progress', { done: 2, total: 5 }), 'render'),
    vectorOf('a finished todo list renders', 'todo', 'working', descriptor('todo_progress', { done: 5, total: 5 }), 'render'),
    vectorOf('first learning renders', 'todo', 'working', descriptor('first_learning'), 'render'),
    vectorOf('a heartbeat renders', 'heartbeat', 'working', descriptor('heartbeat', { elapsed_minutes: 3 }), 'render'),
    vectorOf('a Mac wait renders', 'device', 'waiting', descriptor('device_wait'), 'render'),
    vectorOf('a Touch ID wait renders', 'touch_id', 'waiting', descriptor('touch_id'), 'render'),
    vectorOf('an unknown category falls back to the body', 'todo', 'working', descriptor('tool_activity', { activity: 'teleport' }), 'fallback'),
    vectorOf('a raw tool name falls back to the body', 'todo', 'working', descriptor('tool_activity', { activity: 'run', tool: 'terminal' }), 'fallback'),
    vectorOf('a missing category falls back to the body', 'todo', 'working', descriptor('tool_activity'), 'fallback'),
    vectorOf('a future version falls back to the body', 'todo', 'working', { version: 2, code: 'tool_activity', args: { activity: 'run' } }, 'fallback'),
    vectorOf('an unknown code falls back to the body', 'todo', 'working', descriptor('mac_is_sleepy'), 'fallback'),
    vectorOf('a zero-minute heartbeat falls back to the body', 'heartbeat', 'working', descriptor('heartbeat', { elapsed_minutes: 0 }), 'fallback'),
    vectorOf('a done count above the total falls back to the body', 'todo', 'working', descriptor('todo_progress', { done: 6, total: 5 }), 'fallback'),
    vectorOf('an activity descriptor on a Mac wait falls back to the body', 'device', 'waiting', descriptor('tool_activity', { activity: 'run' }), 'fallback'),
    vectorOf('a heartbeat on the working line falls back to the body', 'todo', 'working', descriptor('heartbeat', { elapsed_minutes: 3 }), 'fallback'),
    vectorOf('a Mac wait on a settled line falls back to the body', 'settled', 'settled', descriptor('device_wait'), 'fallback'),
    vectorOf('a descriptor that is not an object falls back to the body', 'todo', 'working', { version: 1, code: 'tool_activity', args: 'run' }, 'fallback')
  ] })

  // Terminal outcomes: answer text and the appended warning.
  const answer = 'Mình đã tóm tắt xong video và lưu ghi chú.'
  const warningVi = 'Mình đã lưu bản ghi vào Atum Drive.'
  const answerBody = `${answer}\n\n${warningVi}`
  const answerMarker = { invocation: '6f1c9b1e-7b4a-4a3c-9f0e-2d4c5a6b7c8d', transaction: 'turn-6f1c9b1e-answer-1', status: 'saved_to_drive' }
  add('result-answer-warning.content.json', message('presentation.answer_with_warning'), {
    msgtype: 'm.text', body: answerBody, 'm.relates_to': reply,
    'io.atum.result': answerMarker, 'io.atum.result_warning': { version: 1, from: [...answer].length }
  })
  add('result-answer-warning-status-rejected.content.json', message('presentation.answer_with_warning'), {
    msgtype: 'm.text', body: answerBody, 'm.relates_to': reply,
    'io.atum.result': { ...answerMarker, status: 'stopped' }, 'io.atum.result_warning': { version: 1, from: [...answer].length }
  }, 'reject', 'enum')
  add('result-answer-warning-zero-offset-rejected.content.json', message('presentation.answer_with_warning'), {
    msgtype: 'm.text', body: answerBody, 'm.relates_to': reply,
    'io.atum.result': answerMarker, 'io.atum.result_warning': { version: 1, from: 0 }
  }, 'reject', 'bound')
  add('result-answer-warning-progress-rejected.content.json', message('presentation.answer_with_warning'), {
    msgtype: 'm.text', body: answerBody, 'm.relates_to': reply,
    'io.atum.result': answerMarker, 'io.atum.result_warning': { version: 1, from: [...answer].length },
    'io.atum.progress': marker15('todo', 'working', 0)
  }, 'reject', 'forbidden_field')

  const notice = (body, status, extra = {}, relation = reply) => ({
    msgtype: 'm.notice', body, ...(relation ? { 'm.relates_to': relation } : {}),
    'io.atum.result': { invocation: answerMarker.invocation, transaction: 'turn-6f1c9b1e-status-1', status },
    ...(extra.details ? { 'io.atum.result_details': extra.details } : {})
  })
  add('result-status-failed-routine.content.json', message('presentation.result_status_notice'),
    notice('Việc “Báo cáo tuần” lần này chưa làm xong vì Atum gặp trục trặc ở phía máy chủ.', 'failed', { details: { routine_title: 'Báo cáo tuần' } }))
  add('result-status-couldnt-confirm.content.json', message('presentation.result_status_notice'),
    notice('Mình chưa xác nhận được kết quả. Việc này có thể đã chạy trên MacBook của Minh.', 'couldnt_confirm', { details: { devices: ['MacBook của Minh', 'Mac mini'] } }))
  add('result-status-resuming-on-device.content.json', message('presentation.result_status_notice'),
    notice('Mình đã dừng việc trên đám mây và đang làm tiếp trên MacBook của Minh.', 'resuming_on_device', {
      stopEvent: '$atum-occurrence-6f1c9b1e-7b4a-4a3c-9f0e-2d4c5a6b7c8d', details: { devices: ['MacBook của Minh'] }
    }))
  add('result-status-attachment-unreadable.content.json', message('presentation.result_status_notice'),
    notice('Mình chưa đọc được tệp đính kèm này.', 'attachment_unsupported', { details: { attachment: 'unreadable' } }))
  add('result-status-device-unreachable.content.json', message('presentation.result_status_notice'),
    notice('MacBook của Minh đang tắt hoặc đã khoá.', 'device_unreachable', { details: { devices: ['MacBook của Minh'], resume: true } }))
  add('result-status-unfunded.content.json', message('presentation.result_status_notice'),
    notice('Mình chưa trả lời được vì tài khoản hiện không còn lượt dùng Atum.', 'unfunded'))
  add('result-status-unknown-code-rejected.content.json', message('presentation.result_status_notice'),
    notice('Có lỗi.', 'melted'), 'reject', 'enum')
  add('result-status-raw-identifier-rejected.content.json', message('presentation.result_status_notice'),
    notice('Có lỗi.', 'failed', { details: { routine_title: 'Báo cáo tuần', occurrence: '6f1c9b1e-7b4a-4a3c-9f0e-2d4c5a6b7c8d' } }), 'reject', 'unknown_field')
  add('result-status-long-routine-title-rejected.content.json', message('presentation.result_status_notice'),
    notice('Có lỗi.', 'failed', { details: { routine_title: 'x'.repeat(RESULT_ROUTINE_TITLE_MAX_CHARS + 1) } }), 'reject', 'bound')
  add('result-status-scalar-name-bound.content.json', message('presentation.result_status_notice'),
    notice('Names.', 'failed', { details: { devices: ['😀'.repeat(80)], routine_title: '😀'.repeat(60) } }))
  add('result-status-scalar-name-oversize-rejected.content.json', message('presentation.result_status_notice'),
    notice('Names.', 'failed', { details: { routine_title: '😀'.repeat(61) } }), 'reject', 'bound')
  add('result-status-progress-rejected.content.json', message('presentation.result_status_notice'), {
    ...notice('Có lỗi.', 'failed'), 'io.atum.progress': marker15('todo', 'working', 0)
  }, 'reject', 'forbidden_field')

  const line = (body, code, details, msgtype = 'm.text') => ({
    msgtype, body, 'io.atum.status': { version: PRESENTATION_VERSION, code, ...(details ? { details } : {}) }
  })
  add('status-line-daily-cap-warning.content.json', message('presentation.scheduled_status_line'),
    line('Hôm nay mình đã dùng gần hết hạn mức. Mình vẫn chạy bình thường, chỉ báo bạn biết thôi.', 'daily_cap_warning'))
  add('status-line-routine-failed.content.json', message('presentation.scheduled_status_line'),
    line('Việc “Hỏi thăm” lần này chưa làm xong vì Atum gặp trục trặc ở phía máy chủ.', 'failed', { routine_title: 'Hỏi thăm' }, 'm.notice'))
  add('status-line-reminder-missed.content.json', message('presentation.scheduled_status_line'),
    line('Mình đã lỡ giờ nhắc việc này vì lúc đó không chạy được.', 'reminder_missed'))
  add('status-line-result-rejected.content.json', message('presentation.scheduled_status_line'), {
    ...line('Có lỗi.', 'failed'), 'io.atum.result': { transaction: 'forbidden' }
  }, 'reject', 'forbidden_field')
  add('status-line-future-version-rejected.content.json', message('presentation.scheduled_status_line'), {
    msgtype: 'm.text', body: 'Có lỗi.', 'io.atum.status': { version: 2, code: 'failed' }
  }, 'reject', 'const')

  add('result-warning-split.vectors.json', message('presentation.warning_split_vectors'), { vectors: [
    { name: 'the warning splits off after the answer', body: answerBody, warning_from: [...answer].length, decision: 'split' },
    { name: 'an offset inside an astral-plane answer counts scalars, not UTF-16 units', body: '😀😀\n\nSaved to Drive.', warning_from: 2, decision: 'split' },
    { name: 'combining marks and ZWJ count individual scalars', body: 'é👩‍💻\n\nSaved.', warning_from: 5, decision: 'split' },
    { name: 'an offset past the body keeps the whole body', body: answerBody, warning_from: [...answerBody].length + 1, decision: 'whole' },
    { name: 'an offset not on the separator keeps the whole body', body: answerBody, warning_from: 3, decision: 'whole' },
    { name: 'a body with no warning text keeps the whole body', body: `${answer}\n\n`, warning_from: [...answer].length, decision: 'whole' },
    { name: 'an absent offset (0 here) keeps the whole body', body: answerBody, warning_from: 0, decision: 'whole' }
  ] })

  return { dir: 'spec/agent-turns/v1.5', carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) }
}

function readme(c) {
  return `# \`atum.agent-turns/1.5\`: say it once, word it in each viewer's language

- **Row:** ${c.row}.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every execution, requeue, authority, outcome and presentation rule from 1 through 1.4 remains unchanged.
- **Scope:** presentation only. The durable turn ledger, claim, lease, fence, Stop and final \`io.atum.result\` remain authoritative; no descriptor confers authority.
- **Providers:** ${c.providers.join('; ')}.
- **Consumers:** ${c.consumers.join('; ')}.
- **Checked by:** \`pnpm verify:s1-contracts\` and the \`@atum/protocol\` agent-turns 1.5 tests.

## Why

1.4 fixed what the working line is. The text is still one sentence in the producer's language, so an English Mac shows "Đang chạy tác vụ…" when the agent runs on a controller or a Mac whose language is Vietnamese. 1.5 keeps that readable sentence as the \`body\` (every client, Element X included, can show it) and adds a small semantic descriptor beside it. A client that understands the descriptor words it in its own current language, with no new Matrix event and no edit when the viewer changes language. A client that does not, or a descriptor it does not trust, shows \`body\`.

## 1. The working line's descriptor (A12, A13)

\`io.atum.presentation\` is an optional TOP-LEVEL content key: \`{"version":1,"code":"…","args":{…}}\`. The closed \`io.atum.progress\` object is unchanged, including profile \`atum.agent-turns/1.3\`. The descriptor is a sibling of the marker on originals and on both the outer edit and inside \`m.new_content\`.


| code | args | marker \`kind\` / \`phase\` | words |
|---|---|---|---|
| \`tool_activity\` | \`activity\`: \`web\\|read\\|write\\|run\\|delegate\\|look\\|draw\` | \`todo\` / \`working\` | "Running a task…" |
| \`todo_progress\` | \`done\` 0–${PRESENTATION_TODO_COUNT_MAX}, \`total\` 1–${PRESENTATION_TODO_COUNT_MAX}, \`done ≤ total\` | \`todo\` / \`working\` | the generated wrapper over the checklist (the item text stays authored) |
| \`first_learning\` | none | \`todo\` / \`working\` | the first-run learning line |
| \`heartbeat\` | \`elapsed_minutes\` 1–${PRESENTATION_ELAPSED_MINUTES_MAX} | \`heartbeat\` / \`working\` | "Still working · 3 min" |
| \`device_wait\` | none (the Mac is the marker's \`device\`) | \`device\` / \`waiting\` | "Waiting for {device}…" |
| \`touch_id\` | none (the Mac is the marker's \`device\`) | \`touch_id\` / \`waiting\` | the Touch ID wait |

The category is the one of 1.4 A8 and the clients' existing classifier. The descriptor never carries a raw tool name, tool argument, tool result, path, identifier or a sentence written by the agent or a person: the narration and the todo item text have no key and always stay authored text. The device name is the marker's existing \`device\`: the owner-visible name of the Mac, at most ${RESULT_DEVICE_NAME_MAX_CHARS} characters, one line, control characters stripped by the publisher.

**Consumer rule.** Render the descriptor only when \`version\` is 1, \`code\` is known, \`args\` match the table exactly (no other key, in range, \`done ≤ total\`) and the code pairs with the marker's \`kind\` and \`phase\`. Anything else, including an absent descriptor, means render \`body\`. An unknown version or code is never an error: a later minor adds codes and a client that predates them keeps the body. The working line stays transient, private and silent (1.4 A7).

## 2. Terminal outcomes (A14)

\`io.atum.result.status\` is the code of a notice that says an outcome in words. The notice carries every code of \`atum.agent-home/1.9\` \`status_code\` (${RESULT_STATUS_CODES.length} codes) and \`device_unreachable\`, the persistent notice of 1.4 A11. The top-level sibling \`io.atum.result_details\` carries only what the sentence interpolates: \`devices\` (up to ${RESULT_DEVICES_MAX} Mac names, at most ${RESULT_DEVICE_NAME_MAX_CHARS} characters each: the Macs that may have run it, the Mac a turn resumes on, the Mac that is unreachable), \`routine_title\` (a scheduled routine that did not finish: the owner's own name for it, one line, no quote marks, at most ${RESULT_ROUTINE_TITLE_MAX_CHARS} characters), \`attachment\` (\`unsupported\`|\`unreadable\`) and \`resume\` (the agent carries on when the Mac is back). \`details\` has no other key: no identifier, path or raw reason. \`stopEvent\` is unchanged.

**Answer and warning.** An answer that ends with an appended warning (\`memory_not_saved\`, \`saved_to_drive\`, \`saved_as_copy\`, \`save_unconfirmed\`) is the answer text, then \`\\n\\n\`, then the sender's wording of the code. The top-level sibling \`io.atum.result_warning {version:1, from}\` carries the number of Unicode scalar values of the event's body before that separator. A client keeps those scalars byte for byte and may replace only what follows with its own wording; when \`from\` is absent, past the end, or not on a separator followed by text, it shows the whole body. When an answer is split into parts, \`io.atum.result_warning\` rides only on the part that holds the warning (the last), and is counted in that part's body.

## 3. Scheduled and standing lines (A15)

The daily-allowance heads-up, a missed reminder and a routine that did not finish are not outcomes of a turn: they are posted by the agent on a schedule. They carry \`io.atum.status\` (\`{"version":1,"code","details"?}\`, the same codes and details) and never \`io.atum.result\`, which clients of every older version read as an answer marker. The body is the sender-language fallback.

The dedicated AgentTurns.notice API requires a reply relation and is not a consumer of reply-less scheduled lines. Generic timeline readers accept them as ordinary Matrix messages.

## 4. The body language

The body is rendered in the account's explicit language when one is known, else the first confirmed supported language a client reported, else the documented default Vietnamese; never from the time zone or a consent language. A retry of the same Matrix transaction carries the same body. The language bridge that gives the cloud controller that language is a platform concern, not part of this wire contract.

Publishers MUST strip control characters and newlines from every details string, use owner-visible one-line names only, and never put paths in details string values. New details name bounds count Unicode scalar values (80 per device, 60 per routine title), as both pack validators do; Zod uses a scalar-count refinement rather than its UTF-16-counting .max(). Existing pre-1.5 bounds are unchanged. Consumer envelopes retain unknown/malformed optional descriptors; only producer/conformance validation uses the closed descriptor union.

## 5. Compatibility and security

Every 1.3 and 1.4 fixture is carried unchanged. Older content readers render \`body\` and ignore top-level \`io.atum.presentation\`, \`io.atum.result_details\`, \`io.atum.result_warning\` and \`io.atum.status\`; existing closed nested objects retain their published shape; a redaction still removes a progress line. Descriptors are validated against room, sender and binding exactly as the notices that carry them (a person's literal "Stopped." is not a system status). Nothing here carries tool arguments, results, credentials or text from other rooms.
`
}
