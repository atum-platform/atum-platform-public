import { ScopedWorkRequest } from "@atum/protocol/scoped-work";
import { companyBaseMacEnabled } from "./company-work-config.ts";
import { z } from "zod";
import { CompanyAIChannelRosterV2Schema } from "@atum/protocol/company-ai";
import { BoardExecutionHostCommand } from "./company-board-execution.ts";
import {hostErasureRequest, executeHostErasure} from './company-host-erasure.ts';
import { createHash, timingSafeEqual } from 'node:crypto';
import { CompanyHostBindingSchema, CompanyHostRequestSchema, companyHostSourceAllows,
  COMPANY_HOST_PROFILE, type CompanyHostBinding, type CompanyHostRequest } from '@atum/protocol/company-host';
import { BoundaryError, checkRequest, failure, reply } from './connection-device-flow.ts';
import { HttpBodyInvalidJsonError, HttpBodyMissingError, HttpBodyTooLargeError, readBoundedJson } from './http-body.ts';
import type { SupervisorEnrollment } from './connection-mint.ts';
import { MatrixAuthorityError, type Rpc } from './matrix-authority.ts';
import {
  COMPANY_TURN_WIRE,
  isFreshTurnEvent,
  isLockedCompanyTurnNoticeDigest,
  parseCompanyAgentRoomManifest,
  parseCompanyS2HealthReport,
  parseCompanyTurnReaders,
  parseCompanyTurnV2Request,
  parseRoomStateSnapshot,
  validateCompanyS2HealthResponse,
  validateCompanyTurnV2Receipt,
  verifyDefaultChannelLiveReaders,
  verifyPairRoomEvent,
  verifyPairRoomState,
} from './company-turn-v2.ts';

export interface CompanyHostDependencies {
  rpc: Rpc;
  boardExecutionEnabled?(): boolean;
  boardWaveAEnabled?(): boolean;
  companyS2RuntimeEnabled?(): boolean;
  enrollments(s2?: boolean): Promise<readonly SupervisorEnrollment[]>;
  verifyEvidence(input: CompanyHostRequest, credential: string): Promise<Record<string,unknown>>;
  verifySource?(source: { room: string; event: string }, binding: CompanyHostBinding, credential: string, turnV2?: boolean):
    Promise<Record<string, unknown>>;
  joinedMembers?(room: string): Promise<ReadonlySet<string>>;
  roomState?(room: string): Promise<unknown | null>;
  roomEvent?(room: string, event: string): Promise<unknown | null>;
  now?(): number;
  refreshCheckpoint?(input: CompanyHostRequest, credential: string): Promise<void>;
}
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u;
const waveBinding = z.looseObject({
  owner: z.string().regex(uuid),
  companyId: z.string().regex(uuid),
  agent: z.string().regex(uuid),
  computer: z.string().regex(uuid),
  incarnation: z.string().regex(uuid),
  audience: z.looseObject({ kind: z.enum(["company", "member", "company_agent", "company_bot"]) }),
});
// 'scoped' alone carries the original route, and only a checked reply can be scoped.
const scopedReplyCheck = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.enum(['ordinary', 'blocked']), receipt: z.unknown() }),
  z.strictObject({ kind: z.literal('scoped'), receipt: z.looseObject({ state: z.literal('checked') }), route: z.unknown() }),
]);
const taskScopeKeys = ['channelId', 'memberPrincipal', 'admissionGeneration', 'channelGeneration', 'threadRootEventId'];
/** Returns the calling execution's turn capability digest when a cut-over host names one (0655 §3.7). */
function assertTaskSource(header: string | null, verified: Record<string, unknown>, allowTurnDigest = false):
  string | undefined {
  if (header === null) return undefined; // Other established host clients verify current evidence normally.
  if (header.length > 2048) throw new BoundaryError(400);
  let source: Record<string, unknown>;
  try { source = JSON.parse(header); } catch { throw new BoundaryError(400); }
  if (!source || typeof source !== 'object' || Array.isArray(source)) throw new BoundaryError(400);
  const turnDigest = allowTurnDigest && Object.hasOwn(source, 'capabilityDigest') ? source.capabilityDigest : undefined;
  if (turnDigest !== undefined && (typeof turnDigest !== 'string' || !/^[0-9a-f]{64}$/u.test(turnDigest)))
    throw new BoundaryError(400);
  if (Object.keys(source).length !== taskScopeKeys.length + (turnDigest === undefined ? 0 : 1) ||
      taskScopeKeys.some(key => !Object.hasOwn(source, key) || source[key] !== verified[key]))
    throw new BoundaryError(403);
  return turnDigest as string | undefined;
}

