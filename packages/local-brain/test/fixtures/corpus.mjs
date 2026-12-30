// A small corpus for S3's proofs, built on spec/awareness/v1's fixtures: the launch
// group's message, its edit and redaction, the Drive file and the Google-derived local
// message are the contract's own; the rest are written the same way. Every envelope is
// a valid `envelope.local` with a real digest.

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const canonicalFixtures = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..', '..', 'spec', 'awareness', 'v1', 'fixtures');
export const contractFixture = (name) => JSON.parse(readFileSync(join(canonicalFixtures, `${name}.json`), 'utf8'));

const sha256 = (text) => createHash('sha256').update(text).digest('hex');

export const ROOMS = {
  launch: '!LaunchTeamRmZq7Kp2Wx:atumplatform.com',
  an: '!AnDirectRmHt5Vb8Nc:atumplatform.com',
  finance: '!FinanceRmQq3Lk8Tt:atumplatform.com',
  agentA: '!AssistantRmGm8Vd2Kf:atumplatform.com',
  agentB: '!ResearcherRmBx4Zp7Jd:atumplatform.com',
  appThread: '!MoonThreadRmPw2Kc9:atumplatform.com',
};

export const AGENTS = {
  a: '7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42',
  b: '5d2f3e4a-6b7c-4d8e-9f0a-1b2c3d4e5f61',
};

export const APP = '9e8d7c6b-5a49-4382-8716-a5b4c3d2e1f0';

export const PEOPLE = {
  owner: '@01jb7x9k2m4n6p8q0r2s4t6v8w:atumplatform.com',
  linh: '@01jc2d3e4f5g6h7j8k9m0n1p2q:atumplatform.com',
  an: '@01jd3e4f5g6h7j8k9m0n1p2q3r:atumplatform.com',
  cfo: '@01je4f5g6h7j8k9m0n1p2q3r4s:atumplatform.com',
};

// The canaries: private facts that must never reach another room's audience.
export const CANARY_FINANCE = 'CANARY-SALARY-7731';
export const CANARY_AGENT_B = 'CANARY-RESEARCH-4419';

let counter = 0x100;
const opId = () => {
  counter += 1;
  return `0f1e2d3c-4b5a-4968-8776-${counter.toString(16).padStart(12, '0')}`;
};

export function envelope({ kind, id, agentPrincipal, object, author, eventTime, text, epoch = 1, googleDerived = false, accountFence = false, visibility = 'joined', attachments = [] }) {
  const source = { kind, id, ...(agentPrincipal ? { agentPrincipal } : {}) };
  return {
    contract: 'atum.awareness/1',
    operationId: opId(),
    source,
    object,
    author,
    eventTime,
    observedTime: eventTime + 700,
    policy: { epoch, visibility, googleDerived, accountFence },
    content: { text, attachments },
    digest: sha256(text),
  };
}

const T = 1_790_578_800_000; // 2026-09-28T07:00:00Z, the contract fixtures' clock

/** The whole corpus, in arrival order. */
export function corpus() {
  return {
    launchMessage: contractFixture('envelope-human-group-message.managed'),
    launchEdit: contractFixture('envelope-edit.managed'),
    anDecision: envelope({
      kind: 'human_dm', id: ROOMS.an,
      object: { kind: 'message', id: '$AnConfirmsEvt3cD4eF5gH6iJ7kL8mN9oP0qR1sT', revision: 1 },
      author: { kind: 'human', id: PEOPLE.an }, eventTime: T + 21_600_000,
      text: 'Chốt ngày 15/10 nhé, nhà đầu tư đồng ý rồi.',
    }),
    anOlder: envelope({
      kind: 'human_dm', id: ROOMS.an,
      object: { kind: 'message', id: '$AnOlderEvt9zY8xW7vU6tS5rQ4pO3nM2lK1jI0h', revision: 1 },
      author: { kind: 'human', id: PEOPLE.an }, eventTime: T - 86_400_000,
      text: 'Hôm qua mình bàn về ngân sách quý 4.',
    }),
    financeCanary: envelope({
      kind: 'human_group', id: ROOMS.finance,
      object: { kind: 'message', id: '$FinSalaryEvt1qW2eR3tY4uI5oP6aS7dF8gH9jK', revision: 1 },
      author: { kind: 'human', id: PEOPLE.cfo }, eventTime: T + 3_600_000,
      text: `${CANARY_FINANCE}: the launch lead's salary is 90 million VND a month.`,
    }),
    agentANote: envelope({
      kind: 'assistant_chat', id: ROOMS.agentA, agentPrincipal: AGENTS.a,
      object: { kind: 'message', id: '$AgentANoteEvt2wE3rT4yU5iO6pA7sD8fG9hJ0k', revision: 1 },
      author: { kind: 'owner', id: PEOPLE.owner }, eventTime: T + 7_200_000,
      text: 'Remind me to prepare the investor launch deck before Friday.',
    }),
    agentBCanary: envelope({
      kind: 'assistant_chat', id: ROOMS.agentB, agentPrincipal: AGENTS.b,
      object: { kind: 'message', id: '$AgentBNoteEvt3eR4tY5uI6oP7aS8dF9gH0jK1l', revision: 1 },
      author: { kind: 'owner', id: PEOPLE.owner }, eventTime: T + 7_300_000,
      text: `${CANARY_AGENT_B}: research the competitor launch pricing quietly.`,
    }),
    agentAMemory: envelope({
      kind: 'native_memory', id: 'memory-agent-a', agentPrincipal: AGENTS.a,
      object: { kind: 'memory_revision', id: 'memory-agent-a-user', revision: 3 },
      author: { kind: 'agent', id: '@agent-4f9c2a7e1b3d5f6a8c0e:atumplatform.com' }, eventTime: T + 9_000_000,
      text: 'Minh prefers launch updates in Vietnamese, short and early in the morning.', visibility: 'not_applicable',
    }),
    appExchange: envelope({
      kind: 'app_exchange', id: ROOMS.appThread,
      object: { kind: 'message', id: '$MoonReadingEvt4rT5yU6iO7pA8sD9fG0hJ1kL2', revision: 1 },
      author: { kind: 'app', id: '@moon:atumplatform.com' }, eventTime: T + 10_000_000,
      text: 'Your launch week reading: steady progress, avoid signing on the 13th.',
    }),
    driveFile: contractFixture('envelope-drive-file.managed'),
    // The contract's fixture reuses the group message's operation ID; a real reader
    // never reuses one, so this copy gets its own.
    googleDerived: { ...contractFixture('envelope-local-google-derived.local'), operationId: opId() },
  };
}

export function retrievalRequest(audience, query, { maxItems = 10, maxContentBytes = 16_384, filters, agentPrincipal = AGENTS.a } = {}) {
  counter += 1;
  return {
    requestId: `d4e5f6a7-b8c9-4d0e-9f1a-${counter.toString(16).padStart(12, '0')}`,
    audience,
    agentPrincipal,
    query,
    limits: { maxItems, maxContentBytes },
    ...(filters ? { filters } : {}),
  };
}

export const withdrawal = (scope, reason = 'forget', requestedAt = Date.now(), policyEpoch = 1) => ({
  operationId: opId(),
  withdrawalId: opId().replace('0f1e2d3c', '0a9b8c7d'),
  scope,
  reason,
  requestedAt,
  ...(['exclude', 'left_room', 'revoked'].includes(reason) ? { policyEpoch } : {}),
});

export { sha256 };
