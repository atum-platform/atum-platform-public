import { createHash } from 'node:crypto';
import { arr, containsKeys, obj, pages, part } from './http.mjs';
import { Pending, requireFact } from './operator.mjs';

const mxUser = id => `/_synapse/admin/v1/users/${part(id)}`;
const mxRoom = id => `/_synapse/admin/v1/rooms/${part(id)}`;
const masUser = subject => `/api/admin/v1/users/${part(subject)}`;
const supported = ['m.room.member', 'm.room.message', 'm.room.encrypted'];
const structural = new Map([
  ['m.room.create', ['creator', 'room_version', 'm.federate', 'predecessor', 'type', 'additional_creators']],
  ['m.room.power_levels', ['ban', 'events', 'events_default', 'invite', 'kick', 'notifications', 'redact', 'state_default', 'users', 'users_default']],
  ['m.room.join_rules', ['join_rule', 'allow']],
  ['m.room.history_visibility', ['history_visibility']],
  ['m.room.guest_access', ['guest_access']],
  ['m.room.encryption', ['algorithm', 'rotation_period_ms', 'rotation_period_msgs']],
  ['m.room.redaction', ['redacts']],
  ['m.room.member', ['membership', 'join_authorised_via_users_server']],
]);
const limit = 100_000;

function hasContent(event) {
  if (event.unsigned?.redacted_because) return false;
  return containsKeys(event.content, structural.get(event.type) ?? []);
}

async function timeline(synapse, room) {
  return pages('', async cursor => {
    const query = new URLSearchParams({ dir: 'b', limit: '100' });
    if (cursor) query.set('from', cursor);
    const { data } = await synapse(`${mxRoom(room)}/messages?${query}`);
    return { items: data.chunk, next: data.end };
  });
}

async function memberships(synapse, id) {
  const { data } = await synapse(`${mxUser(id)}/memberships`);
  return obj(data.memberships);
}

function ownEvent(event, users) {
  // Never redact a peer's event. A peer-authored invite can contain copied
  // profile fields, but treating it as author-owned would delete peer data.
  return users.has(event.sender);
}

function privateRoom(room, state, history, users) {
  const create = state.find(event => event.type === 'm.room.create' && event.state_key === '');
  const join = state.find(event => event.type === 'm.room.join_rules' && event.state_key === '');
  const visibility = state.find(event => event.type === 'm.room.history_visibility' && event.state_key === '');
  return room.public === false && room.canonical_alias == null && create && users.has(create.sender) &&
    create.content?.['m.federate'] === false && join?.content?.join_rule === 'invite' &&
    ['joined', 'invited'].includes(visibility?.content?.history_visibility) && history.some(e => e.event_id === create.event_id) &&
    [...state, ...history].every(e => ownEvent(e, users) && (e.type !== 'm.room.member' || users.has(e.state_key)));
}

export async function captureMatrixScope(synapse, accounts, sharedState = {}) {
  const users = new Set(accounts.map(({ userId }) => userId));
  requireFact(users.size > 0 && users.size === accounts.length, 'matrix_accounts_unverified');
  const rooms = new Set();
  for (const { userId } of accounts) {
    const user = await synapse(`/_synapse/admin/v2/users/${part(userId)}`);
    requireFact(user.data.name === userId && (user.data.suspended === true || user.data.deactivated === true),
      'matrix_pre_capture_fence_unverified');
    Object.keys(await memberships(synapse, userId)).forEach(room => rooms.add(room));
  }
  const scope = [];
  for (const room of rooms) {
    requireFact(room.startsWith('!'), 'matrix_room_unverified');
    const { status, data } = await synapse(mxRoom(room), { accept: [200, 404] });
    if (status === 404) {
      requireFact(data.errcode === 'M_NOT_FOUND', 'matrix_purge_readback_unverified');
      continue;
    }
    const state = arr((await synapse(`${mxRoom(room)}/state`)).data.state);
    const history = await timeline(synapse, room);
    const purge = sharedState[room] !== 'preserve' && privateRoom(data, state, history, users) === true;
    const events = snapshots([...history, ...state], users);
    const preserved = purge ? [] : [...preservedState(state, users, sharedState[room])];
    scope.push({ room, purge, events, preserved });
  }
  return scope;
}

