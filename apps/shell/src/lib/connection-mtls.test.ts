import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync,readFileSync,writeFileSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {execFileSync} from 'node:child_process';
import {createServer} from 'node:https';
import {once} from 'node:events';
import type {TLSSocket} from 'node:tls';
import { HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES } from '@atum/protocol';
import {
  connectionTransportConfig,
  configuredConnectionTransports,
  TransportResponseTooLargeError,
} from './connection-transport.ts';
import {BoundaryError,bridgeHeader,bridgeVersion} from './connection-device-flow.ts';
test('real local mTLS sends Shell identity to fake W3 and G14, with exact contract',async()=>{
 const dir=mkdtempSync(join(tmpdir(),'w8-mtls-'));
 const cert=join(dir,'cert.pem'),key=join(dir,'key.pem'),credential=join(dir,'credential');
 let server:ReturnType<typeof createServer>|undefined;
 try {
  execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-days','1','-subj','/CN=localhost','-addext','subjectAltName=DNS:localhost'],{stdio:'ignore'});
  writeFileSync(credential,'synthetic_shell_credential_1234567890',{mode:0o600});
  const seen:string[]=[];
  const closedSockets=new Map<string,Promise<void>>();
  const recordSocketClose=(key:string,socket:{readonly destroyed:boolean;once(event:'close',listener:()=>void):unknown})=>{
   closedSockets.set(key,new Promise<void>(resolve=>{
    if(socket.destroyed)resolve();
    else socket.once('close',()=>resolve());
   }));
  };
  server=createServer({cert:readFileSync(cert),key:readFileSync(key),ca:readFileSync(cert),requestCert:true,rejectUnauthorized:true},async(req,res)=>{
   const chunks:Buffer[]=[];for await(const chunk of req)chunks.push(Buffer.from(chunk));
   const body=JSON.parse(Buffer.concat(chunks).toString());
   seen.push(req.url!);
   assert.equal(req.headers.cookie,undefined);
   assert.equal((req.socket as TLSSocket).authorized,true);
   res.setHeader('X-Atum-Contract-Version',bridgeVersion);res.setHeader(bridgeHeader,bridgeVersion);
   if(req.url==='/v1/shell/stop'){
    assert.deepEqual(body,{owner:'synthetic',agent:'synthetic',requestId:'request',room_id:'!room:test',source_event_id:'$event'});
    assert.equal(req.headers.authorization,undefined);
    res.end(JSON.stringify({ok:true,requestId:body.requestId,cancelled:true,interrupted:true}));
   }else if(req.url==='/v1/shell/agent-control'){
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers[bridgeHeader.toLowerCase()],bridgeVersion);
    assert.deepEqual(body,{owner:'synthetic',agent:'synthetic',action:'routine_off',job:'j',requestId:'request'});
    res.end(JSON.stringify({action:'routine_off',changed:1}));
   }else if(req.url==='/v1/shell/agent-learning'){
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers[bridgeHeader.toLowerCase()],bridgeVersion);
    if(body.requestId==='redirect'){
     res.statusCode=302;
     res.setHeader('location','https://elsewhere.test/');
     res.end();
     return;
    }
    if(body.requestId==='redirect-stalled'){
     recordSocketClose('redirect-stalled',req.socket);
     res.writeHead(302,{location:'https://elsewhere.test/'});
     res.flushHeaders();
     return;
    }
    if(body.requestId==='upgrade-101'){
     recordSocketClose('upgrade-101',req.socket);
     req.socket.write('HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n');
     return;
    }
    if(body.requestId==='no-content'){res.statusCode=204;res.end();return;}
    if(body.requestId==='reset-content'){res.statusCode=205;res.end();return;}
    if(body.requestId==='timeout'){return;}
    if(body.requestId==='exact-max'){
     const prefix='{"tool":"memory","isError":false,"text":"';
     const suffix='"}';
     res.setHeader('content-type','application/json');
     res.end(prefix+'x'.repeat(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES-prefix.length-suffix.length)+suffix);
     return;
    }
    if(body.requestId==='oversize'){
     res.setHeader('content-type','application/json');
     res.end('x'.repeat(HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES+1));
     return;
    }
    assert.deepEqual(body,{owner:'synthetic',agent:'synthetic',tool:'memory',arguments:{action:'recall',target:'memory'},requestId:'request'});
    res.setHeader('content-type','application/json');
    res.end(JSON.stringify({tool:'memory',isError:false,text:'{"entries":"ok"}'}));
   }else if(req.url==='/v1/shell/desk'){
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers[bridgeHeader.toLowerCase()],bridgeVersion);
    if(body.requestId==='oversize'){res.end('x'.repeat(65537));return;}
    if(body.requestId==='timeout'){return;}
    if(body.requestId==='large'){res.end(JSON.stringify({read:'memory',enabled:{memory:true,user:true},notes:['x'.repeat(10000)],aboutYou:[],modifiedAt:0,truncated:false}));return;}
    assert.deepEqual(body,{owner:'synthetic',agent:'synthetic',read:'files',path:'work/reports',requestId:'request'});
    res.end(JSON.stringify({read:'files',root:'work',path:'reports',rows:[],truncated:false}));
   }else{
    assert.equal(req.headers.authorization,'Bearer synthetic_shell_credential_1234567890');
    res.end(JSON.stringify({contract_version:bridgeVersion,data:{requestId:body.requestId,drained:true}}));
   }
  });
  server.listen(0,'localhost');await once(server,'listening');
  const address=server.address() as {port:number};const url=`https://localhost:${address.port}`;
  const transport=configuredConnectionTransports(connectionTransportConfig({ATUM_HOST_BRIDGE_URL:url,ATUM_G14_URL:url,ATUM_SHELL_MTLS_CERT_FILE:cert,ATUM_SHELL_MTLS_KEY_FILE:key,ATUM_HOST_BRIDGE_CA_FILE:cert,ATUM_SHELL_BRIDGE_CREDENTIAL_FILE:credential}));
  try {
  assert.equal((await transport.control('drain',{owner:'synthetic',requestId:'request'})).drained,true);
  assert.equal((await transport.stop({owner:'synthetic',agent:'synthetic',requestId:'request',room_id:'!room:test',source_event_id:'$event'})).status,200);
  assert.equal((await transport.desk({owner:'synthetic',agent:'synthetic',read:'files',path:'work/reports',requestId:'request',computer:'synthetic',incarnation:'synthetic',generation:1})).status,200);
  const target={owner:'synthetic',agent:'synthetic',read:'memory' as const,computer:'synthetic',incarnation:'synthetic',generation:1};
  assert.ok((await (await transport.desk({...target,requestId:'large'})).text()).length>8192);
  await assert.rejects(transport.desk({...target,requestId:'oversize'}),{status:503});
  await assert.rejects(transport.desk({...target,requestId:'timeout'}),{status:503});
  assert.equal((await transport.agentControl({owner:'synthetic',agent:'synthetic',action:'routine_off',job:'j',requestId:'request',computer:'synthetic',incarnation:'synthetic',generation:1})).status,200);
  const learningTarget={owner:'synthetic',agent:'synthetic',tool:'memory' as const,arguments:{action:'recall',target:'memory'},computer:'synthetic',incarnation:'synthetic',generation:1};
  const learningOk=await transport.agentLearning({...learningTarget,requestId:'request'});
  assert.equal(learningOk.status,200);
  assert.deepEqual(await learningOk.json(),{tool:'memory',isError:false,text:'{"entries":"ok"}'});
  const learningExact=await transport.agentLearning({...learningTarget,requestId:'exact-max'});
  assert.equal(learningExact.status,200);
  assert.equal(Buffer.byteLength(await learningExact.text()),HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES);
  const learningNoContent=await transport.agentLearning({...learningTarget,requestId:'no-content'});
  assert.equal(learningNoContent.status,204);
  assert.equal(await learningNoContent.text(),'');
  const learningResetContent=await transport.agentLearning({...learningTarget,requestId:'reset-content'});
  assert.equal(learningResetContent.status,205);
  assert.equal(await learningResetContent.text(),'');
  await assert.rejects(
   transport.agentLearning({...learningTarget,requestId:'oversize'}),
   (err:unknown)=>err instanceof TransportResponseTooLargeError && err instanceof BoundaryError && err.status===503,
  );
  await assert.rejects(transport.agentLearning({...learningTarget,requestId:'redirect'}),{status:503});
  const expectPromptSocketClose=async(key:string)=>{
   const socketClosed=closedSockets.get(key);
   assert.ok(socketClosed,`missing socket close tracker for ${key}`);
   let deadlineTimer:ReturnType<typeof setTimeout>|undefined;
   try{
    await Promise.race([
     socketClosed,
     new Promise<never>((_,reject)=>{deadlineTimer=setTimeout(()=>reject(new Error(`${key} socket stayed open`)),500);}),
    ]);
   }finally{if(deadlineTimer)clearTimeout(deadlineTimer);}
  };
  const expectPromptReject=async(requestId:string)=>{
   const startedAt=Date.now();
   await assert.rejects(
    transport.agentLearning({...learningTarget,requestId},{timeoutMs:200}),
    (err:unknown)=>err instanceof BoundaryError && !(err instanceof TransportResponseTooLargeError) && err.status===503,
   );
   assert.ok(Date.now()-startedAt<180,`${requestId} waited until or past deadline`);
   await expectPromptSocketClose(requestId);
  };
  await expectPromptReject('upgrade-101');
  await expectPromptReject('redirect-stalled');
  await assert.rejects(transport.agentLearning({...learningTarget,requestId:'timeout'},{timeoutMs:200}),{status:503});
  assert.deepEqual(seen,['/v1/shell/drain','/v1/shell/stop',...Array(4).fill('/v1/shell/desk'),'/v1/shell/agent-control',...Array(9).fill('/v1/shell/agent-learning')]);
  } finally { transport.destroy(); }
 }finally{if(server)await new Promise<void>(resolve=>server!.close(()=>resolve()));rmSync(dir,{recursive:true,force:true});}
});