function prepareConversationalEvidence(input: CompanyHostRequest): CompanyHostRequest {
  if (input.source.kind !== 'owner_turn' || input.call.operation !== 'board.evidence') return input;
  const { payload } = input.call;
  const { title, status, ...otherFields } = payload.proposal;
  if (payload.companyId !== input.binding.companyId || payload.eventId !== input.source.event ||
      payload.cardId !== null || payload.expectedCardRevision !== null || !title?.trim() ||
      (status !== undefined && status !== 'to_do') || Object.keys(otherFields).length > 0)
    throw new BoundaryError(403);
  // Title and transport operation IDs can vary on replay. The board identity
  // is stable for the one supported action on this exact source event.
  const digest = createHash('sha256').update(JSON.stringify([
    'company-channel-task', payload.companyId, payload.channelId, input.source.room, input.source.event,
  ])).digest('hex');
  const requestId = `${digest.slice(0, 8)}-${digest.slice(8, 12)}-8${digest.slice(13, 16)}-8${digest.slice(17, 20)}-${digest.slice(20, 32)}`;
  return { ...input, call: { operation: 'board.evidence', payload: {
    ...payload, requestId, actionDigest: digest, proposal: { title: title.trim(), status: 'to_do' },
  } } };
}

const same = (a:CompanyHostBinding,b:CompanyHostBinding) => JSON.stringify(a)===JSON.stringify(b);
async function body(request:Request, limit = 196608):Promise<unknown> {
  if(request.headers.get('content-type')?.split(';',1)[0]?.trim().toLowerCase()!=='application/json') throw new BoundaryError(400);
  try { return await readBoundedJson(request, limit, { requireBody: true }); }
  catch (error) {
    if (error instanceof HttpBodyMissingError || error instanceof HttpBodyTooLargeError || error instanceof HttpBodyInvalidJsonError)
      throw new BoundaryError(400);
    throw error;
  }
}
/** Host-service attestation is separate from the process bearer. Company eligibility
 * is checked by SQL, never by widening the personal authenticateSupervisor guard. */