function preservedState(state, users, disposition) {
  const current = state.filter(event => event.type !== 'm.room.member' && hasContent(event));
  requireFact(!current.some(event => ownEvent(event, users)) || ['preserve', 'redact'].includes(disposition),
    'matrix_shared_state_disposition_missing');
  if (disposition !== 'preserve') return new Set();
  const powers = state.find(event => event.type === 'm.room.power_levels' && event.state_key === '');
  return new Set([...current.map(event => event.event_id), ...(powers ? [powers.event_id] : [])]);
}

function verifyPreservedState(entry, current) {
  requireFact((entry.preserved ?? []).every(id => current.has(id)), 'matrix_preserved_state_changed');
}

function snapshots(events, users) {
  const captured = new Map();
  for (const event of events) {
    if (!ownEvent(event, users)) continue;
    requireFact(typeof event.event_id === 'string' && event.event_id.startsWith('$'), 'matrix_event_unverified');
    if (captured.has(event.event_id)) continue;
    captured.set(event.event_id, { id: event.event_id, sender: event.sender, content: hasContent(event),
      bulk: supported.includes(event.type) && (event.type !== 'm.room.member' || event.content?.membership === 'join'),
      counted: supported.includes(event.type) });
  }
  return [...captured.values()];
}

async function purgeRoom(synapse, entry, users) {
  const path = mxRoom(entry.room);
  const current = await synapse(path, { accept: [200, 404] });
  if (current.status === 404) {
    requireFact(current.data.errcode === 'M_NOT_FOUND', 'matrix_purge_readback_unverified');
    return;
  }
  const status = await synapse(`/_synapse/admin/v2/rooms/${part(entry.room)}/delete_status`, { accept: [200, 404] });
  if (status.status === 404) requireFact(status.data.errcode === 'M_NOT_FOUND', 'matrix_purge_status_unverified');
  const jobs = status.status === 200 ? arr(status.data.results) : [];
  requireFact(jobs.every(job => job.status !== 'failed' && !job.shutdown_room?.failed_to_kick_users?.length), 'matrix_purge_failed');
  if (jobs.some(job => ['active', 'scheduled'].includes(job.status))) throw new Pending('matrix_purge_pending');
  const state = arr((await synapse(`${path}/state`)).data.state);
  requireFact(privateRoom(current.data, state, await timeline(synapse, entry.room), users), 'matrix_private_room_scope_changed');
  const response = await synapse(`/_synapse/admin/v2/rooms/${part(entry.room)}`, { method: 'DELETE', body: { block: true, purge: true } });
  requireFact(typeof response.data.delete_id === 'string', 'matrix_purge_unverified');
  throw new Pending('matrix_purge_pending');
}

async function redactRoom({ synapse, requestId, entry, users, saved, save, disposition }) {
  const path = mxRoom(entry.room);
  const state = arr((await synapse(`${path}/state`)).data.state);
  const events = snapshots([...(await timeline(synapse, entry.room)), ...state], users);
  const current = new Map(events.map(event => [event.id, event]));
  requireFact(entry.events.every(event => current.has(event.id)), 'matrix_captured_event_unverified');
  const preserved = preservedState(state, users, disposition);
  verifyPreservedState(entry, preserved);
  const unresolved = events.filter(event => event.content && !preserved.has(event.id));
  for (const sender of users) {
    const key = `${entry.room}/${sender}`;
    let previous = saved.redactions[key];
    if (previous) {
      const job = await synapse(`/_synapse/admin/v1/user/redact_status/${part(previous)}`, { accept: [200, 404] });
      if (job.status === 200) {
        if (['scheduled', 'active'].includes(job.data.status)) throw new Pending('matrix_redaction_pending');
        requireFact(job.data.status === 'complete' && Object.keys(obj(job.data.failed_redactions)).every(id =>
          current.get(id)?.sender === sender && current.get(id).content === false), 'matrix_redaction_failed');
      } else {
        requireFact(job.data.errcode === 'M_NOT_FOUND', 'matrix_redaction_status_unverified');
        previous = undefined; // A restarted Synapse can lose status; readback drives retry.
      }
    }
    const pending = unresolved.filter(event => event.sender === sender);
    // Synapse's bulk job sets the redaction's predecessor to the old target.
    // Use the current timeline for handovers to avoid forking preserved state.
    const bulk = disposition !== 'preserve' && pending.some(event => event.bulk);
    if (bulk && !previous) {
      const count = events.filter(event => event.sender === sender && event.counted).length;
      requireFact(count > 0 && count <= limit, 'matrix_redaction_scope_too_large');
      const { data } = await synapse(`/_synapse/admin/v1/user/${part(sender)}/redact`,
        { method: 'POST', body: { rooms: [entry.room], limit: count, use_admin: false } });
      requireFact(typeof data.redact_id === 'string' && data.redact_id.length > 0, 'matrix_redaction_job_unverified');
      saved.redactions[key] = data.redact_id;
      save();
      throw new Pending('matrix_redaction_pending');
    }
    requireFact(!bulk, 'matrix_redaction_readback_failed');
    for (const event of pending) {
      // The client API uses current forward extremities and enforces room power.
      const txn = createHash('sha256').update(`${requestId}\0${entry.room}\0${event.id}`).digest('hex');
      await synapse(`/_matrix/client/v3/rooms/${part(entry.room)}/redact/${part(event.id)}/${txn}`,
        { method: 'PUT', body: {} });
    }
    if (pending.length) throw new Pending('matrix_redaction_readback_pending');
  }
}

