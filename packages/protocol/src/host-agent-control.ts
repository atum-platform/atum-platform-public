import {z} from 'zod';
import { utf16Max } from "./utf16-string-bounds.ts";
const agent=z.string().uuid();
const job=z.string().min(1).check(utf16Max(512));
const editorJob = z.string().regex(/^[A-Za-z0-9_-]{1,128}$/);
const stamp = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const revision = stamp.min(1);
const clock = { hour: z.number().int().min(0).max(23), minute: z.number().int().min(0).max(59) };
const writeSchedule = z.discriminatedUnion('kind', [
 z.object({kind:z.literal('once'),runAt:z.iso.datetime({offset:true})}).strict(),
 z.object({kind:z.literal('daily'),...clock}).strict(),
 z.object({kind:z.literal('weekly'),...clock,weekdays:z.array(z.number().int().min(1).max(7)).min(1).max(7)
  .refine(days=>new Set(days).size===days.length)}).strict(),
 z.object({kind:z.literal('monthly'),...clock,day:z.number().int().min(1).max(31)}).strict(),
]);
const definition = {
 title:z.string().min(1).check(utf16Max(240)),instruction:z.string().min(1).check(utf16Max(40000))
  .refine(value=>Array.from(value).length<=20000 && new TextEncoder().encode(value).length<=65536),
 timezone:z.string().min(1).check(utf16Max(128)),enabled:z.boolean(),notifications:z.boolean(),
};
const fence = {routineId:editorJob,expectedRevision:revision};
const editorCommand = z.discriminatedUnion('operation',[
 z.object({operation:z.literal('list')}).strict(),
 z.object({operation:z.literal('runs'),routineId:editorJob}).strict(),
 z.object({operation:z.literal('create'),requestId:z.string().uuid(),...definition,schedule:writeSchedule}).strict(),
 z.object({operation:z.literal('update'),...fence,...definition,schedule:writeSchedule.nullable()}).strict(),
 z.object({operation:z.literal('run'),...fence}).strict(),
 z.object({operation:z.literal('delete'),...fence}).strict(),
]);
const editorRun = z.object({
 occurrenceId:z.string(), scheduledAt:stamp, state:z.literal('completed'),outcome:z.enum(['answered','failed']),
}).strict();
const editorRow = z.object({
 id:editorJob,...definition,revision,nextRunAt:stamp.nullable(),lastRun:editorRun.nullable(),
 schedule:z.union([writeSchedule,z.object({kind:z.literal('interval'),everyHours:z.number().int().min(1).max(8760)}).strict(),
  z.object({kind:z.enum(['interval','cron','native'])}).strict()]),
}).strict();
const editorAction = z.literal('routine_editor');
export const HOST_ROUTINE_REQUEST_MAX_BYTES = 128 * 1024;
export const HOST_ROUTINE_RESPONSE_MAX_BYTES = 4_500_000;

export const HostAgentControlRequestSchema=z.discriminatedUnion('action',[
 z.object({agent,action:z.literal('pause')}).strict(),
 z.object({agent,action:z.literal('resume')}).strict(),
 z.object({agent,action:z.literal('routine_on'),job}).strict(),
 z.object({agent,action:z.literal('routine_off'),job}).strict(),
 z.object({agent,action:editorAction,command:editorCommand}).strict(),
]);
export type HostAgentControlRequest=z.infer<typeof HostAgentControlRequestSchema>;
export type HostAgentControlHostRequest=HostAgentControlRequest & {owner:string;requestId:string};
export const HostAgentControlResponseSchema=z.union([z.object({
 action:z.enum(['pause','resume','routine_on','routine_off']),
 changed:z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
}).strict(),
 z.object({action:editorAction,timezone:definition.timezone,routines:z.array(editorRow)}).strict(),
 z.object({action:editorAction,routine:editorRow}).strict(),
 z.object({action:editorAction,deleted:z.object({id:editorJob,revision}).strict()}).strict(),
 z.object({action:editorAction,runs:z.array(editorRun).max(1)}).strict(),
]);
export type HostAgentControlResponse=z.infer<typeof HostAgentControlResponseSchema>;