export function companyHostRoute(
  deps: CompanyHostDependencies,
  mode: 'execute' | 'binding' | 'source' | 'turn' | 'relay' | 'health' | 'rooms' | 'board-execution' | 'people' = 'execute',
) {
  return async(request:Request):Promise<Response>=>{
    let effectOutcome:'not_started'|'unknown'|'completed'='not_started';
    let effect:{operationId:string;effectId:string}|undefined;
    try {
      checkRequest(request);
      if(request.headers.get('x-atum-company-host')!=='1') throw new BoundaryError(409);
      if(['origin','cookie','x-atum-principal','x-atum-controller'].some(h=>request.headers.has(h))) throw new BoundaryError(403);
      const token=/^Bearer ([A-Za-z0-9_-]{1,8192})$/u.exec(request.headers.get('authorization')??'')?.[1];
      const credential=request.headers.get('x-atum-runtime-credential');
      if(!token) throw new BoundaryError(401);
      const raw=await body(request, mode === 'health' ? 5 * 1024 * 1024 : undefined);
      const isTurnV2 = mode === 'turn' || mode === 'relay'
        || (mode === 'source' && !!raw && typeof raw === 'object' && !Array.isArray(raw) && Object.hasOwn(raw, 'request'));
      const runtimeOnly = isTurnV2 || mode === 'health' || mode === 'rooms';
      const runtimeEnabled = deps.companyS2RuntimeEnabled?.() === true;
      if (runtimeOnly && !runtimeEnabled) throw new BoundaryError(503);
      const digest = createHash('sha256').update(token).digest();
      const computer = request.headers.get('x-atum-computer');
      const incarnation = request.headers.get('x-atum-incarnation');
      const matches = (h: SupervisorEnrollment) => h.computer === computer
        && h.incarnation === incarnation && /^[a-f0-9]{64}$/u.test(h.digest)
        && timingSafeEqual(digest, Buffer.from(h.digest, 'hex'));
      const authenticate = async (): Promise<SupervisorEnrollment> => {
        // A pilot and a cut-over company can share a host. Combine owners only
        // after each enrollment independently matches the same attestation.
        const [pilotList, runtimeList] = await Promise.all([
          runtimeOnly ? Promise.resolve(undefined) : deps.enrollments(false),
          runtimeEnabled
            ? deps.enrollments(true).catch(() => { throw new BoundaryError(503); })
            : Promise.resolve(undefined),
        ]);
        const pilot = pilotList?.find(matches);
        const runtime = runtimeList?.find(matches);
        if (pilot && runtime) return { ...pilot, owners: [...new Set([...pilot.owners, ...runtime.owners])] };
        const host = pilot ?? runtime;
        if (!host) throw new BoundaryError(403);
        return host;
      };
      const erasure=mode==='execute' ? hostErasureRequest(raw) : null;
      if(erasure) {
        if(credential!==null) throw new BoundaryError(403);
        return await executeHostErasure(deps, authenticate, erasure, runtimeEnabled);
      }
      if(!credential || !/^[A-Za-z0-9_-]{1,8192}$/u.test(credential)) throw new BoundaryError(401);
      const host = await authenticate();
      const binding = async () => {
        const result = CompanyHostBindingSchema.safeParse(await deps.rpc('company_host_binding', { p_credential: credential }));
        if (!result.success) throw new BoundaryError(503);
        if (result.data.computer !== host.computer || result.data.incarnation !== host.incarnation
          || !host.owners.includes(result.data.owner)) throw new BoundaryError(403);
        return result.data;
      };
      if (mode === "board-execution") {
        if (!deps.boardExecutionEnabled?.()) throw new BoundaryError(503);
        const input = BoardExecutionHostCommand.safeParse(raw);
        if (!input.success) throw new BoundaryError(400);
        const fleetEnabled = deps.boardWaveAEnabled?.() === true;
        const readBinding = fleetEnabled ? async () => {
          const result = waveBinding.safeParse(await deps.rpc("company_board_wave_a_host_binding", {
            p_credential: credential, p_host_digest: host.digest,
          }));
          if (!result.success) throw new BoundaryError(503);
          if (result.data.computer !== host.computer || result.data.incarnation !== host.incarnation
            || !host.owners.includes(result.data.owner)) throw new BoundaryError(403);
          return result.data;
        } : binding;
        const current = await readBinding();
        const operation = input.data.operation;
        if (operation === "mount") {
          if (!fleetEnabled || current.audience.kind !== "company_bot") throw new BoundaryError(403);
          const result = await deps.rpc("company_board_wave_a_mount", {
            p_credential: credential, p_input: {
              hostDigest: host.digest, ...(input.data.channelId ? { channelId: input.data.channelId } : {}),
            },
          });
          if (JSON.stringify(current) !== JSON.stringify(await readBinding())) throw new BoundaryError(403);
          return reply({ profile: COMPANY_HOST_PROFILE, result });
        }
        const assign = operation === "assign" || operation === "capability";
        if (assign ? current.audience.kind !== "company"
          : current.audience.kind !== "company_agent" && (!fleetEnabled || current.audience.kind !== "company_bot"))
          throw new BoundaryError(403);
        const result = await deps.rpc("company_board_execution_host", {
          p_credential: credential, p_input: fleetEnabled ? { ...input.data, fleetEnabled, hostDigest: host.digest } : input.data,
        });
        if (JSON.stringify(current) !== JSON.stringify(await readBinding())) throw new BoundaryError(403);
        return reply({ profile: COMPANY_HOST_PROFILE, result });
      }
      if (mode === 'rooms') {
        if (!raw || typeof raw !== 'object' || Array.isArray(raw) || Object.keys(raw).length !== 0) {
          throw new BoundaryError(400);
        }
        const current = await binding();
        if (current.audience.kind !== 'company') throw new BoundaryError(403);
        const rawManifest = await deps.rpc('company_agent_room_manifest', { p_credential: credential });
        if (!same(current, await binding())) throw new BoundaryError(403);
        const manifest = parseCompanyAgentRoomManifest(rawManifest);
        if (
          !manifest
          || manifest.companyId !== current.companyId
          || manifest.agentPrincipal !== current.agent
          || manifest.generation !== current.generation
        ) {
          throw new BoundaryError(503);
        }
        return reply({ profile: COMPANY_HOST_PROFILE, manifest });
      }
      if (mode === 'health') {
        // 0655 §3.5 / 0672 S1: v1 (7 keys, <=256 rooms) or v2 complete (8 keys, <=4096 rooms).
        const healthInput = parseCompanyS2HealthReport(raw);
        if (!healthInput) throw new BoundaryError(400);
        const current = await binding();
        if (current.audience.kind !== 'company' && current.audience.kind !== 'member') throw new BoundaryError(403);
        const rawHealth = await deps.rpc('company_s2_health_report', {
          p_credential: credential,
          p_report: healthInput,
        });
        if (!same(current, await binding())) throw new BoundaryError(403);
        const health = validateCompanyS2HealthResponse(rawHealth);
        if (!health) throw new BoundaryError(503);
        return reply({ profile: COMPANY_HOST_PROFILE, health });
      }
      if (isTurnV2) {
        const turn = mode === 'relay' ? ScopedWorkRequest.safeParse(raw).data : parseCompanyTurnV2Request(raw);
        if (!turn) throw new BoundaryError(400);
        const current = await binding();
        if (current.audience.kind !== 'company' && current.audience.kind !== 'member') throw new BoundaryError(403);
        if (!('membershipIncarnation' in current)) throw new BoundaryError(403);
        const processAudience = current.audience.kind;
        const now = deps.now ?? Date.now;
        // 0655 §3.2 / 0672 S1: resolve actual room scope (channel vs legacy pair vs multi-room DM)
        // through authenticated `company_turn_readers` before selecting proof, receipt, or thread.
        const readers = async () => parseCompanyTurnReaders(await deps.rpc('company_turn_readers', {
          p_credential: credential,
          p_room: turn.room,
        }));

        // Live proof for reserve and check. Resolves actual room audience from SQL `company_turn_readers`
        // rather than process audience so a shared `company` bot serves both its default channel and
        // isolated member DM rooms cleanly.
        const prove = async (): Promise<{
          audience: 'company' | 'member';
          pSource: Record<string, unknown>;
          source: Record<string, unknown>;
        } | null> => {
          if (!deps.roomState) throw new BoundaryError(403);
          const named = await readers();
          if (named.room !== turn.room) return null;

          if (named.audience === 'company') {
            if (processAudience !== 'company') return null;
            if (!deps.verifySource) throw new BoundaryError(403);
            const source = await deps.verifySource({ room: turn.room, event: turn.event }, current, credential, true);
            // Source verification can await facts and parent events after reading state.
            // Recheck readers after those calls before proving the current audience.
            const rawState = await deps.roomState(turn.room);
            if (rawState === null) return null;
            const proof = verifyDefaultChannelLiveReaders(parseRoomStateSnapshot(rawState), named, {
              channelId: String(source.channelId),
              roomId: turn.room,
              senderUserId: source.senderUserId,
            });
            if (!proof.ok) return null;
            if (typeof source.originServerTs !== 'number' || !Number.isSafeInteger(source.originServerTs)) return null;
            return {
              audience: 'company',
              source,
              pSource: {
                ...Object.fromEntries(taskScopeKeys.map(key => [key, source[key]])),
                readersProved: true,
                originServerTs: source.originServerTs,
              },
            };
          }

          // Room scope is a private DM ('member'): either a legacy single-pair process (v1)
          // or a multi-room DM on the shared company bot (v2).
          if (!deps.roomEvent) throw new BoundaryError(403);
          let expectedIncarnation: string;
          let memberPrincipal: string;
          if (named.schemaVersion === 1) {
            if (processAudience !== 'member' || current.membershipIncarnation === null) throw new BoundaryError(403);
            expectedIncarnation = current.membershipIncarnation;
            memberPrincipal = current.memberPrincipal;
          } else {
            if (processAudience !== 'company' || named.runtimeGeneration !== current.generation) return null;
            expectedIncarnation = named.pairState.membershipIncarnation;
            memberPrincipal = named.memberPrincipal;
          }

          const [rawState, rawEvent] = await Promise.all([
            deps.roomState(turn.room),
            deps.roomEvent(turn.room, turn.event),
          ]);
          if (rawState === null || rawEvent === null) return null;
          const proof = verifyPairRoomState(parseRoomStateSnapshot(rawState), named, {
            companyId: current.companyId,
            membershipIncarnation: expectedIncarnation,
            roomId: turn.room,
          });
          if (!proof.ok) return null;
          const verifiedEvent = verifyPairRoomEvent(rawEvent, named, turn.room, turn.event);
          return {
            audience: 'member',
            source: { ...verifiedEvent, memberPrincipal },
            pSource: named.schemaVersion === 2
              ? {
                  memberPrincipal,
                  readersProved: true,
                  originServerTs: verifiedEvent.originServerTs,
                  membershipEpoch: named.membershipEpoch,
                  roomKey: named.roomKey,
                  roomRevision: named.roomRevision,
                  contextEpoch: named.contextEpoch,
                }
              : {
                  memberPrincipal,
                  readersProved: true,
                  originServerTs: verifiedEvent.originServerTs,
                },
          };
        };

        if (!('request' in turn)) {
          if (processAudience !== 'company') throw new BoundaryError(403);
          // A stop keeps the host, owner and binding checks. Only it may skip the
          // live room proof, because it can only withhold and never discloses.
          const authorize = async () => {
            const enrollment = await authenticate();
            if (!enrollment.owners.includes(current.owner) || !same(current, await binding())
              || (turn.phase !== 'interrupt' && !await prove())) throw new BoundaryError(403);
          };
          // Keep the Work routes and signer out of legacy capability requests.
          const { scopedWorkRelay } = await import("./scoped-work-relay.ts");
          const receipt = await scopedWorkRelay(deps.rpc, credential, turn, authorize, request.signal);
          return reply({ profile: COMPANY_HOST_PROFILE, receipt });
        }
        const allowWork = turn.phase === 'reserve' && processAudience === 'company' && companyBaseMacEnabled();
        // A reply may come from the owner's Work. Its check names the turn's original run when it does.
        const scopedCheck = turn.phase === 'check' && turn.request.kind === 'reply' && processAudience === 'company'
          && companyBaseMacEnabled();
        const turnRpc = (pSource: Record<string, unknown> | null) => deps.rpc(
          allowWork ? 'scoped_work_reserve' : scopedCheck ? 'scoped_work_reply_check' : 'company_turn', {
          p_credential: credential,
          p_room: turn.room,
          p_event: turn.event,
          p_source: pSource,
          ...(allowWork || scopedCheck ? {} : { p_phase: turn.phase }),
          p_request: turn.request,
        });
        if (turn.phase === 'settle') {
          // 0655 §3.1: settle ignores p_source and accepts SQL null; receipt shape is audience-neutral.
          const rawReceipt = await turnRpc(null);
          if (!same(current, await binding())) throw new BoundaryError(403);
          const receipt = validateCompanyTurnV2Receipt('settle', processAudience, rawReceipt);
          if (!receipt) throw new BoundaryError(503);
          return reply({ profile: COMPANY_HOST_PROFILE, wire: COMPANY_TURN_WIRE, receipt });
        }

        if (turn.phase === 'reserve') {
          const proved = await prove();
          if (!proved) throw new BoundaryError(403);
          if (!same(current, await binding())) throw new BoundaryError(403);
          if (!isFreshTurnEvent(proved.pSource.originServerTs, now())) throw new BoundaryError(403);
          const rawReceipt = await turnRpc(proved.pSource);
          if (!same(current, await binding())) throw new BoundaryError(403);
          const receipt = validateCompanyTurnV2Receipt('reserve', proved.audience, rawReceipt);
          if (!receipt || (proved.audience === 'company' && receipt.state === 'reserved'
            && receipt.thread !== proved.source.threadRootEventId)) throw new BoundaryError(503);
          return reply({ profile: COMPANY_HOST_PROFILE, wire: COMPANY_TURN_WIRE, source: proved.source, receipt });
        }

        // turn.phase === 'check'
        // Rule 7: validate frozen notice digest before any cancellation so a malformed/foreign caller cannot cancel.
        if (turn.request.kind === 'notice' && !isLockedCompanyTurnNoticeDigest(turn.request.payloadDigest)) {
          throw new BoundaryError(403);
        }
        let proved: Awaited<ReturnType<typeof prove>> = null;
        try {
          proved = await prove();
        } catch (error) {
          // A refused live read (403/400) is a lost proof; transport failures stay failures.
          if (!(error instanceof MatrixAuthorityError && (error.status === 403 || error.status === 400))) throw error;
        }
        if (!same(current, await binding())) throw new BoundaryError(403);
        // A failed proof sends exactly {"readersProved": false}: 0655/0672 accepts it without inventing a sender,
        // timestamp or admission, and records the terminal cancellation.
        const pSource = proved ? proved.pSource : { readersProved: false };
        let rawReceipt = await turnRpc(pSource);
        if (!same(current, await binding())) throw new BoundaryError(403);
        if (scopedCheck) {
          let checked = scopedReplyCheck.safeParse(rawReceipt);
          if (!checked.success) throw new BoundaryError(503);
          if (checked.data.kind === 'scoped') {
            // SQL serializes a cloud withdrawal at the turn. A withdrawal made only on the Mac
            // is known there alone, so ask the original run, without content, then check again.
            const first = JSON.stringify(checked.data);
            const { confirmScopedWorkOriginal } = await import("./scoped-work-relay.ts");
            await confirmScopedWorkOriginal(checked.data.route, request.signal);
            checked = scopedReplyCheck.safeParse(await turnRpc(pSource));
            if (!checked.success) throw new BoundaryError(503);
            const enrollment = await authenticate();
            if (JSON.stringify(checked.data) !== first || !enrollment.owners.includes(current.owner)
              || !same(current, await binding())) throw new BoundaryError(403);
          }
          rawReceipt = checked.data.receipt;
          // Never release a reply SQL could not tie to a live original run.
          if (checked.data.kind === 'blocked' && (rawReceipt as { state?: unknown } | null)?.state === 'checked')
            throw new BoundaryError(403);
        }
        const receiptAudience = proved ? proved.audience : processAudience;
        const receipt = validateCompanyTurnV2Receipt('check', receiptAudience, rawReceipt);
        if (!receipt || (receipt.state === 'checked' && (!proved ||
          (proved.audience === 'company' && receipt.thread !== proved.source.threadRootEventId))))
          throw new BoundaryError(503);
        return reply({
          profile: COMPANY_HOST_PROFILE,
          wire: COMPANY_TURN_WIRE,
          ...(proved && proved.audience === 'company' ? { source: proved.source } : {}),
          receipt,
        });
      }
      const before = await binding();
      if(mode==='binding') {
        const input=raw;
        if(!input || typeof input!=='object' || Array.isArray(input) || Object.keys(input).length!==0) throw new BoundaryError(400);
        return reply({profile:COMPANY_HOST_PROFILE,binding:before});
      }
      if (mode === 'source') {
        if (!raw || typeof raw !== 'object' || Array.isArray(raw)) throw new BoundaryError(400);
        const keys = Object.keys(raw).sort().join(',');
        const { room, event, phase } = raw as Record<string, unknown>;
        if (keys !== 'event,room' && (keys !== 'event,phase,room' || (phase !== 'reserve' && phase !== 'settle' && phase !== 'check')))
          throw new BoundaryError(400);
        if (typeof room !== 'string' || typeof event !== 'string' || !/^![^\s]{1,511}$/u.test(room)
          || !/^\$[^\s]{1,511}$/u.test(event)) throw new BoundaryError(400);
        if (!['company','company_agent'].includes(before.audience.kind) || !deps.verifySource) throw new BoundaryError(403);
        const source = await deps.verifySource({ room, event }, before, credential);
        if (!same(before, await binding())) throw new BoundaryError(403);
        if (phase === undefined) return reply({ profile: COMPANY_HOST_PROFILE, source });
        if (phase === 'reserve' && (typeof source.originServerTs !== 'number' ||
          !Number.isSafeInteger(source.originServerTs) || Date.now() - source.originServerTs > 180_000 ||
          source.originServerTs > Date.now() + 5_000)) throw new BoundaryError(403);
        const receipt = await deps.rpc('s2_company_turn', { p_credential: credential, p_room: room,
          p_event: event, p_phase: phase, p_source: Object.fromEntries(taskScopeKeys.map(key => [key, source[key]])) });
        return reply({ profile: COMPANY_HOST_PROFILE, source, receipt });
      }
      if (mode === 'people') {
        if (!raw || typeof raw !== 'object' || Array.isArray(raw)) throw new BoundaryError(400);
        const keys = Object.keys(raw).sort().join(',');
        const { room, event } = raw as Record<string, unknown>;
        if (keys !== 'event,room' || typeof room !== 'string' || typeof event !== 'string'
          || !/^![^\s]{1,511}$/u.test(room) || !/^\$[^\s]{1,511}$/u.test(event))
          throw new BoundaryError(400);
        if (before.audience.kind !== 'company' || !deps.verifySource || !deps.joinedMembers)
          throw new BoundaryError(403);
        const source = await deps.verifySource({ room, event }, before, credential);
        if (typeof source.senderUserId !== 'string' || !/^@[!-9;-~]{1,255}:[!-~]{1,255}$/u.test(source.senderUserId))
          throw new BoundaryError(403);
        const joined = await deps.joinedMembers(room);
        if (!joined.has(source.senderUserId)) throw new BoundaryError(403);
        if (!same(before, await binding())) throw new BoundaryError(403);
        const rawRoster = await deps.rpc('s2_company_channel_people', {
          p_credential: credential,
          p_room: room,
          p_event: event,
          p_source: Object.fromEntries(taskScopeKeys.map(key => [key, source[key]])),
        });
        const parsedRoster = CompanyAIChannelRosterV2Schema.safeParse(rawRoster);
        if (!parsedRoster.success) throw new BoundaryError(503);
        if (parsedRoster.data.companyId !== before.companyId || parsedRoster.data.channelId !== source.channelId)
          throw new BoundaryError(403);
        const present = parsedRoster.data.members.filter(member => joined.has(member.userId));
        const presentHumans = new Set(present.filter(member => member.kind === 'human').map(member => member.userId));
        const members = present.map(member =>
          member.kind === 'human'
            ? { ...member, reportsTo: member.reportsTo !== null && presentHumans.has(member.reportsTo) ? member.reportsTo : null }
            : member,
        );
        if (!same(before, await binding())) throw new BoundaryError(403);
        return reply({ profile: COMPANY_HOST_PROFILE, people: { ...parsedRoster.data, members } });
      }
      const parsed=CompanyHostRequestSchema.safeParse(raw);
      if(!parsed.success) throw new BoundaryError(400);
      let input = parsed.data;
      if(!same(before,input.binding) || !companyHostSourceAllows(input.source,input.call,before.audience)) throw new BoundaryError(403);
      const pilot = request.headers.has('x-atum-company-task-source');
      if (pilot) input = prepareConversationalEvidence(input);
      // Caller-authored verified facts are not in the closed request schema.
      let verified=input.call.operation==='board.evidence' ? await deps.verifyEvidence(input,credential) : null;
      const conversational = pilot && input.source.kind === 'owner_turn' && input.call.operation === 'board.evidence';
      if (conversational) {
        const call = input.call;
        if (call.operation !== 'board.evidence' || verified?.acceptanceKind !== 'explicit_self' ||
            typeof verified.memberRef !== 'string') throw new BoundaryError(403);
        const memberRef = verified.memberRef;
        verified = { ...verified, nativeCompanyPilot: true, nativeCompanyTask: true };
        const turnDigest = assertTaskSource(request.headers.get('x-atum-company-task-source'), verified, runtimeEnabled);
        // A cut-over agent's owner-turn gate (0655 §3.7) needs the open turn's digest and its member.
        // SQL strips the digest before 0525's exact verified-event validator sees the proof.
        if (turnDigest !== undefined) {
          if (typeof verified.memberPrincipal !== 'string' || !uuid.test(verified.memberPrincipal))
            throw new BoundaryError(403);
          verified = { ...verified, capabilityDigest: turnDigest };
        }
        // The assignee comes from the verified sender, independent of the
        // administrative member used to anchor the service binding.
        input = { ...input, call: { ...call, payload: { ...call.payload, proposal: {
          ...call.payload.proposal, owners: [memberRef], primaryOwner: memberRef,
        } } } };
      }
      if(!same(before,await binding())) throw new BoundaryError(403);
      effect={operationId:input.operationId,effectId:input.effectId};
      const dispatch=async(verification:Record<string,unknown>|null)=>{
        effectOutcome='unknown';
        try {
          const value=await deps.rpc('company_host_execute',{p_credential:credential,p_request:input,p_verified:verification});
          effectOutcome='completed';return value;
        } catch(error) {
          // A confirmed native SQL refusal rolled the transaction back. A lost
          // transport response cannot establish that and stays outcome-unknown.
          if(error instanceof MatrixAuthorityError && [400,403,404,409].includes(error.status)) effectOutcome='not_started';
          throw error;
        }
      };
      let result=await dispatch(verified);
      if(input.call.operation==='project.checkpoint' && deps.refreshCheckpoint
        && (result as {state?:unknown})?.state==='unavailable') {
        effectOutcome='unknown';
        await deps.refreshCheckpoint(input,credential);
        if(!same(before,await binding())) throw new BoundaryError(403);
        result=await dispatch(null);
      }
      if(!same(before,await binding())) throw new BoundaryError(403);
      if(!result || typeof result!=='object' || Array.isArray(result)) {effectOutcome='unknown';throw new BoundaryError(503);}
      if('_error' in result) throw new BoundaryError(503);
      if (conversational) {
        const fresh = await deps.verifyEvidence(input, credential);
        const scopeKeys = ['memberPrincipal', 'memberRef', 'admissionGeneration', 'scopeDigest', 'agentPrincipal',
          'authorityGeneration', 'channelGeneration', 'threadRootEventId'];
        if (!verified || scopeKeys.some(key => verified[key] !== fresh[key])) throw new BoundaryError(403);
        const { state, card } = result as { state?: unknown; card?: { boardId?: unknown; cardId?: unknown; status?: unknown; primaryOwner?: unknown } };
        if ((state !== 'applied' && state !== 'duplicate') || typeof card?.cardId !== 'string' || !uuid.test(card.cardId)
          || typeof card.boardId !== 'string' || !uuid.test(card.boardId) || card.status !== 'to_do' || card.primaryOwner !== verified.memberRef) throw new BoundaryError(409);
        const cardUrl = `https://atumplatform.com/#atum-board/${before.companyId}/${card.boardId}/card/${card.cardId}`;
        result = { state, cardId: card.cardId, cardUrl, threadRootEventId: verified.threadRootEventId };
      }
      return reply({profile:COMPANY_HOST_PROFILE,binding:before,operationId:input.operationId,
        effectId:input.effectId,operation:input.call.operation,result});
    } catch(error) {
      const response=failure(error instanceof MatrixAuthorityError ? new BoundaryError(error.status) : error);
      if(effect && effectOutcome!=='not_started') return reply({state:response.status===503?'unavailable':'refused',effectOutcome,...effect},response.status);
      return response;
    }
  };
}