async function masList(mas, collection, filter) {
  const path = `/api/admin/v1/${collection}`;
  const search = new URLSearchParams({ ...filter, 'page[first]': '100' });
  return pages(`${path}?${search}`, async cursor => {
    const url = new URL(cursor, 'https://mas.invalid');
    requireFact(url.pathname === path && Object.entries(filter).every(([key, value]) =>
      url.searchParams.getAll(key).length === 1 && url.searchParams.get(key) === value), 'mas_pagination_unverified');
    const { data } = await mas(cursor);
    return { items: data.data, next: obj(data.links).next };
  });
}

async function readMasBinding(mas, { subject, userId }, previouslyVerified) {
  const { status, data: before } = await mas(masUser(subject), { accept: [200, 404] });
  if (status === 404) {
    requireFact(previouslyVerified && arr(before.errors).some(error => error.title === `User ID ${subject} not found`),
      'mas_user_missing_without_binding');
    return null;
  }
  requireFact(before.data?.id === subject && before.data.attributes?.username === userId.slice(1, userId.indexOf(':')),
    'mas_user_mismatch');
  return before.data.attributes;
}

async function settleMatrixAccount(mas, synapse, { subject, userId }, before) {
  if (before && !before.deactivated_at) {
    const { data } = await mas(`${masUser(subject)}/deactivate`, { method: 'POST', body: { skip_erase: false } });
    requireFact(data.data?.id === subject && typeof data.data.attributes?.deactivated_at === 'string', 'mas_deactivation_unverified');
  }
  const links = () => masList(mas, 'upstream-oauth-links', { 'filter[user]': subject });
  for (const link of await links()) {
    requireFact(link.attributes?.user_id === subject, 'mas_link_scope_unverified');
    await mas(`/api/admin/v1/upstream-oauth-links/${part(link.id)}`, { method: 'DELETE', accept: [204, 404], json: false });
  }
  requireFact((await links()).length === 0, 'mas_links_remaining');
  const active = { 'filter[status]': 'active' };
  for (const [collection, filter] of [
    ['oauth2-sessions', { ...active, 'filter[user]': subject }],
    ['compat-sessions', { ...active, 'filter[user]': subject }],
    ['personal-sessions', { ...active, 'filter[owner_user]': subject }],
    ['personal-sessions', { ...active, 'filter[actor_user]': subject }],
    ['user-emails', { 'filter[user]': subject }],
  ]) {
    // MAS marks the user deactivated before its job revokes sessions and removes emails.
    if ((await masList(mas, collection, filter)).length > 0) throw new Pending('mas_sessions_or_email_remaining');
  }
  const profilePath = `/_synapse/admin/v2/users/${part(userId)}`;
  let { data: profile } = await synapse(profilePath);
  requireFact(profile.name === userId, 'matrix_user_mismatch');
  if ((!before || before.deactivated_at) && (profile.deactivated !== true || profile.erased !== true)) {
    await synapse(`/_synapse/admin/v1/deactivate/${part(userId)}`, { method: 'POST', body: { erase: true } });
    ({ data: profile } = await synapse(profilePath));
  }
  if (profile.deactivated !== true || profile.erased !== true) throw new Pending('matrix_deactivation_pending');
  requireFact(profile.name === userId && profile.displayname == null && profile.avatar_url == null && arr(profile.threepids).length === 0 &&
    arr(profile.external_ids).length === 0, 'matrix_profile_remaining');
  for (const [path, property] of [[`/_synapse/admin/v2/users/${part(userId)}/devices`, 'devices'], [`${mxUser(userId)}/pushers`, 'pushers']]) {
    requireFact(arr((await synapse(path)).data[property]).length === 0, 'matrix_devices_or_pushers_remaining');
  }
  const { data: account } = await synapse(`${mxUser(userId)}/accountdata`);
  const global = obj(account.account_data?.global);
  const rooms = obj(account.account_data?.rooms);
  // Synapse marks the profile deactivated just before purging account data.
  if (Object.keys(global).length || Object.keys(rooms).length) throw new Pending('matrix_account_data_remaining');
  const remaining = Object.values(await memberships(synapse, userId));
  if (remaining.some(state => ['join', 'invite', 'knock'].includes(state))) throw new Pending('matrix_room_departure_pending');
  const path = `${mxUser(userId)}/media?limit=100`;
  for (let index = 0; index < 1_000; index++) {
    const { data } = await synapse(path);
    const media = arr(data.media);
    if (media.length === 0 && data.total === 0 && data.next_token == null) return;
    const result = await synapse(path, { method: 'DELETE' });
    requireFact(arr(result.data.deleted_media).length > 0, 'matrix_media_delete_unverified');
  }
  throw new Pending('matrix_media_remaining');
}

