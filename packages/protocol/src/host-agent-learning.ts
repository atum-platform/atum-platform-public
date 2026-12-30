import { z } from 'zod';
import { utf16Max } from './utf16-string-bounds.ts';

export const HOST_AGENT_LEARNING_REQUEST_MAX_BYTES = 262_144;
export const HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES = 524_288;

export const AGENT_LEARNING_TOOL_NAMES = [
  'memory',
  'skills_list',
  'skill_view',
  'skill_manage',
  'session_search',
] as const;

export type AgentLearningToolName = (typeof AGENT_LEARNING_TOOL_NAMES)[number];

export const AgentLearningToolNameSchema = z.enum(AGENT_LEARNING_TOOL_NAMES);

const encoder = new TextEncoder();

function withinUtf8Bytes(value: unknown, limit: number): boolean {
  try {
    const serialized = JSON.stringify(value);
    return typeof serialized === 'string' && encoder.encode(serialized).length <= limit;
  } catch {
    return false;
  }
}

export const HostAgentLearningHostRequestSchema = z
  .object({
    owner: z.string().uuid(),
    agent: z.string().uuid(),
    tool: AgentLearningToolNameSchema,
    arguments: z.record(z.string(), z.unknown()),
    requestId: z.string().min(1).check(utf16Max(512)),
  })
  .strict()
  .refine(
    (value) => withinUtf8Bytes(value, HOST_AGENT_LEARNING_REQUEST_MAX_BYTES),
    { message: `Request exceeds ${HOST_AGENT_LEARNING_REQUEST_MAX_BYTES} bytes` },
  );

export type HostAgentLearningHostRequest = z.infer<typeof HostAgentLearningHostRequestSchema>;

export const HostAgentLearningResponseSchema = z
  .object({
    tool: AgentLearningToolNameSchema,
    isError: z.boolean(),
    text: z.string(),
  })
  .strict()
  .refine(
    (value) => withinUtf8Bytes(value, HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES),
    { message: `Response exceeds ${HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES} bytes` },
  );

export type HostAgentLearningResponse = z.infer<typeof HostAgentLearningResponseSchema>;
