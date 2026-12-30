// Owner-event predicates ported from atum-app@c7f21c3c26
// packages/cloud-controller/src/host-authority/service.ts sourceValid (389) and draftBoundary (546).
// Synapse context/state transport and stream-token parsing follow Shell company-private-cos-event.ts.
import type { MasAuthority, Rpc } from '../matrix-authority';
import type { OwnerChatsBinding } from '../owner-chats-mcp';
const object = (v: unknown): v is Record<string, any> => !!v && typeof v === 'object' && !Array.isArray(v);
export function streamPosition(value: unknown): number {
  const match = typeof value === 'string' ? /^(?:s|t[0-9]+-)?([0-9]+)(?:_[0-9]+)*$/.exec(value) : null;
  const n = match ? Number(match[1]) : NaN;
  if (!Number.isSafeInteger(n) || n < 0) throw new Error('owner_turn_required');
  return n;
}
export async function googleOwnerTurn(mas: MasAuthority, rpc: Rpc, binding: OwnerChatsBinding, ref: unknown, stopAfter: string | undefined, options: {proposalEvent?: string | undefined; cardApproved?: boolean} = {}) {
  const deny = () => { throw new Error('owner_turn_required'); };
  if (!object(ref) || Object.keys(ref).sort().join(',') !== 'event,room'
    || typeof ref.room !== 'string' || typeof ref.event !== 'string') return deny();
  const facts = await rpc('google_mcp_owner_facts', { p_owner: binding.owner, p_agent: binding.agent });
  if (!object(facts) || !Number.isSafeInteger(facts.generation) || !Number.isSafeInteger(facts.runtimeUpdatedAt) || facts.room !== ref.room || !stopAfter || !mas.synapseRoomState || !mas.synapseRoomEvent) return deny();
  const [current, context] = await Promise.all([mas.synapseRoomState(ref.room), mas.synapseRoomEvent(ref.room, ref.event)]);
  if (!object(current) || !object(context) || !object(context.event)) return deny();
  for (const state of [current.state, context.state]) {
    if (!Array.isArray(state)) return deny();
    const members = state.filter((e: any) => e.type === 'm.room.member' && ['join','invite'].includes(e.content?.membership));
    if (members.length !== 2 || ![facts.ownerUser, facts.agentUser].every(user =>
      members.some((e: any) => e.state_key === user && e.content?.membership === 'join'))) return deny();
    if (state.some((e: any) => e.type === 'm.room.encryption' || e.type === 'm.room.tombstone')) return deny();
  }
  let stopPosition: number | undefined;
  const stopTimestamp = stopAfter.startsWith('ts:') ? Number(stopAfter.slice(3)) : undefined;
  if (stopAfter !== 'none' && stopTimestamp === undefined) {
    const stop = await mas.synapseRoomEvent(ref.room, stopAfter);
    if (!object(stop) || !object(stop.event) || stop.event.event_id !== stopAfter
      || stop.event.room_id !== ref.room || stop.event.sender !== facts.ownerUser
      || stop.event.unsigned?.redacted_because) return deny();
    stopPosition = streamPosition(stop.end);
  }
  const position = streamPosition(context.end);
  if (stopPosition !== undefined && position <= stopPosition) return deny();
  const e = context.event;
  if (stopTimestamp !== undefined && e.origin_server_ts <= stopTimestamp) return deny();
  // A later affirmative cannot revive a proposal from before the latest Stop.
  if (options.proposalEvent && options.proposalEvent !== ref.event) {
    const proposal = await mas.synapseRoomEvent(ref.room, options.proposalEvent);
    if (!object(proposal) || !object(proposal.event)) return deny();
    const original = proposal.event;
    if (!original || original.event_id !== options.proposalEvent || original.room_id !== ref.room
      || original.sender !== facts.ownerUser || original.unsigned?.redacted_because
      || !Number.isSafeInteger(original.origin_server_ts)
      || (stopTimestamp !== undefined && original.origin_server_ts <= stopTimestamp)
      || (stopPosition !== undefined && streamPosition(proposal.end) <= stopPosition)) return deny();
  }
  const age = Date.now() - e.origin_server_ts;
  if (e.event_id !== ref.event || e.room_id !== ref.room || e.sender !== facts.ownerUser
    || e.type !== 'm.room.message' || e.content?.msgtype !== 'm.text' || typeof e.content.body !== 'string'
    || e.unsigned?.redacted_because || e.unsigned?.['m.relations']?.['m.replace'] || e.content['m.relates_to']?.rel_type === 'm.replace'
    || !Number.isSafeInteger(e.origin_server_ts) || age < -5000 || (!options.cardApproved && age > 180000) || e.origin_server_ts < facts.runtimeUpdatedAt) return deny();
  return { room: ref.room, event: ref.event, position, generation: facts.generation, timestamp: e.origin_server_ts,
    // Exact affirmative owner text. Payload and later stream ordering are independently bound in SQL.
    confirms: /^(yes|confirm|confirmed|send|send it|ok|okay|đồng ý|gửi|gửi đi)[.!\s]*$/iu.test(e.content.body.normalize('NFC').trim()) };
}

/** Header is injected by the trusted Hermes gateway, never the model tool grammar.
 * Duplicate HTTP headers coalesce with commas and are rejected by this grammar. */
export function ownerEventHeader(request: Request): {room: string; event: string} | undefined {
 const raw = request.headers.get('X-Atum-Owner-Event');
 if (raw === null) return undefined;
 const m = /^(![^\s,]{1,1023}) (\$[^\s,]{1,1023})$/.exec(raw);
 if (!m) throw new Error('owner_turn_required');
 return {room:m[1]!,event:m[2]!};
}

/** Same single-event grammar as ownerEventHeader. Missing evidence remains unknown. */
export function stopAfterHeader(request: Request): string | undefined {
  const raw = request.headers.get('X-Atum-Stop-After');
  if (raw === null) return undefined;
  if (/^ts:[0-9]{1,16}$/.test(raw) && Number.isSafeInteger(Number(raw.slice(3)))) return raw;
  if (raw !== 'none' && !/^\$[^\s,]{1,1023}$/.test(raw)) throw new Error('owner_turn_required');
  return raw;
}
