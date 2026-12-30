import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';

export async function runContendedOrder({db,sql,value,q,room,sam,pass}) {
 const holder=spawn('psql',[db,'-XqAt','-v','ON_ERROR_STOP=1']);
 let output='',errors='';holder.stderr.on('data',x=>errors+=x);
 const ready=new Promise((resolve,reject)=>{
  holder.stdout.on('data',x=>{output+=x;if(output.includes('ROOM_HELD'))resolve();});
  holder.on('error',reject);holder.on('close',()=>reject(new Error(errors||'holder closed before readiness')));
 });
 const done=new Promise((resolve,reject)=>holder.on('close',code=>code?reject(new Error(errors)):resolve()));
 const send=(text)=>`select atum.desktop_send_message(${q(sam)},${q(room)},${q(randomUUID())},${q(text)},'en',null,'{}',repeat('a',64));`;
 holder.stdin.write(`begin; ${send('Contended first append')} select 'ROOM_HELD';\n`);
 let follower,followDone;
 try {
  await ready;
  // A direct row-trigger caller fails quickly instead of waiting row -> room.
  assert.throws(()=>sql(`set statement_timeout='1s'; insert into atum.messages(conversation_id,sender_type,sender_id,content) values(${q(room)},'user',${q(sam)},'Must fail fast')`),/temporarily_unavailable/);
  const application='shared-order-'+randomUUID();
  follower=spawn('psql',[db,'-XqAt','-v','ON_ERROR_STOP=1']);
  let followOutput='',followErrors='';follower.stdout.on('data',x=>followOutput+=x);follower.stderr.on('data',x=>followErrors+=x);
  followDone=new Promise((resolve,reject)=>follower.on('close',code=>code?reject(new Error(followErrors)):resolve()));
  follower.stdin.end(`set application_name=${q(application)}; ${send('Contended second append')}`);
  let waiting=false;
  for(let i=0;i<50&&!waiting;i++) {
   waiting=sql(`select exists(select 1 from pg_stat_activity where application_name=${q(application)} and wait_event='advisory')`)==='t';
   if(!waiting)await new Promise(resolve=>setTimeout(resolve,20));
  }
  assert.ok(waiting,'the second writer must actually contend on the room lock');
  assert.equal(sql(`select count(*) from atum.messages where conversation_id=${q(room)} and content='Contended second append'`),'0');
  holder.stdin.end('commit;');await done;await followDone;
  const first=JSON.parse(output.split('\n').find(line=>line.startsWith('{'))).message.id;
  const second=JSON.parse(followOutput.trim()).message.id;
  assert.deepEqual(value(`select jsonb_agg(id order by shared_order) from atum.messages where id in (${q(first)},${q(second)})`),[first,second]);
  pass('contended-writers-serialize-and-row-trigger-fails-fast');
 } finally {
  if(holder.exitCode===null)holder.kill();
  if(follower?.exitCode===null)follower.kill();
 }
}

export function runClaimWindow({sql,value,q,enqueue,claim,pass}) {
 const delayed=[];
 for(let i=0;i<65;i++) {
  const job=enqueue();delayed.push(job.id);
  sql(`update atum.addressed_turn_jobs set attempts=1,next_attempt_at=clock_timestamp()+interval '1 day' where id=${q(job.id)}`);
 }
 const immediate=enqueue();
 sql(`update atum.addressed_turn_jobs set next_attempt_at=clock_timestamp()+interval '2 days' where id=${q(immediate.id)}`);
 const claimed=value(claim());assert.equal(claimed.length,1);assert.equal(claimed[0].id,immediate.id);
 sql(`select atum.fail_addressed_turn_job(${q(immediate.id)},${q(claimed[0].lease_token)},'fixture_window_complete',false)`);
 sql(`update atum.addressed_turn_jobs set status='dead_lettered',last_error_code='fixture_delayed_complete',updated_at=now() where id in (${delayed.map(q).join(',')})`);
 pass('first-attempt-remains-eligible-beyond-64-delayed-retries');
}
