import { describe, expect, it } from 'vitest';
import {
  AGENT_LEARNING_TOOL_NAMES,
  HOST_AGENT_LEARNING_REQUEST_MAX_BYTES,
  HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES,
  HostAgentLearningHostRequestSchema,
  HostAgentLearningResponseSchema,
} from '../src/host-agent-learning';
import * as protocolIndex from '../src/index';

const OWNER = '11111111-1111-4111-8111-111111111111';
const AGENT = '22222222-2222-4222-8222-222222222222';

describe('host-agent-learning protocol contract', () => {
  it('exports constants and schemas from the package index', () => {
    expect(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES).toBe(262_144);
    expect(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES).toBe(524_288);
    expect(AGENT_LEARNING_TOOL_NAMES).toEqual([
      'memory',
      'skills_list',
      'skill_view',
      'skill_manage',
      'session_search',
    ]);
    expect(protocolIndex.HOST_AGENT_LEARNING_REQUEST_MAX_BYTES).toBe(262_144);
    expect(protocolIndex.HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES).toBe(524_288);
    expect(protocolIndex.HostAgentLearningHostRequestSchema).toBe(HostAgentLearningHostRequestSchema);
    expect(protocolIndex.HostAgentLearningResponseSchema).toBe(HostAgentLearningResponseSchema);
  });

  it('accepts exact-key requests for all 5 learning tools', () => {
    for (const tool of AGENT_LEARNING_TOOL_NAMES) {
      expect(
        HostAgentLearningHostRequestSchema.safeParse({
          owner: OWNER,
          agent: AGENT,
          tool,
          arguments: {},
          requestId: 'req-123',
        }).success,
      ).toBe(true);
    }
  });

  it('rejects unknown tools, extra keys, non-UUID ids, non-object arguments, and oversized requests', () => {
    const base = {
      owner: OWNER,
      agent: AGENT,
      tool: 'memory',
      arguments: { action: 'recall', target: 'memory' },
      requestId: 'req-123',
    };

    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, tool: 'terminal' }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, tool: 'execute_code' }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, extra: true }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, owner: 'not-a-uuid' }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, agent: 'not-a-uuid' }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, requestId: '' }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, requestId: 'r'.repeat(513) }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, arguments: [] }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, arguments: null }).success).toBe(false);
    expect(HostAgentLearningHostRequestSchema.safeParse({ ...base, arguments: 'raw' }).success).toBe(false);

    const oversized = {
      ...base,
      arguments: { content: 'a'.repeat(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES) },
    };
    expect(HostAgentLearningHostRequestSchema.safeParse(oversized).success).toBe(false);
  });

  it('validates closed response envelopes and enforces response byte cap', () => {
    for (const tool of AGENT_LEARNING_TOOL_NAMES) {
      expect(
        HostAgentLearningResponseSchema.safeParse({
          tool,
          isError: false,
          text: '{"entries":[]}',
        }).success,
      ).toBe(true);
    }

    expect(
      HostAgentLearningResponseSchema.safeParse({
        tool: 'memory',
        isError: true,
        text: '{"error":"unavailable"}',
      }).success,
    ).toBe(true);

    expect(
      HostAgentLearningResponseSchema.safeParse({
        tool: 'terminal',
        isError: false,
        text: 'ok',
      }).success,
    ).toBe(false);

    expect(
      HostAgentLearningResponseSchema.safeParse({
        tool: 'memory',
        isError: false,
        text: 'ok',
        extra: 1,
      }).success,
    ).toBe(false);

    expect(
      HostAgentLearningResponseSchema.safeParse({
        tool: 'memory',
        isError: false,
        text: 'x'.repeat(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES),
      }).success,
    ).toBe(false);
  });

  it('enforces exact compact JSON UTF-8 byte boundaries for multi-key requests and responses', () => {
    const encoder = new TextEncoder();

    const multiKeyArgs = {
      action: 'add',
      target: 'memory',
      a: '1',
      b: '2',
      c: '3',
      d: '4',
      content: '',
    };
    const reqTemplate = {
      owner: OWNER,
      agent: AGENT,
      tool: 'memory' as const,
      arguments: multiKeyArgs,
      requestId: 'req-boundary',
    };
    const reqOverhead = encoder.encode(JSON.stringify(reqTemplate)).length;
    const exactReq = {
      ...reqTemplate,
      arguments: {
        ...multiKeyArgs,
        content: 'x'.repeat(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES - reqOverhead),
      },
    };
    const overReq = {
      ...reqTemplate,
      arguments: {
        ...multiKeyArgs,
        content: 'x'.repeat(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES - reqOverhead + 1),
      },
    };

    expect(encoder.encode(JSON.stringify(exactReq)).length).toBe(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES);
    expect(encoder.encode(JSON.stringify(overReq)).length).toBe(HOST_AGENT_LEARNING_REQUEST_MAX_BYTES + 1);
    expect(HostAgentLearningHostRequestSchema.safeParse(exactReq).success).toBe(true);
    expect(HostAgentLearningHostRequestSchema.safeParse(overReq).success).toBe(false);

    const respTemplate = { tool: 'memory' as const, isError: false, text: '' };
    const respOverhead = encoder.encode(JSON.stringify(respTemplate)).length;
    const exactResp = {
      ...respTemplate,
      text: 'y'.repeat(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES - respOverhead),
    };
    const overResp = {
      ...respTemplate,
      text: 'y'.repeat(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES - respOverhead + 1),
    };

    expect(encoder.encode(JSON.stringify(exactResp)).length).toBe(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES);
    expect(encoder.encode(JSON.stringify(overResp)).length).toBe(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES + 1);
    expect(HostAgentLearningResponseSchema.safeParse(exactResp).success).toBe(true);
    expect(HostAgentLearningResponseSchema.safeParse(overResp).success).toBe(false);
  });
});
