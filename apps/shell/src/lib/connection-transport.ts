import {
  HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES,
  HOST_DESK_MAX_BYTES,
  HOST_ROUTINE_RESPONSE_MAX_BYTES,
} from '@atum/protocol';
import type {AgentControlTarget} from './host-agent-control.ts';
import type {DeskTarget} from './host-desk.ts';
import {createSecureContext} from 'node:tls';
import { readFileSync } from 'node:fs';
import { Agent as HttpsAgent, request as httpsRequest } from 'node:https';
import {
  BoundaryError,
  bridgeHeader,
  bridgeVersion,
  boundedBody,
  type AgentLearningTarget,
  type StopTarget,
} from './connection-device-flow.ts';
import type { RuntimeMintBinding } from './connection-mint.ts';

interface TransportConfig {
  bridgeUrl: URL;
  g14Url: URL;
  cert: Buffer;
  key: Buffer;
  ca: Buffer | undefined;
  shellCredential: string;
  agent: HttpsAgent;
}
class ConnectionTransportResponseTooLargeError extends BoundaryError {
  constructor() {
    super(503);
  }
}
// Share across instrumentation and route bundles like BoundaryError so instanceof holds.
const transportResponseTooLargeKey = Symbol.for('atum.shell.transport-response-too-large-error.v1');
const transportErrors = globalThis as unknown as {
  [key: symbol]: typeof ConnectionTransportResponseTooLargeError | undefined;
};
export const TransportResponseTooLargeError =
  transportErrors[transportResponseTooLargeKey] ??= ConnectionTransportResponseTooLargeError;
export type TransportResponseTooLargeError = InstanceType<typeof TransportResponseTooLargeError>;
/** Secret paths are injected by the existing deployment secret store. No key values in source,
 * command arguments, errors or logs. The dedicated client certificate identifies Shell to G14.
 * Trust in the server is exactly one of: a private CA file, or (ATUM_HOST_BRIDGE_TLS_ROOTS=system)
 * Node's built-in public roots, for an ingress that presents a public certificate (Cloudflare). */
export function connectionTransportConfig(env: Record<string,string|undefined> = process.env): TransportConfig {
  try {
    const url = (value: string | undefined) => {
      const result = new URL(value ?? '');
      if (result.protocol !== 'https:' || result.username || result.password || result.search || result.hash
        || result.pathname !== '/') throw new BoundaryError(503);
      return result;
    };
    const bridgeUrl = url(env.ATUM_HOST_BRIDGE_URL);
    const g14Url = url(env.ATUM_G14_URL);
    const cert = readFileSync(env.ATUM_SHELL_MTLS_CERT_FILE ?? '');
    const key = readFileSync(env.ATUM_SHELL_MTLS_KEY_FILE ?? '');
    const publicRoots = env.ATUM_HOST_BRIDGE_TLS_ROOTS === 'system';
    if (publicRoots === Boolean(env.ATUM_HOST_BRIDGE_CA_FILE)) throw new BoundaryError(503);
    const ca = publicRoots ? undefined : readFileSync(env.ATUM_HOST_BRIDGE_CA_FILE ?? '');
    if (!cert.length || !key.length || (ca && !ca.length)) throw new BoundaryError(503);
    createSecureContext({cert,key,...(ca ? {ca} : {})});
    const shellCredential = readFileSync(env.ATUM_SHELL_BRIDGE_CREDENTIAL_FILE ?? '', 'utf8').trim();
    if (!/^[A-Za-z0-9_-]{32,8192}$/.test(shellCredential)) throw new BoundaryError(503);
    const agent = new HttpsAgent({
      keepAlive: true,
      keepAliveMsecs: 30_000,
      timeout: 30_000,
      maxSockets: 32,
      maxFreeSockets: 8,
      cert,
      key,
      ...(ca ? { ca } : {}),
    });
    return {bridgeUrl,g14Url,cert,key,ca,shellCredential,agent};
  } catch { throw new BoundaryError(503); }
}
/** HTTPS refuses redirects and bounds replies. Node's TLS verifier checks the configured CA and
 * server hostname. Never forward the owner cookie, service-role key or runtime bearer to G14. */