export function matrixEffect({ mas, synapse, serverName }) {
  return async ({ requestId, scope, saved, save, replay }) => {
    const accounts = arr(scope.accounts);
    requireFact(accounts.length > 0 && accounts.every(({ subject, userId }) => /^[0-9A-HJKMNP-TV-Z]{26}$/u.test(subject) &&
      typeof userId === 'string' && userId.startsWith('@') && userId.slice(userId.indexOf(':') + 1) === serverName) &&
      new Set(accounts.map(account => account.subject)).size === accounts.length &&
      new Set(accounts.map(account => account.userId)).size === accounts.length, 'matrix_accounts_unverified');
    if (saved.accounts) requireFact(JSON.stringify(accounts) === JSON.stringify(saved.accounts), 'matrix_scope_changed');
    const sharedState = obj(scope.sharedState ?? {});
    const users = new Set(accounts.map(account => account.userId));
    // Prove every binding and local account before suspending, redacting or
    // deactivating any of them. A later malformed binding leaves all untouched.
    const checked = await Promise.all(accounts.map(async account => {
      const { userId } = account;
      const masProfile = await readMasBinding(mas, account, saved.bindingsVerified === true);
      const { data: profile } = await synapse(`/_synapse/admin/v2/users/${part(userId)}`);
      requireFact(profile.name === userId && typeof profile.deactivated === 'boolean', 'matrix_user_mismatch');
      return { account, masProfile, profile };
    }));
    if (saved.rooms === undefined || replay) {
      for (const { account: { userId }, profile } of checked) {
        if (profile.deactivated || profile.suspended) continue;
        const { data } = await synapse(`/_synapse/admin/v1/suspend/${part(userId)}`, { method: 'PUT', body: { suspend: true } });
        requireFact(data[`user_${userId}_suspended`] === true, 'matrix_suspension_unverified');
      }
      const captured = await captureMatrixScope(synapse, accounts, sharedState);
      const previousPrivate = (saved.rooms ?? []).filter(entry => entry.purge && !captured.some(room => room.room === entry.room));
      saved.rooms = [...captured, ...previousPrivate];
      saved.accounts = accounts;
      saved.bindingsVerified = true;
      saved.redactions = {};
      save();
    }
    for (const entry of saved.rooms) {
      const disposition = sharedState[entry.room];
      if (entry.purge) {
        requireFact(disposition !== 'preserve', 'matrix_private_room_scope_changed');
        await purgeRoom(synapse, entry, users);
      } else await redactRoom({ synapse, requestId, entry, users, saved, save, disposition });
    }
    for (const { account, masProfile } of checked) await settleMatrixAccount(mas, synapse, account, masProfile);
    for (const entry of saved.rooms) {
      if (!entry.preserved?.length) continue;
      const state = arr((await synapse(`${mxRoom(entry.room)}/state`)).data.state);
      verifyPreservedState(entry, preservedState(state, users, sharedState[entry.room]));
    }
    return true;
  };
}
