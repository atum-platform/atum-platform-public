import type {
  AgentLearningToolName,
  HostAgentControlRequest,
  HostAgentLearningHostRequest,
  HostDeskRequest,
} from '@atum/protocol';
import type {AgentControlTarget} from './host-agent-control.ts';
import type {DeskTarget} from './host-desk.ts';
import { createHash, randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { accountOAuthDevice } from './account-oauth-device.ts';
import { accountOAuthHttp } from './account-oauth-http.ts';
import type { ComputerAuthority, OAuthDependencies, BorrowedToken } from './account-oauth.ts';
import { HttpBodyTooLargeError, readBoundedText } from './http-body.ts';

export const bridgeHeader = 'X-Atum-Host-Bridge-Contract';
export const bridgeVersion = 'atum.s2.host-bridge/1.0.0';
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
class ConnectionBoundaryError extends Error {
  readonly status: number;
  constructor(status: number) { super('connection_boundary'); this.status = status; }
}
// Instrumentation registers closures consumed by separately bundled routes.
// Share the constructor too: otherwise their instanceof checks turn a 401
// thrown by the registered verifier into the generic 503 envelope.
const boundaryErrorKey = Symbol.for('atum.shell.connection-boundary-error.v1');
const boundaryErrors = globalThis as unknown as {[key:symbol]: typeof ConnectionBoundaryError | undefined};
export const BoundaryError = boundaryErrors[boundaryErrorKey] ??= ConnectionBoundaryError;
export interface SupervisorAuthority extends ComputerAuthority {
  agent: string;
  computer: string;
  incarnation: string;
}
interface ScheduleStopSource {
  kind: 'schedule';
  job: string;
  execution: string;
}
export interface StopInput {
  agent: string;
  requestId: string;
  operationId?: string;
  source?: { room: string; event: string } | ScheduleStopSource;
}
interface StopBinding {
  owner: string;
  agent: string;
  requestId: string;
}
export type StopTarget = StopBinding & ({room_id: string; source_event_id: string} | {source: ScheduleStopSource});
export type AgentLearningTarget = HostAgentLearningHostRequest & {
  computer: string;
  incarnation: string;
  generation: number;
};
interface ScheduleStopReceipt {
  ok: boolean;
  requestId: string;
  state: 'interrupted' | 'finished' | 'pending' | 'unknown' | 'unavailable';
  cancelled: boolean;
  interrupted: boolean;
}
/** Durable trusted custody, shared across Shell instances. Claim before calling work. A crash or
 * ambiguous completion must stay unavailable, never repeat a provider exchange or account mutation.
 * Results containing a device ticket must be sealed at rest and expire with the ticket (15 min).
 * BoundaryError(429) releases the claim because no exchange/mutation was attempted.
 * retain=false releases a completed pending poll. retryFailed is ONLY for G14's idempotent Stop.
 * The adapter must serialize the owner account lifecycle with mint and provider refresh, so a new
 * connection cannot be installed while old-login processes are draining.
 */
export interface ConnectionReceipts {
  execute(key: string, fingerprint: string, work: () => Promise<unknown>, options?: {
    retain?: (value: unknown) => boolean;
    retryFailed?: boolean;
  }): Promise<unknown>;
}
export interface ConnectionServices {
  videoGenerationConsent?: (request: Request) => Promise<Response>;
  trainingConfirmation?: (request: Request) => Promise<Response>;
  resolveAgentControl?(owner:string,input:HostAgentControlRequest,requestId:string):Promise<AgentControlTarget>;
  agentControl?(target:AgentControlTarget):Promise<Response>;
  resolvePrimaryAgentLearning?(
    owner: string,
    input: { tool: AgentLearningToolName; arguments: Record<string, unknown> },
    requestId: string,
  ): Promise<AgentLearningTarget | null>;
  agentLearning?(target: AgentLearningTarget): Promise<Response>;
  resolveDesk?(owner:string,input:HostDeskRequest,requestId:string):Promise<DeskTarget>;
  desk?(target:DeskTarget):Promise<Response>;
  admitDesk?(owner:string,input:HostDeskRequest):Promise<boolean>;
  /** Control budget in the shared rate-limit store, keyed away from any desk read. */
  admitAgentControl?(owner:string,input:HostAgentControlRequest):Promise<boolean>;
  authorizeOwner(owner: string): Promise<boolean>;
  oauth: OAuthDependencies;
  borrowOpenRouterFree?: (owner: string, agent: string) => Promise<{state: string} | {api_key: string}>;
  borrowOpenCode?: (owner:string) => Promise<{state:string} | {api_key:string; revision:number}>;
  carry?: { status(owner: string): Promise<unknown>; import(owner: string, tokens: unknown): Promise<unknown>;
    /** The platform side of the ChatGPT un-carry: fence, persist the Atum selection, revoke the cloud copy (atum.chatgpt_uncarry). */
    uncarry?(owner: string, input: Record<string, unknown>): Promise<unknown> };
  receipts: ConnectionReceipts;
  /** MAS owner bearer admitted by the native Stop and Desk routes. */
  authenticateOwnerBearer?: (request: Request) => Promise<string>;
  authenticateOwner?: (request: Request) => Promise<string>;
  /** Verifies supervisor credential AND runtime credential through W3. Client JSON is never authority. */
  authenticateSupervisor(request: Request): Promise<SupervisorAuthority>;
  authorizeRuntime(authority: SupervisorAuthority): Promise<boolean>;
  /** Persist the returned interval per owner/ticket. Atomically admit at most one poll per interval. */
  deviceInterval(owner: string, ticketHash: string, registerInterval?: number): Promise<boolean>;
  devicePost: Parameters<typeof accountOAuthDevice>[0]['post'];
  /** Stops every old-login process across enrolled computers, confirms exit before returning true. */
  drainAccount(owner: string, requestId?: string): Promise<boolean>;
  resumeAccount(owner: string, requestId: string): Promise<boolean>;
  status(owner: string): Promise<{state: string; connection_id?: string; revision?: number}>;
  /** Verify the owned runtime and Matrix source. The host verifies native schedule admissions. */
  resolveStop(owner: string, input: StopInput): Promise<StopTarget>;
  /** Dedicated Shell mTLS client to G14 /v1/shell/stop, with contract header. No process bearer. */
  stop(target: StopTarget): Promise<Response>;
  /** Durable consume-once key bound to computer, incarnation, agent and generation. */
  claimMint(authority: SupervisorAuthority, requestId: string): Promise<boolean>;
  /** Supervisor's existing one-shot write-borrowed-token.py stdin adapter. Never gets refresh tokens. */
  writeTokenOnce?(authority: SupervisorAuthority, requestId: string, token: BorrowedToken): Promise<void>;
}
// Instrumentation and route bundles may load separate module instances.
const registrationKey = Symbol.for('atum.shell.connection-services.v1');
const registrations = globalThis as unknown as {[key: symbol]: ConnectionServices | undefined};
const ownerBearerKey = Symbol.for('atum.shell.owner-bearer.v1');
const ownerBearers = globalThis as unknown as {[key: symbol]: ConnectionServices['authenticateOwnerBearer']};
/** MAS admission is independent of host transports and provider credential custody. */
export function registerOwnerBearer(authenticate: NonNullable<ConnectionServices['authenticateOwnerBearer']>): void {
  ownerBearers[ownerBearerKey] = authenticate;
}
export function ownerBearerRegistered(): boolean {
  return !!(registrations[registrationKey]?.authenticateOwnerBearer ?? ownerBearers[ownerBearerKey]);
}
export function ownerAuthentication(): Pick<ConnectionServices, 'authenticateOwner' | 'authenticateOwnerBearer'> {
  return {...registrations[registrationKey], authenticateOwnerBearer: registrations[registrationKey]?.authenticateOwnerBearer ?? ownerBearers[ownerBearerKey] ?? (async () => {throw new BoundaryError(503);})};
}
/** Called by the trusted Shell composition root. Absence fails closed without provider I/O. */
export function registerConnectionServices(services: ConnectionServices): void { registrations[registrationKey] = services; }
export function connectionServices(): ConnectionServices {
  const registered = registrations[registrationKey];
  if (!registered) throw new BoundaryError(503);
  return registered;
}
export function reply(body: unknown, status = 200): Response {
  return Response.json(body, {status, headers:{'cache-control':'no-store',
    'x-content-type-options':'nosniff','referrer-policy':'no-referrer',[bridgeHeader]:bridgeVersion}});
}
export function failure(error: unknown, requestId?: string): Response {
  const status = error instanceof BoundaryError ? error.status : 503;
  return reply({state:status === 503 ? 'unavailable' : 'refused', ...(requestId ? {requestId} : {})},status);
}
export function checkRequest(request: Request, method = 'POST'): void {
  if (request.method !== method || new URL(request.url).search) throw new BoundaryError(400);
  if (request.headers.get(bridgeHeader) !== bridgeVersion) throw new BoundaryError(409);
}
export function requestKey(request: Request): string {
  const key = request.headers.get('idempotency-key');
  if (!key || !uuid.test(key)) throw new BoundaryError(400);
  return key;
}
export async function boundedBody(request: Request | Response, maxBytes = 8192): Promise<string> {
  try {
    return await readBoundedText(request, maxBytes);
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new BoundaryError(400);
    throw error;
  }
}
export async function objectBody(request: Request, maxBytes?: number): Promise<Record<string, unknown>> {
  try {
    const value: unknown = JSON.parse(await boundedBody(request,maxBytes));
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new BoundaryError(400);
    return value as Record<string, unknown>;
  } catch (error) {
    if (error instanceof BoundaryError) throw error;
    throw new BoundaryError(400);
  }
}
export function fingerprint(value: unknown): string {
  return createHash('sha256').update(JSON.stringify(value)).digest('hex');
}
export async function ownerSession(request: Request, services: Pick<ConnectionServices, 'authenticateOwner' | 'authenticateOwnerBearer'>,
  options: {ownerBearer?: boolean} = {}): Promise<string> {
  if (request.headers.has('authorization')) {
    if (!options.ownerBearer || !services.authenticateOwnerBearer) throw new BoundaryError(401);
    const owner = await services.authenticateOwnerBearer(request);
    if (!owner) throw new BoundaryError(401);
    return owner;
  }
  if (services.authenticateOwner) return services.authenticateOwner(request);
  // Reuse Shell's existing cookie verifier and same-origin CSRF policy.
  const {createClient} = await import('./supabase/server');
  const {hasSameOrigin} = await import('./security/csrf');
  const client = await createClient();
  if (!client) throw new BoundaryError(503);
  const {data:{user},error} = await client.auth.getUser();
  if (error || !user) throw new BoundaryError(401);
  if (request.method !== 'GET' && !hasSameOrigin(request)) throw new BoundaryError(403);
  return user.id;
}
function exact(value: Record<string,unknown>, keys: string[]): void {
  if (Object.keys(value).some(key => !keys.includes(key))) throw new BoundaryError(400);
}
function nonempty(value: unknown): value is string { return typeof value === 'string' && value.length > 0 && value.length <= 2048; }

/** Exact native IDs follow the host decoder. The cron admission key reserves ":" in execution IDs. */
function nativeStopId(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 && value.length <= 512;
}

async function stopReceiptBody(response: Response): Promise<Record<string, unknown>> {
  if (response.headers.get(bridgeHeader) !== bridgeVersion) throw new BoundaryError(503);
  try {
    const body: unknown = JSON.parse(await boundedBody(response));
    if (body && typeof body === 'object' && !Array.isArray(body)) return body as Record<string, unknown>;
  } catch { /* An invalid upstream receipt is unavailable. */ }
  throw new BoundaryError(503);
}

/** Additive owner-turn outcome beside the installed clients' `cancelled`/`interrupted` booleans.
 * An older host omits it; a state that contradicts `interrupted` is an invalid upstream receipt. */
function ownerTurnStopState(receipt: Record<string, unknown>): 'stopped' | 'nothing_running' | 'stop_requested' {
  const {state,interrupted} = receipt;
  if (state === undefined) return interrupted ? 'stopped' : 'stop_requested';
  if (interrupted && (state === 'stopped' || state === 'nothing_running')) return state;
  if (!interrupted && state === 'stop_requested') return state;
  throw new BoundaryError(503);
}

function unavailableStop(requestId: string): ScheduleStopReceipt {
  return {ok:false,requestId,state:'unavailable',cancelled:false,interrupted:false};
}

async function scheduleStopReceipt(response: Response, requestId: string): Promise<ScheduleStopReceipt> {
  const receipt = await stopReceiptBody(response);
  if (receipt.requestId !== requestId) throw new BoundaryError(503);
  if (response.status === 403 && (receipt.error === 'stop_source_refused' || receipt.error === 'stop_request_conflict')) {
    throw new BoundaryError(403);
  }
  const {state} = receipt;
  const interrupted = state === 'interrupted';
  if (response.status === 200 && receipt.ok === true && receipt.cancelled === interrupted && receipt.interrupted === interrupted
    && (state === 'interrupted' || state === 'finished' || state === 'pending' || state === 'unknown')) {
    return {ok:true,requestId,state,cancelled:interrupted,interrupted};
  }
  return unavailableStop(requestId);
}

async function deviceRequest<T>(work: () => Promise<T>): Promise<T> {
  try { return await work(); }
  catch (error) {
    if (error instanceof Error && error.message === 'retry_later') throw new BoundaryError(429);
    throw error;
  }
}

export async function accountChange<T>(services:ConnectionServices,owner:string,work:()=>Promise<T>):Promise<T> {
  const requestId=randomUUID();
  try {
    if (!await services.drainAccount(owner,requestId)) throw new BoundaryError(503);
    return await work();
  } finally {
    if (!await services.resumeAccount(owner,requestId)) throw new BoundaryError(503);
  }
}

export function createConnectionRoutes(services: ConnectionServices) {
  const device = accountOAuthDevice({custody:services.oauth.custody,post:services.devicePost,
    ...(services.oauth.now ? {now:services.oauth.now} : {}),connect:async(owner,tokens)=>{
      // Device completion requires confirmed old-login drain before custody replacement.
      return accountChange(services,owner,async()=>{
      // Register the G13 HTTP seam, including its immediate sealing and strict import limit.
      const response = await accountOAuthHttp({...services.oauth,
        authenticateOwner:async()=>owner,authenticateComputer:services.authenticateSupervisor})(
          new Request('https://shell.internal/connect',{method:'POST',body:JSON.stringify(tokens)}),'connect');
      if (!response.ok) throw new BoundaryError(503);
      return (await response.json()).connection_id;
      });
    }});
  async function ownerRequest(request: Request, ownerBearer = false) {
    const owner = await ownerSession(request,services,{ownerBearer});
    checkRequest(request);
    if (!await services.authorizeOwner(owner)) throw new BoundaryError(403);
    return owner;
  }
  async function start(request: Request) {
    try {
      const owner = await ownerRequest(request); const key = requestKey(request);
      const body = await objectBody(request); exact(body,[]);
      return reply(await services.receipts.execute(`start:${owner}:${key}`,fingerprint(body),async()=>{
        const started = await deviceRequest(()=>device.start(owner));
        await services.deviceInterval(owner,fingerprint(started.ticket),started.interval);
        return started;
      }));
    } catch (error) { return failure(error); }
  }
  async function poll(request: Request) {
    try {
      const owner = await ownerRequest(request); const body = await objectBody(request); exact(body,['ticket']);
      if (!nonempty(body.ticket) || body.ticket.length > 2048) throw new BoundaryError(400);
      const ticket = body.ticket;
      const hash = fingerprint(ticket);
      return reply(await services.receipts.execute(`poll:${owner}:${hash}`,hash,async()=>{
        if (!await services.deviceInterval(owner,hash)) throw new BoundaryError(429);
        return deviceRequest(()=>device.poll(owner,ticket));
      },{
        retain:value=>(value as {state?:string}).state === 'connected',
      }));
    } catch (error) { return failure(error); }
  }
  async function connect(request: Request) {
    try {
      const owner = await ownerRequest(request); const key = requestKey(request);
      const body = await objectBody(request); exact(body,['access_token','refresh_token','expires_in']);
      return reply(await services.receipts.execute(`connect:${owner}:${key}`,fingerprint(body),()=>accountChange(services,owner,async()=>{
        const response = await accountOAuthHttp({...services.oauth,authenticateOwner:async()=>owner,
          authenticateComputer:services.authenticateSupervisor})(new Request(request.url,{method:'POST',body:JSON.stringify(body)}),'connect');
        if (!response.ok) throw new BoundaryError(503);
        return response.json();
      })));
    } catch (error) { return failure(error); }
  }
  async function disconnect(request: Request) {
    try {
      const owner = await ownerRequest(request); const key = requestKey(request);
      if (await boundedBody(request)) throw new BoundaryError(400);
      return reply(await services.receipts.execute(`disconnect:${owner}:${key}`,'disconnect',()=>accountChange(services,owner,async()=>{
        const response = await accountOAuthHttp({...services.oauth,authenticateOwner:async()=>owner,
          authenticateComputer:services.authenticateSupervisor})(new Request(request.url,{method:'POST'}),'disconnect');
        if (!response.ok) throw new BoundaryError(503);
        return response.json();
      })));
    } catch (error) { return failure(error); }
  }
  async function status(request: Request) {
    try {
      const owner = await ownerSession(request,services); checkRequest(request,'GET');
      if (await boundedBody(request)) throw new BoundaryError(400);
      const result = await services.status(owner);
      return reply({state:result.state,...(result.connection_id ? {connection_id:result.connection_id} : {}),
        ...(result.revision === undefined ? {} : {revision:result.revision})});
    } catch (error) { return failure(error); }
  }
  async function stop(request: Request) {
    let requestId: string | undefined;
    let schedule = false;
    try {
      const owner = await ownerRequest(request,true); const body = await objectBody(request);
      exact(body,['agent','requestId','source']);
      const {agent,source} = body;
      if (typeof agent !== 'string' || !uuid.test(agent)
        || typeof body.requestId !== 'string' || !uuid.test(body.requestId)) throw new BoundaryError(400);
      requestId = body.requestId;
      if (!source || typeof source !== 'object' || Array.isArray(source)) throw new BoundaryError(400);
      const fields = source as Record<string,unknown>;
      const binding = {owner,agent,requestId};
      let input: StopInput;
      let expected: StopTarget;
      if (fields.kind === 'schedule') {
        exact(fields,['kind','job','execution']);
        const {job,execution} = fields;
        if (!nativeStopId(job) || !nativeStopId(execution) || execution.includes(':')) throw new BoundaryError(400);
        schedule = true;
        const exactSource: ScheduleStopSource = {kind:'schedule',job,execution};
        input = {agent,requestId,source:exactSource};
        expected = {...binding,source:{...exactSource}};
      } else {
        exact(fields,['room','event']);
        const {room,event} = fields;
        if (!nonempty(room) || !nonempty(event)) throw new BoundaryError(400);
        input = {agent,requestId,source:{room,event}};
        expected = {...binding,room_id:room,source_event_id:event};
      }
      const resolveTarget = async () => {
        const resolved = await services.resolveStop(owner,input);
        if (!isDeepStrictEqual(resolved,expected)) throw new BoundaryError(403);
        return schedule ? expected : resolved;
      };
      // Check schedule authority before claiming so a failed runtime read can be retried.
      const scheduleTarget = schedule ? await resolveTarget() : undefined;
      const target = await services.receipts.execute(`stop-target:${owner}:${requestId}`,
        fingerprint(schedule ? input : body),async()=>scheduleTarget ?? resolveTarget()) as StopTarget;
      const resultKey = `stop-result:${owner}:${requestId}`;
      if ('source' in target) {
        const receipt = await services.receipts.execute(resultKey,fingerprint(target),async()=>
          scheduleStopReceipt(await services.stop(target),target.requestId),
        {retryFailed:true,retain:value=>{
          const {state} = value as ScheduleStopReceipt;
          return state === 'interrupted' || state === 'finished';
        }}) as ScheduleStopReceipt;
        return reply(receipt,receipt.ok ? 200 : 503);
      }
      return reply(await services.receipts.execute(resultKey,fingerprint(target),async()=>{
        const response = await services.stop(target);
        if (!response.ok) throw new BoundaryError(503);
        const receipt = await stopReceiptBody(response);
        if (receipt.ok !== true || receipt.requestId !== requestId || receipt.cancelled !== true
          || typeof receipt.interrupted !== 'boolean') throw new BoundaryError(503);
        return {ok:true,requestId,cancelled:true,interrupted:receipt.interrupted,state:ownerTurnStopState(receipt)};
      // An unconfirmed stop_requested stays retryable: a retry reaches the host's frozen press bound.
      },{retryFailed:true,retain:value=>(value as {interrupted?:unknown}).interrupted === true}));
    } catch (error) {
      if (schedule && requestId && (!(error instanceof BoundaryError) || error.status === 503)) {
        return reply(unavailableStop(requestId),503);
      }
      return failure(error,requestId);
    }
  }
  return {start,poll,connect,disconnect,status,stop};
}
