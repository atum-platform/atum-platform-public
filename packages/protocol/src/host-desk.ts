import {z} from 'zod';
import { utf16Max } from "./utf16-string-bounds.ts";

export const HOST_DESK_MAX_BYTES = 64 * 1024;
const uuid = z.string().uuid();
/** Optional root-qualified relative path: home[/…] or work[/…]; omitted means home. */
export const HostDeskPathSchema = z.string().check(utf16Max(2048)).refine(path =>
  path === path.normalize('NFC') && !/[\u0000-\u001f\\]/u.test(path) &&
  !path.startsWith('/') && !path.split('/').some(part=>part==='..' || part==='.') &&
  /^(home|work)(\/[^/]+)*$/u.test(path));
export const HostDeskRequestSchema = z.discriminatedUnion('read',[
  z.object({agent:uuid,read:z.literal('schedule'),summary:z.literal(true).optional()}).strict(),
  z.object({agent:uuid,read:z.literal('memory')}).strict(),
  z.object({agent:uuid,read:z.literal('files'),path:HostDeskPathSchema.optional()}).strict(),
]);
export type HostDeskRequest = z.infer<typeof HostDeskRequestSchema>;
export type HostDeskHostRequest = HostDeskRequest & {owner:string;requestId:string};
const timestamp = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const date = z.iso.datetime({offset:true}).nullable();
/** Native audit reason for a stopped job; one trimmed line, no control characters, no instructions. */
const pausedReason = z.string().min(1).check(utf16Max(160)).refine(value=>value.trim().length>0 && !/[\u0000-\u001f\u007f]/u.test(value));
export const HostDeskScheduleResponseSchema = z.object({
  read:z.literal('schedule'),observedAt:timestamp,jobs:z.array(z.object({
    id:z.string(),name:z.string(),kind:z.enum(['cron','interval','once']),display:z.string(),timezone:z.string().nullable(),
    state:z.enum(['scheduled','paused','running','completed','error']),nextRunAt:date,lastRunAt:date,
    lastStatus:z.enum(['ok','error']).nullable(),expr:z.string().nullable(),minutes:z.number().positive().nullable(),runAt:date,
    /** Native `paused_reason` (owner_pause, owner_routine_off, an operator note), never instructions.
     *  Optional so an older G14 without the field still validates. */
    pausedReason:pausedReason.nullable().optional(),
  }).strict()).max(32),truncated:z.boolean(),remaining:timestamp.optional(),globallyPaused:z.boolean().optional(),
}).strict();
export const HostDeskFilesResponseSchema = z.object({
  read:z.literal('files'),root:z.enum(['home','work']),path:z.string().check(utf16Max(2048)).refine(path=>
    path===path.normalize('NFC') && !path.startsWith('/') && !/[\u0000-\u001f\\]/u.test(path) && !path.split('/').some(p=>p==='..'||p==='.')),
  rows:z.array(z.object({name:z.string().min(1).refine(name=>!/[\/\\\u0000]/u.test(name)&&name!=='.'&&name!=='..'),
    kind:z.enum(['file','folder','link']),size:timestamp,modifiedAt:timestamp}).strict()).max(200),truncated:z.boolean(),
}).strict();
export const HostDeskMemoryResponseSchema = z.object({
  read:z.literal('memory'),enabled:z.object({memory:z.boolean(),user:z.boolean()}).strict(),
  notes:z.array(z.string()),aboutYou:z.array(z.string()),modifiedAt:timestamp,truncated:z.boolean(),
}).strict();
export const HostDeskResponseSchema = z.discriminatedUnion('read',[
  HostDeskScheduleResponseSchema,HostDeskFilesResponseSchema,HostDeskMemoryResponseSchema,
]);
export type HostDeskScheduleResponse = z.infer<typeof HostDeskScheduleResponseSchema>;
export type HostDeskFilesResponse = z.infer<typeof HostDeskFilesResponseSchema>;
export type HostDeskMemoryResponse = z.infer<typeof HostDeskMemoryResponseSchema>;
export type HostDeskResponse = z.infer<typeof HostDeskResponseSchema>;