function post(config: TransportConfig, url: URL, headers: Record<string,string>, body: unknown, timeoutMs=30_000, maxBytes=8192): Promise<Response> {
  return new Promise((resolve,reject)=>{
    const payload = JSON.stringify(body);
    let settled = false;
    let overflow = false;
    let responseReceived = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const finishResolve = (value: Response) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      resolve(value);
    };
    const finishReject = (error: unknown) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      reject(error);
    };
    const rejectTransportError = (err?: unknown) => {
      finishReject(
        overflow || err instanceof TransportResponseTooLargeError
          ? new TransportResponseTooLargeError()
          : new BoundaryError(503),
      );
    };

    const request = httpsRequest(url,{method:'POST',agent:config.agent,
      rejectUnauthorized:true,headers:{...headers,'content-type':'application/json','content-length':String(Buffer.byteLength(payload))}},response=>{
      responseReceived = true;
      response.on('error',rejectTransportError);
      response.on('close',()=>{
        if (!settled) rejectTransportError();
      });
      const statusCode = response.statusCode ?? 503;
      if (statusCode < 200 || statusCode > 599 || (statusCode >= 300 && statusCode < 400)) {
        finishReject(new BoundaryError(503));
        response.destroy();
        request.destroy();
        return;
      }
      const chunks: Buffer[] = [];
      let length = 0;
      response.on('data',(chunk: Buffer)=>{
        if (settled || overflow) return;
        length += chunk.length;
        if (length > maxBytes) {
          overflow = true;
          finishReject(new TransportResponseTooLargeError());
          response.destroy();
          request.destroy();
          return;
        }
        chunks.push(chunk);
      });
      response.on('end',()=>{
        if (settled || overflow) {
          if (overflow) finishReject(new TransportResponseTooLargeError());
          return;
        }
        try {
          const resultHeaders = new Headers();
          for (const [name,value] of Object.entries(response.headers)) {
            if (typeof value === 'string') resultHeaders.set(name,value);
          }
          const responseBody = statusCode === 204 || statusCode === 205
            ? null
            : Buffer.concat(chunks).toString('utf8');
          finishResolve(new Response(responseBody,{status:statusCode,headers:resultHeaders}));
        } catch {
          finishReject(new BoundaryError(503));
        }
      });
    });
    // An absolute deadline includes TLS, headers and a stalled response body.
    timer = setTimeout(()=>{
      finishReject(new BoundaryError(503));
      request.destroy();
    },Math.min(30_000,Math.max(1,timeoutMs)));
    request.on('upgrade',(_res,socket)=>{
      finishReject(new BoundaryError(503));
      socket.destroy();
      request.destroy();
    });
    request.on('close',()=>{
      if (!settled && !responseReceived) rejectTransportError();
    });
    request.on('error',rejectTransportError);
    request.end(payload);
  });
}
export async function readBridgeBinding(response: Response): Promise<RuntimeMintBinding> {
  if (response.headers.get('X-Atum-Contract-Version') !== bridgeVersion) throw new BoundaryError(503);
  let envelope;
  try { envelope = JSON.parse(await boundedBody(response)); } catch { throw new BoundaryError(503); }
  if (!envelope || envelope.contract_version !== bridgeVersion) throw new BoundaryError(503);
  // Preserve W3's positive authority refusal. Unknown/broken responses remain
  // unavailable, not revocation. Scheduled reads must not hide a revoked bearer.
  if ([401,403].includes(response.status) && envelope.error?.kind === 'refused'
    && envelope.error.retryable === false && ['host_denied','binding_denied','credential_denied',
      'runtime_stale','runtime_ineligible','matrix_denied'].includes(envelope.error.code)) throw new BoundaryError(403);
  if (!response.ok) throw new BoundaryError(503);
  const row = envelope.data;
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  if (!row || !['owner','agent','computer','incarnation'].every(field=>typeof row[field] === 'string' && uuid.test(row[field]))
    || !Number.isSafeInteger(row.generation) || row.generation < 0 || row.audience !== 'owner'
    || row.runtime !== 'hermes' || !['active','moving'].includes(row.state) || !['running','draining'].includes(row.desired)) {
    throw new BoundaryError(503);
  }
  return {owner:row.owner,agent:row.agent,computer:row.computer,incarnation:row.incarnation,
    generation:row.generation,audience:row.audience,desired:row.desired,runtime:row.runtime,state:row.state};
}
export function configuredConnectionTransports(config: TransportConfig) {
  const control = async (action: string, body: unknown, timeoutMs=30_000) => {
    const response = await post(config,new URL(action==='resume'?'/v1/supervisor/resume':`/v1/shell/${action}`,config.bridgeUrl),{
      'X-Atum-Contract-Version':bridgeVersion,authorization:`Bearer ${config.shellCredential}`,
    },body,timeoutMs);
    if (!response.ok || response.headers.get('X-Atum-Contract-Version') !== bridgeVersion) throw new BoundaryError(503);
    const envelope = JSON.parse(await boundedBody(response));
    if (envelope.contract_version !== bridgeVersion || !envelope.data) throw new BoundaryError(503);
    return envelope.data;
  };
  return {
    agent: config.agent,
    destroy() {
      config.agent.destroy();
    },
    control,
    async checkRuntime(credential: string) {
      if (!/^[A-Za-z0-9_-]{1,8192}$/.test(credential)) throw new BoundaryError(401);
      return readBridgeBinding(await post(config,new URL('/v1/runtime/credential/check',config.bridgeUrl),{
        'X-Atum-Contract-Version':bridgeVersion,
        'X-Atum-Host-Profile':'atum.payment-authority/1',
        authorization:`Bearer ${credential}`,
      },{}));
    },
    agentControl(target: AgentControlTarget) {
      const {owner,agent,action,requestId}=target;
      return post(config,new URL('/v1/shell/agent-control',config.g14Url),{[bridgeHeader]:bridgeVersion},
        {owner,agent,action,...('job' in target?{job:target.job}:{}),
          ...(target.action==='routine_editor'?{command:target.command}:{}),requestId},
        10_000,target.action==='routine_editor'?HOST_ROUTINE_RESPONSE_MAX_BYTES:HOST_DESK_MAX_BYTES);
    },
    agentLearning(target: AgentLearningTarget, options?: { timeoutMs?: number }) {
      const { owner, agent, tool, requestId } = target;
      return post(
        config,
        new URL('/v1/shell/agent-learning', config.g14Url),
        { [bridgeHeader]: bridgeVersion },
        { owner, agent, tool, arguments: target.arguments, requestId },
        options?.timeoutMs ?? 25_000,
        HOST_AGENT_LEARNING_RESPONSE_MAX_BYTES,
      );
    },
    desk(target: DeskTarget) {
      const {owner,agent,read,requestId}=target;
      return post(config,new URL('/v1/shell/desk',config.g14Url),{[bridgeHeader]:bridgeVersion},
        {owner,agent,read,...(target.read==='files' && target.path!==undefined?{path:target.path}:{}),...(target.read==='schedule' && target.summary?{summary:true}:{}),requestId},10_000,HOST_DESK_MAX_BYTES);
    },
    stop(target: StopTarget) {
      const {owner,agent,requestId} = target;
      const source = 'source' in target ? {source:target.source}
        : {room_id:target.room_id,source_event_id:target.source_event_id};
      return post(config,new URL('/v1/shell/stop',config.g14Url),{[bridgeHeader]:bridgeVersion},{owner,agent,requestId,...source});
    },
  };
}
