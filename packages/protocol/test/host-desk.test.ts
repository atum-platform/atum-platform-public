import {expect,it} from 'vitest';
import {HostDeskRequestSchema,HostDeskResponseSchema} from '../src/host-desk';
const agent='22222222-2222-4222-8222-222222222222';
it('admits the three exact read requests and root-qualified paths',()=>{
 for(const read of ['memory','schedule','files']) expect(HostDeskRequestSchema.safeParse({agent,read}).success).toBe(true);
 expect(HostDeskRequestSchema.safeParse({agent,read:'files',path:'work/reports'}).success).toBe(true);
 for(const extra of [{owner:agent},{computer:agent},{generation:3}]) expect(HostDeskRequestSchema.safeParse({agent,read:'memory',...extra}).success).toBe(false);
});
it('refuses traversal, absolute, control and non-normalized paths',()=>{
 for(const path of ['../x','home/../x','/work','work/a\0','work/a\\b','work/e\u0301','home//a']) expect(HostDeskRequestSchema.safeParse({agent,read:'files',path}).success).toBe(false);
});
it('closed schedule fields exclude every instruction and provider field',()=>{
 const job={id:'x',name:'Brief',kind:'cron',display:'Every day',timezone:'UTC',state:'scheduled',nextRunAt:null,lastRunAt:null,lastStatus:null,expr:'0 8 * * *',minutes:null,runAt:null};
 const wrap=(row:unknown)=>({read:'schedule',observedAt:0,jobs:[row],truncated:false});
 expect(HostDeskResponseSchema.safeParse(wrap(job)).success).toBe(true);
 for(const field of ['prompt','script','workdir','deliver','origin','skills','model','provider','base_url','context_from','monitor_url','interpreter']) expect(HostDeskResponseSchema.safeParse(wrap({...job,[field]:'secret'})).success).toBe(false);
 expect(HostDeskResponseSchema.safeParse({...wrap(job),jobs:Array(33).fill(job)}).success).toBe(false);
});
it('carries the optional native pause reason on a schedule row and nothing wider',()=>{
 const job={id:'x',name:'Brief',kind:'cron',display:'Every day',timezone:'UTC',state:'paused',nextRunAt:null,lastRunAt:null,lastStatus:null,expr:'0 8 * * *',minutes:null,runAt:null};
 const wrap=(row:unknown)=>({read:'schedule',observedAt:0,jobs:[row],truncated:false});
 for(const pausedReason of ['owner_pause','owner_routine_off','Created paused; awaiting operator approval.',null,undefined])
  expect(HostDeskResponseSchema.safeParse(wrap({...job,pausedReason})).success).toBe(true);
 expect(HostDeskResponseSchema.safeParse(wrap(job)).success).toBe(true); // older G14 without the field
 for(const pausedReason of ['',7,['owner_pause'],{reason:'owner_pause'},'x'.repeat(161),'owner_pause\nprompt'])
  expect(HostDeskResponseSchema.safeParse(wrap({...job,pausedReason})).success).toBe(false);
 // The reason never becomes a channel for instructions beside it.
 expect(HostDeskResponseSchema.safeParse(wrap({...job,pausedReason:'owner_pause',script:'rm -rf'})).success).toBe(false);
});
it('accepts listing links without contents and caps 200 rows',()=>{
 const row={name:'link',kind:'link',size:0,modifiedAt:0};
 const wrap=(rows:unknown[])=>({read:'files',root:'work',path:'',rows,truncated:false});
 expect(HostDeskResponseSchema.safeParse(wrap([row])).success).toBe(true);
 expect(HostDeskResponseSchema.safeParse(wrap([{...row,content:'secret'}])).success).toBe(false);
 expect(HostDeskResponseSchema.safeParse(wrap(Array(201).fill(row))).success).toBe(false);
});
