import { describe, expect, it, vi } from 'vitest';
import { MatrixAuthorityError, masAuthority, type MasAuthority } from '../matrix-authority';
import { matrixAgentAttribution, matrixGuests } from '../matrix-guests';

const owner = { principal: '00000000-0000-4000-8000-000000000001', issuer: 'https://mas.test/', subject: '01OWNERMAS' };
const agent = '00000000-0000-4000-8000-000000000002';
const contactId = '00000000-0000-4000-8000-000000000003';
const agentMxid = '@agent-0123456789abcdef0123:atumplatform.com';
const ownerMxid = '@alice:atumplatform.com';
const friendMxid = '@bob:atumplatform.com';

const body = { mxid: '@guest:test', room: '!guest:test', enabled: true, monthlyMicroUsd: 1000000 };
const introBody = { mxid: friendMxid, monthlyMicroUsd: 2000000, introMessage: '  Can we meet Friday?  ' };

function request(input: unknown, path = '/guests', method = 'POST') {
  return new Request(`https://api.test${path}`, {
    method,
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(input),
  });
}

describe('owner guest controls', () => {
  it('binds the authenticated principal for enable and revoke', async () => {
    const rpc = vi.fn(async () => ({ id: 'contact' }));
    const handle = matrixGuests(rpc, { open: () => true });
    for (const enabled of [true, false]) {
      expect((await handle(owner, request({ ...body, enabled }), agent)).status).toBe(200);
      expect(rpc).toHaveBeenLastCalledWith('guest_contact_set', {
        p_owner: owner.principal,
        p_agent: agent,
        p_mxid: body.mxid,
        p_room: body.room,
        p_enabled: enabled,
        p_monthly_micro_usd: body.monthlyMicroUsd,
      });
    }
  });

  it('refuses supplied owner authority and invalid budgets', async () => {
    const rpc = vi.fn();
    const handle = matrixGuests(rpc, { open: () => true });
    for (const input of [{ ...body, owner: 'other' }, { ...body, monthlyMicroUsd: 10000001 }, { ...body, enabled: 'true' }])
      expect((await handle(owner, request(input), agent)).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });

  it('lists only the authenticated owner and agent', async () => {
    const rpc = vi.fn(async () => []);
    expect((await matrixGuests(rpc, { open: () => true })(owner, new Request('https://api.test/guests'), agent)).status).toBe(200);
    expect(rpc).toHaveBeenCalledWith('guest_contact_list', { p_owner: owner.principal, p_agent: agent });
  });
});

describe('warm outbound guest intro', () => {
  function baseContext(overrides: Record<string, unknown> = {}) {
    return {
      issuer: owner.issuer,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      ownerMxid,
      ownerDisplayName: 'Alice Nguyen',
      existingRoom: null,
      ...overrides,
    };
  }

  it('fails closed with 503 when ATUM_MATRIX_GUEST_INTRO_ENABLED gate is unset or false (P1-3)', async () => {
    const rpc = vi.fn();
    const guestIntroDelivery = vi.fn();
    for (const introEnabled of [undefined, () => false]) {
      const handle = matrixGuests(rpc, {
        open: () => true,
        ...(introEnabled ? { introEnabled } : {}),
        mas: () => ({ guestIntroDelivery } as unknown as MasAuthority),
      });
      const response = await handle(owner, request(introBody, '/guests/intro'), agent, 'guests-intro');
      expect(response.status).toBe(503);
    }
    expect(rpc).not.toHaveBeenCalled();
    expect(guestIntroDelivery).not.toHaveBeenCalled();
  });

  it('persists guest_contact_bind_intro before sending, prefixes intro server-side, and records intro event', async () => {
    const order: string[] = [];
    const rpc = vi.fn(async (name: string) => {
      order.push(`rpc:${name}`);
      if (name === 'guest_intro_context') return baseContext();
      if (name === 'guest_contact_bind_intro') return { id: contactId, owner: owner.principal, agent, mxid: friendMxid, room: '!intro:atumplatform.com', enabled: true, monthly_micro_usd: 2000000, revision: 1, intro_event: null };
      if (name === 'guest_contact_record_intro') return { id: contactId, owner: owner.principal, agent, mxid: friendMxid, room: '!intro:atumplatform.com', enabled: true, monthly_micro_usd: 2000000, revision: 1, intro_event: '$evt1', intro_sent_at: '2026-12-05T00:00:00Z' };
      throw new Error(`unexpected rpc ${name}`);
    });
    const guestIntroDelivery = vi.fn(async (binding: { beforeSend: (room: string) => Promise<{ room: string; introEvent?: string | null }> }) => {
      order.push('matrix:create+invite');
      const bound = await binding.beforeSend('!intro:atumplatform.com');
      expect(bound).toEqual({ room: '!intro:atumplatform.com', introEvent: null });
      order.push('matrix:send');
      return { room: bound.room, introEventId: '$evt1' };
    });
    const mas = { guestIntroDelivery } as unknown as MasAuthority;
    const handle = matrixGuests(rpc, { open: () => true, introEnabled: () => true, mas: () => mas });

    const response = await handle(owner, request(introBody, '/guests/intro'), agent, 'guests-intro');
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      contact: {
        id: contactId,
        owner: owner.principal,
        agent,
        mxid: friendMxid,
        room: '!intro:atumplatform.com',
        enabled: true,
        monthly_micro_usd: 2000000,
        revision: 1,
        intro_event: '$evt1',
        intro_sent_at: '2026-12-05T00:00:00Z',
      },
      room: '!intro:atumplatform.com',
      introEventId: '$evt1',
    });
    expect(order).toEqual([
      'rpc:guest_intro_context',
      'matrix:create+invite',
      'rpc:guest_contact_bind_intro',
      'matrix:send',
      'rpc:guest_contact_record_intro',
    ]);
    expect(guestIntroDelivery).toHaveBeenCalledWith(expect.objectContaining({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice Nguyen's assistant.\n\nCan we meet Friday?",
    }));
    expect(rpc).toHaveBeenCalledWith('guest_contact_bind_intro', {
      p_owner: owner.principal,
      p_agent: agent,
      p_mxid: friendMxid,
      p_room: '!intro:atumplatform.com',
      p_monthly_micro_usd: 2000000,
    });
    expect(rpc).toHaveBeenCalledWith('guest_contact_record_intro', {
      p_owner: owner.principal,
      p_agent: agent,
      p_contact: contactId,
      p_event: '$evt1',
    });
  });

  it('reuses an existing active guest_contacts room idempotently', async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === 'guest_intro_context') return baseContext({ existingRoom: '!existing:atumplatform.com' });
      if (name === 'guest_contact_bind_intro') return { id: contactId, room: '!existing:atumplatform.com', enabled: true, intro_event: '$prev' };
      if (name === 'guest_contact_record_intro') return { id: contactId, room: '!existing:atumplatform.com', enabled: true, intro_event: '$evt2' };
      throw new Error(`unexpected rpc ${name}`);
    });
    const guestIntroDelivery = vi.fn(async (binding: { beforeSend: (room: string) => Promise<{ room: string; introEvent?: string | null }> }) => {
      const bound = await binding.beforeSend('!existing:atumplatform.com');
      expect(bound).toEqual({ room: '!existing:atumplatform.com', introEvent: '$prev' });
      return { room: bound.room, introEventId: '$evt2' };
    });
    const handle = matrixGuests(rpc, {
      open: () => true,
      introEnabled: () => true,
      mas: () => ({ guestIntroDelivery } as unknown as MasAuthority),
    });

    const response = await handle(owner, request(introBody, '/guests/intro'), agent, 'guests-intro');
    expect(response.status).toBe(200);
    expect(guestIntroDelivery).toHaveBeenCalledWith(expect.objectContaining({
      existingRoom: '!existing:atumplatform.com',
    }));
  });

  it('returns closed 403 invite_denied without enabling billing when AtumInviteGuard rejects', async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === 'guest_intro_context') return baseContext();
      throw new Error(`unexpected rpc ${name}`);
    });
    const guestIntroDelivery = vi.fn(async () => {
      throw new MatrixAuthorityError(403, undefined, undefined, undefined, 'invite_denied');
    });
    const handle = matrixGuests(rpc, {
      open: () => true,
      introEnabled: () => true,
      mas: () => ({ guestIntroDelivery } as unknown as MasAuthority),
    });

    const response = await handle(owner, request(introBody, '/guests/intro'), agent, 'guests-intro');
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: 'matrix_403', details: { reason: 'invite_denied' } });
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(rpc).toHaveBeenCalledWith('guest_intro_context', {
      p_owner: owner.principal,
      p_agent: agent,
      p_mxid: friendMxid,
    });
  });

  it('rejects self, agent/app targets, invalid budgets, and invalid intro messages', async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === 'guest_intro_context') return baseContext();
      throw new Error(`unexpected rpc ${name}`);
    });
    const guestIntroDelivery = vi.fn();
    const handle = matrixGuests(rpc, {
      open: () => true,
      introEnabled: () => true,
      mas: () => ({ guestIntroDelivery } as unknown as MasAuthority),
    });

    const invalidInputs = [
      { ...introBody, mxid: '@agent-0123456789abcdef0123:atumplatform.com' },
      { ...introBody, mxid: '@app-moon:atumplatform.com' },
      { ...introBody, mxid: 'not-a-mxid' },
      { ...introBody, monthlyMicroUsd: 0 },
      { ...introBody, monthlyMicroUsd: 10_000_001 },
      { ...introBody, monthlyMicroUsd: 1.5 },
      { ...introBody, introMessage: '   ' },
      { ...introBody, introMessage: 'a'.repeat(2001) },
      { ...introBody, extra: true },
    ];
    for (const input of invalidInputs) {
      expect((await handle(owner, request(input, '/guests/intro'), agent, 'guests-intro')).status).toBe(400);
    }
    expect(rpc).not.toHaveBeenCalled();

    // Self-target rejected after context lookup.
    expect((await handle(owner, request({ ...introBody, mxid: ownerMxid }, '/guests/intro'), agent, 'guests-intro')).status).toBe(400);
    expect(guestIntroDelivery).not.toHaveBeenCalled();
  });
});

describe('masAuthority.guestIntroDelivery Matrix transport seam', () => {
  function setupMas(
    synapseHandler: (url: URL, init: RequestInit) => Response | Promise<Response>,
    options: { operationBudgetMs?: number } = {},
  ) {
    const masCalls: Array<{ path: string; method: string }> = [];
    const masFetch: typeof fetch = async (input, init) => {
      const url = new URL(String(input));
      const method = init?.method ?? 'GET';
      masCalls.push({ path: url.pathname, method });
      if (url.pathname === '/.well-known/openid-configuration') {
        return new Response(JSON.stringify({
          issuer: 'https://mas.test/',
          token_endpoint: 'https://mas.test/oauth2/token',
          introspection_endpoint: 'https://mas.test/oauth2/introspect',
        }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/oauth2/token') {
        return new Response(JSON.stringify({ access_token: 'op-token', token_type: 'Bearer', expires_in: 60 }), {
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname === '/api/admin/v1/personal-sessions' && method === 'POST') {
        return new Response(JSON.stringify({
          data: { id: '01SESS', attributes: { access_token: 'agent-temp-token' } },
        }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/api/admin/v1/personal-sessions/01SESS/revoke' && method === 'POST') {
        return new Response(JSON.stringify({ data: { id: '01SESS' } }), {
          headers: { 'content-type': 'application/json' },
        });
      }
      return new Response('{}', { status: 404 });
    };
    const synapseCalls: Array<{ path: string; method: string; body: unknown }> = [];
    const synapseFetch: typeof fetch = async (input, init) => {
      const url = new URL(String(input));
      synapseCalls.push({
        path: url.pathname,
        method: init?.method ?? 'GET',
        body: typeof init?.body === 'string' ? JSON.parse(init.body) : undefined,
      });
      return synapseHandler(url, init ?? {});
    };
    const mas = masAuthority({
      issuer: 'https://mas.test/',
      nativeClientId: 'native',
      introspectionClientId: 'reader',
      introspectionClientSecret: 'secret',
      operatorClientId: 'op',
      operatorClientSecret: 'secret',
      adminBaseUrl: 'https://admin.test/',
      profileBaseUrl: 'https://matrix.test/',
    }, {
      pooledFetch: masFetch,
      freshFetch: masFetch,
      synapseFetch,
      ...(options.operationBudgetMs !== undefined ? { operationBudgetMs: options.operationBudgetMs } : {}),
    });
    return { mas, masCalls, synapseCalls };
  }

  it('creates room without invite (history_visibility=invited), invites target, persists beforeSend, sends with deterministic txnId, and revokes MAS session (P1-1, P1-5)', async () => {
    const events: string[] = [];
    const { mas, masCalls, synapseCalls } = setupMas((url) => {
      events.push(url.pathname);
      if (url.pathname === '/_matrix/client/v3/createRoom') {
        return new Response(JSON.stringify({ room_id: '!newroom:atumplatform.com' }), {
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!newroom%3Aatumplatform.com/invite') {
        return new Response(JSON.stringify({}), {
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname.startsWith('/_matrix/client/v3/rooms/!newroom%3Aatumplatform.com/send/m.room.message/')) {
        return new Response(JSON.stringify({ event_id: '$intro123' }), {
          headers: { 'content-type': 'application/json' },
        });
      }
      return new Response('{}', { status: 404 });
    });

    const result = await mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend: async (room) => {
        events.push(`beforeSend:${room}`);
        return { room, introEvent: null };
      },
    });
    expect(result).toEqual({ room: '!newroom:atumplatform.com', introEventId: '$intro123' });
    expect(synapseCalls[0]).toEqual({
      path: '/_matrix/client/v3/createRoom',
      method: 'POST',
      body: {
        visibility: 'private',
        preset: 'private_chat',
        is_direct: true,
        initial_state: [{ type: 'm.room.history_visibility', state_key: '', content: { history_visibility: 'invited' } }],
        power_level_content_override: {
          users: { [agentMxid]: 100, [friendMxid]: 0 },
          invite: 100,
          events_default: 0,
          state_default: 100,
        },
      },
    });
    expect(synapseCalls[1]).toEqual({
      path: '/_matrix/client/v3/rooms/!newroom%3Aatumplatform.com/invite',
      method: 'POST',
      body: { user_id: friendMxid },
    });
    expect(synapseCalls[2]?.method).toBe('PUT');
    expect(synapseCalls[2]?.body).toEqual({ msgtype: 'm.text', body: "I'm Alice's assistant.\n\nHello!" });
    expect(events[0]).toBe('/_matrix/client/v3/createRoom');
    expect(events[1]).toBe('/_matrix/client/v3/rooms/!newroom%3Aatumplatform.com/invite');
    expect(events[2]).toBe('beforeSend:!newroom:atumplatform.com');
    expect(events[3]).toBe(synapseCalls[2]?.path);
    expect(masCalls.some((c) => c.path === '/api/admin/v1/personal-sessions/01SESS/revoke')).toBe(true);

    // Retry against the persisted room ("invited" + "invite") produces the exact same deterministic txnId.
    const firstSendPath = synapseCalls[2]!.path;
    const retry = setupMas((url) => {
      if (url.pathname.endsWith('/state/m.room.join_rules/')) {
        return new Response(JSON.stringify({ join_rule: 'invite' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.endsWith('/state/m.room.history_visibility/')) {
        return new Response(JSON.stringify({ history_visibility: 'invited' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.endsWith('/members')) {
        return new Response(JSON.stringify({
          chunk: [
            { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
            { type: 'm.room.member', state_key: friendMxid, content: { membership: 'invite' } },
          ],
        }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === firstSendPath) {
        return new Response(JSON.stringify({ event_id: '$intro123' }), { headers: { 'content-type': 'application/json' } });
      }
      return new Response('{}', { status: 404 });
    });
    const retryResult = await retry.mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: '!newroom:atumplatform.com',
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend: async (room) => ({ room, introEvent: '$intro123' }),
    });
    expect(retryResult).toEqual({ room: '!newroom:atumplatform.com', introEventId: '$intro123' });
    expect(retry.synapseCalls.find((c) => c.method === 'PUT')?.path).toBe(firstSendPath);
  });

  it('cleans up created room via kick+leave+forget when /invite returns Synapse 403 or throws transport error, and never calls beforeSend (P1-3, P1-5)', async () => {
    const beforeSend = vi.fn();
    const { mas, masCalls, synapseCalls } = setupMas((url) => {
      if (url.pathname === '/_matrix/client/v3/createRoom') {
        return new Response(JSON.stringify({ room_id: '!orphan:atumplatform.com' }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!orphan%3Aatumplatform.com/invite') {
        return new Response(JSON.stringify({ errcode: 'M_FORBIDDEN', error: 'Invite denied' }), {
          status: 403,
          headers: { 'content-type': 'application/json' },
        });
      }
      return new Response('{}', { status: 200, headers: { 'content-type': 'application/json' } });
    });

    await expect(mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend,
    })).rejects.toMatchObject({ status: 403, reason: 'invite_denied' });

    expect(beforeSend).not.toHaveBeenCalled();
    expect(synapseCalls.map((c) => c.path)).toEqual([
      '/_matrix/client/v3/createRoom',
      '/_matrix/client/v3/rooms/!orphan%3Aatumplatform.com/invite',
      '/_matrix/client/v3/rooms/!orphan%3Aatumplatform.com/kick',
      '/_matrix/client/v3/rooms/!orphan%3Aatumplatform.com/leave',
      '/_matrix/client/v3/rooms/!orphan%3Aatumplatform.com/forget',
    ]);
    expect(masCalls.some((c) => c.path === '/api/admin/v1/personal-sessions/01SESS/revoke')).toBe(true);

    // Transport throw / timeout on /invite also cleans up createdRoom and revokes MAS session.
    const timeoutCase = setupMas((url) => {
      if (url.pathname === '/_matrix/client/v3/createRoom') {
        return new Response(JSON.stringify({ room_id: '!timedout:atumplatform.com' }), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!timedout%3Aatumplatform.com/invite') {
        throw new Error('AbortError: timed out');
      }
      return new Response('{}', { status: 200, headers: { 'content-type': 'application/json' } });
    });
    await expect(timeoutCase.mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend,
    })).rejects.toThrow(/timed out/);
    expect(timeoutCase.synapseCalls.map((c) => c.path)).toEqual([
      '/_matrix/client/v3/createRoom',
      '/_matrix/client/v3/rooms/!timedout%3Aatumplatform.com/invite',
      '/_matrix/client/v3/rooms/!timedout%3Aatumplatform.com/kick',
      '/_matrix/client/v3/rooms/!timedout%3Aatumplatform.com/leave',
      '/_matrix/client/v3/rooms/!timedout%3Aatumplatform.com/forget',
    ]);
    expect(timeoutCase.masCalls.some((c) => c.path === '/api/admin/v1/personal-sessions/01SESS/revoke')).toBe(true);
  });

  it('handles concurrent first-attempt loser by cleaning up loser room, verifying winner, and avoiding duplicate sends (P1-3)', async () => {
    const winnerRoom = '!winner:atumplatform.com';
    const loserRoom = '!loser:atumplatform.com';
    const makeWinnerMock = (sendEventId: string) => setupMas((url) => {
      if (url.pathname === '/_matrix/client/v3/createRoom') {
        return new Response(JSON.stringify({ room_id: loserRoom }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/invite') {
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.startsWith('/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/')) {
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!winner%3Aatumplatform.com/state/m.room.join_rules/') {
        return new Response(JSON.stringify({ join_rule: 'invite' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!winner%3Aatumplatform.com/state/m.room.history_visibility/') {
        return new Response(JSON.stringify({ history_visibility: 'invited' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!winner%3Aatumplatform.com/members') {
        return new Response(JSON.stringify({
          chunk: [
            { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
            { type: 'm.room.member', state_key: friendMxid, content: { membership: 'invite' } },
          ],
        }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.startsWith('/_matrix/client/v3/rooms/!winner%3Aatumplatform.com/send/m.room.message/')) {
        return new Response(JSON.stringify({ event_id: sendEventId }), { headers: { 'content-type': 'application/json' } });
      }
      return new Response('{}', { status: 404 });
    });

    // Case A: Winner already recorded intro_event -> loser cleans up loserRoom, verifies winnerRoom, returns introEvent without re-sending.
    const recorded = makeWinnerMock('$should_not_send');
    const resRecorded = await recorded.mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend: async () => ({ room: winnerRoom, introEvent: '$winner_evt' }),
    });
    expect(resRecorded).toEqual({ room: winnerRoom, introEventId: '$winner_evt' });
    expect(recorded.synapseCalls.filter((c) => c.path.includes('!loser')).map((c) => c.path)).toEqual([
      '/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/invite',
      '/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/kick',
      '/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/leave',
      '/_matrix/client/v3/rooms/!loser%3Aatumplatform.com/forget',
    ]);
    expect(recorded.synapseCalls.some((c) => c.method === 'PUT')).toBe(false);
    expect(recorded.synapseCalls.some((c) => c.path.includes('!winner') && (c.path.endsWith('/leave') || c.path.endsWith('/forget')))).toBe(false);

    // Case B: Winner has not yet recorded intro_event -> loser cleans up loserRoom, verifies winnerRoom, sends to winnerRoom.
    const unrecorded = makeWinnerMock('$winner_sent_by_retry');
    const resSent = await unrecorded.mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend: async () => ({ room: winnerRoom, introEvent: null }),
    });
    expect(resSent).toEqual({ room: winnerRoom, introEventId: '$winner_sent_by_retry' });
    expect(unrecorded.synapseCalls.filter((c) => c.method === 'PUT').map((c) => c.path)[0]).toContain('!winner%3Aatumplatform.com');
  });

  it('verifies existing room audience and history visibility matching membership ("joined"+"invite" rejected; "invited"+"invite" and "joined"+"join" allowed) (P1-2, P1-4)', async () => {
    const validJoined = setupMas((url) => {
      if (url.pathname.endsWith('/state/m.room.join_rules/')) {
        return new Response(JSON.stringify({ join_rule: 'invite' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.endsWith('/state/m.room.history_visibility/')) {
        return new Response(JSON.stringify({ history_visibility: 'joined' }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.endsWith('/members')) {
        return new Response(JSON.stringify({
          chunk: [
            { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
            { type: 'm.room.member', state_key: friendMxid, content: { membership: 'join' } },
          ],
        }), { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.startsWith('/_matrix/client/v3/rooms/!reused%3Aatumplatform.com/send/m.room.message/')) {
        return new Response(JSON.stringify({ event_id: '$reused1' }), { headers: { 'content-type': 'application/json' } });
      }
      return new Response('{}', { status: 404 });
    });

    const result = await validJoined.mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: '!reused:atumplatform.com',
      messageBody: "I'm Alice's assistant.\n\nChecking in!",
      beforeSend: async (room) => ({ room, introEvent: null }),
    });
    expect(result).toEqual({ room: '!reused:atumplatform.com', introEventId: '$reused1' });
    expect(validJoined.synapseCalls.some((c) => c.path === '/_matrix/client/v3/createRoom')).toBe(false);

    // Mismatched audiences or visibility-vs-membership must fail closed without calling beforeSend or sending.
    const badCases = [
      {
        label: 'joined visibility while guest is still only invited (P1-2)',
        join_rule: 'invite',
        history_visibility: 'joined',
        chunk: [
          { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: friendMxid, content: { membership: 'invite' } },
        ],
      },
      {
        label: '3rd member (owner) present',
        join_rule: 'invite',
        history_visibility: 'invited',
        chunk: [
          { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: friendMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: ownerMxid, content: { membership: 'join' } },
        ],
      },
      {
        label: 'non-invite join rule',
        join_rule: 'public',
        history_visibility: 'invited',
        chunk: [
          { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: friendMxid, content: { membership: 'join' } },
        ],
      },
      {
        label: 'shared history visibility',
        join_rule: 'invite',
        history_visibility: 'shared',
        chunk: [
          { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: friendMxid, content: { membership: 'join' } },
        ],
      },
      {
        label: 'guest left room',
        join_rule: 'invite',
        history_visibility: 'invited',
        chunk: [
          { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
          { type: 'm.room.member', state_key: friendMxid, content: { membership: 'leave' } },
        ],
      },
    ];
    for (const c of badCases) {
      const beforeSend = vi.fn();
      const bad = setupMas((url) => {
        if (url.pathname.endsWith('/state/m.room.join_rules/')) {
          return new Response(JSON.stringify({ join_rule: c.join_rule }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/state/m.room.history_visibility/')) {
          return new Response(JSON.stringify({ history_visibility: c.history_visibility }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/members')) {
          return new Response(JSON.stringify({ chunk: c.chunk }), { headers: { 'content-type': 'application/json' } });
        }
        return new Response('{}', { status: 404 });
      });
      await expect(bad.mas.guestIntroDelivery!({
        agentPrincipal: agent,
        agentMasUser: '01AGENTMAS',
        agentMxid,
        guestMxid: friendMxid,
        existingRoom: '!tampered:atumplatform.com',
        messageBody: "I'm Alice's assistant.\n\nHello!",
        beforeSend,
      })).rejects.toMatchObject({ status: 403, reason: 'room_audience_invalid' });
      expect(beforeSend).not.toHaveBeenCalled();
      expect(bad.synapseCalls.some((call) => call.method === 'PUT')).toBe(false);
      expect(bad.masCalls.some((call) => call.path === '/api/admin/v1/personal-sessions/01SESS/revoke')).toBe(true);
    }
  });

  it('revokes temporary MAS session with an independent bounded budget even after a slow Matrix call (P2-2)', async () => {
    const { mas, masCalls } = setupMas(async (url) => {
      if (url.pathname === '/_matrix/client/v3/createRoom') {
        await new Promise((resolve) => setTimeout(resolve, 80));
        return new Response(JSON.stringify({ room_id: '!slow:atumplatform.com' }), {
          headers: { 'content-type': 'application/json' },
        });
      }
      if (url.pathname === '/_matrix/client/v3/rooms/!slow%3Aatumplatform.com/invite') {
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      }
      if (url.pathname.startsWith('/_matrix/client/v3/rooms/!slow%3Aatumplatform.com/send/m.room.message/')) {
        return new Response(JSON.stringify({ event_id: '$slow1' }), { headers: { 'content-type': 'application/json' } });
      }
      return new Response('{}', { status: 404 });
    }, { operationBudgetMs: 50 });

    const result = await mas.guestIntroDelivery!({
      agentPrincipal: agent,
      agentMasUser: '01AGENTMAS',
      agentMxid,
      guestMxid: friendMxid,
      existingRoom: null,
      messageBody: "I'm Alice's assistant.\n\nHello!",
      beforeSend: async (room) => ({ room, introEvent: null }),
    });
    expect(result).toEqual({ room: '!slow:atumplatform.com', introEventId: '$slow1' });
    expect(masCalls.some((c) => c.path === '/api/admin/v1/personal-sessions/01SESS/revoke')).toBe(true);
  });

  it('cleans up post-bind rooms only on confirmed 4xx DB rejection through matrixGuests + masAuthority (R3 P1-2)', async () => {
    const room1 = '!boundroom:atumplatform.com';
    const contactId = '55555555-5555-4555-8555-555555555555';

    // 1. In-flight DB bind + dropped response (committedRoom is still null while Request 1 runs and
    //    returns 503) -> NO kick/leave/forget cleanup -> in-flight tx commits -> exact retry reads
    //    existingRoom === room1, verifies room1, and succeeds 200 OK.
    {
      let committedRoom: string | null = null;
      let dropFirstBind = true;
      let cleanedUp = false;
      const { mas, synapseCalls } = setupMas((url) => {
        if (url.pathname === '/_matrix/client/v3/createRoom') {
          return new Response(JSON.stringify({ room_id: room1 }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname === '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/invite') {
          return new Response('{}', { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/kick') || url.pathname.endsWith('/leave') || url.pathname.endsWith('/forget')) {
          cleanedUp = true;
          return new Response('{}', { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname === '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/state/m.room.join_rules/') {
          return new Response(JSON.stringify({ join_rule: 'invite' }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname === '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/state/m.room.history_visibility/') {
          return new Response(JSON.stringify({ history_visibility: 'invited' }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname === '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/members') {
          return new Response(JSON.stringify({
            chunk: cleanedUp
              ? [{ type: 'm.room.member', state_key: agentMxid, content: { membership: 'leave' } }]
              : [
                { type: 'm.room.member', state_key: agentMxid, content: { membership: 'join' } },
                { type: 'm.room.member', state_key: friendMxid, content: { membership: 'invite' } },
              ],
          }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.startsWith('/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/send/m.room.message/')) {
          return new Response(JSON.stringify({ event_id: '$recovered1' }), { headers: { 'content-type': 'application/json' } });
        }
        return new Response('{}', { status: 404 });
      });

      const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
        if (name === 'guest_intro_context') {
          return {
            issuer: owner.issuer,
            agentMasUser: '01AGENTMAS',
            agentMxid,
            ownerMxid,
            ownerDisplayName: 'Alice',
            existingRoom: committedRoom,
          };
        }
        if (name === 'guest_contact_bind_intro') {
          if (dropFirstBind) {
            dropFirstBind = false;
            throw new Error('ECONNRESET: lost DB response while bind tx in flight');
          }
          committedRoom = args.p_room as string;
          return { id: contactId, room: committedRoom, intro_event: null };
        }
        if (name === 'guest_contact_record_intro') {
          return { id: contactId, room: committedRoom, intro_event: args.p_event };
        }
        throw new Error(`unexpected rpc ${name}`);
      });

      const handle = matrixGuests(rpc, { open: () => true, introEnabled: () => true, mas: () => mas });
      const first = await handle(owner, request({
        mxid: friendMxid,
        monthlyMicroUsd: 2_000_000,
        introMessage: 'Hi Bob!',
      }), agent, 'guests-intro');
      expect(first.status).toBe(503);
      expect(cleanedUp).toBe(false);
      expect(synapseCalls.some((c) => c.path.endsWith('/kick') || c.path.endsWith('/leave') || c.path.endsWith('/forget'))).toBe(false);

      // Simulate the in-flight DB transaction committing after Request 1 dropped its connection.
      committedRoom = room1;

      const retry = await handle(owner, request({
        mxid: friendMxid,
        monthlyMicroUsd: 2_000_000,
        introMessage: 'Hi Bob!',
      }), agent, 'guests-intro');
      expect(retry.status).toBe(200);
      expect(await retry.json()).toEqual({
        contact: { id: contactId, room: room1, intro_event: '$recovered1' },
        room: room1,
        introEventId: '$recovered1',
      });
    }

    // 2. Confirmed DB 4xx rejection (MatrixAuthorityError 403 for matrix_denied) ->
    //    returns 403 AND cleanupRoom (kick + leave + forget) IS called immediately.
    {
      const { mas, synapseCalls } = setupMas((url) => {
        if (url.pathname === '/_matrix/client/v3/createRoom') {
          return new Response(JSON.stringify({ room_id: room1 }), { headers: { 'content-type': 'application/json' } });
        }
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      });
      const rpc = vi.fn(async (name: string) => {
        if (name === 'guest_intro_context') {
          return { issuer: owner.issuer, agentMasUser: '01AGENTMAS', agentMxid, ownerMxid, ownerDisplayName: 'Alice', existingRoom: null };
        }
        if (name === 'guest_contact_bind_intro') {
          throw new MatrixAuthorityError(403);
        }
        throw new Error(`unexpected rpc ${name}`);
      });
      const handle = matrixGuests(rpc, { open: () => true, introEnabled: () => true, mas: () => mas });
      const res = await handle(owner, request({
        mxid: friendMxid,
        monthlyMicroUsd: 2_000_000,
        introMessage: 'Hi Bob!',
      }), agent, 'guests-intro');
      expect(res.status).toBe(403);
      expect(synapseCalls.map((c) => c.path)).toEqual([
        '/_matrix/client/v3/createRoom',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/invite',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/kick',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/leave',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/forget',
      ]);
    }

    // 3. Uncertain DB 503 (MatrixAuthorityError 503 / store_unavailable) ->
    //    returns 503 AND cleanupRoom is NOT called.
    {
      const { mas, synapseCalls } = setupMas((url) => {
        if (url.pathname === '/_matrix/client/v3/createRoom') {
          return new Response(JSON.stringify({ room_id: room1 }), { headers: { 'content-type': 'application/json' } });
        }
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      });
      const rpc = vi.fn(async (name: string) => {
        if (name === 'guest_intro_context') {
          return { issuer: owner.issuer, agentMasUser: '01AGENTMAS', agentMxid, ownerMxid, ownerDisplayName: 'Alice', existingRoom: null };
        }
        if (name === 'guest_contact_bind_intro') {
          throw new MatrixAuthorityError(503, undefined, undefined, undefined, 'store_unavailable');
        }
        throw new Error(`unexpected rpc ${name}`);
      });
      const handle = matrixGuests(rpc, { open: () => true, introEnabled: () => true, mas: () => mas });
      const res = await handle(owner, request({
        mxid: friendMxid,
        monthlyMicroUsd: 2_000_000,
        introMessage: 'Hi Bob!',
      }), agent, 'guests-intro');
      expect(res.status).toBe(503);
      expect(synapseCalls.some((c) => c.path.endsWith('/kick') || c.path.endsWith('/leave') || c.path.endsWith('/forget'))).toBe(false);
    }

    // 4. Pre-bind /invite transport error (bindAttempted === false) ->
    //    cleanupRoom (kick + leave + forget) IS called immediately.
    {
      const { mas, synapseCalls } = setupMas((url) => {
        if (url.pathname === '/_matrix/client/v3/createRoom') {
          return new Response(JSON.stringify({ room_id: room1 }), { headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname === '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/invite') {
          throw new Error('network timeout on invite');
        }
        return new Response('{}', { headers: { 'content-type': 'application/json' } });
      });
      let contextCalls = 0;
      const rpc = vi.fn(async (name: string) => {
        if (name === 'guest_intro_context') {
          contextCalls++;
          return { issuer: owner.issuer, agentMasUser: '01AGENTMAS', agentMxid, ownerMxid, ownerDisplayName: 'Alice', existingRoom: null };
        }
        throw new Error(`unexpected rpc ${name}`);
      });
      const handle = matrixGuests(rpc, { open: () => true, introEnabled: () => true, mas: () => mas });
      const res = await handle(owner, request({
        mxid: friendMxid,
        monthlyMicroUsd: 2_000_000,
        introMessage: 'Hi Bob!',
      }), agent, 'guests-intro');
      expect(res.status).toBe(503);
      expect(contextCalls).toBe(1);
      expect(synapseCalls.map((c) => c.path)).toEqual([
        '/_matrix/client/v3/createRoom',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/invite',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/kick',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/leave',
        '/_matrix/client/v3/rooms/!boundroom%3Aatumplatform.com/forget',
      ]);
    }
  });
});

describe('zero-enumeration assistant attribution', () => {
  const validAgent2 = '@agent-fedcba9876543210fedc:atumplatform.com';

  it('rate-limits, deduplicates, and returns verified attribution map', async () => {
    const agents = {
      [agentMxid]: {
        ownerMxid,
        ownerDisplayName: 'Alice Nguyen',
        assistantDisplayName: 'Atom',
        kind: 'assistant',
      },
    };
    const rpc = vi.fn(async (name: string) => {
      if (name === 'check_rate_limit') return [{ allowed: true, retry_after_seconds: 0 }];
      if (name === 'matrix_agent_owner_attribution') return agents;
      throw new Error(`unexpected rpc ${name}`);
    });
    const handle = matrixAgentAttribution(rpc);

    const response = await handle(owner, request({ mxids: [agentMxid, agentMxid, validAgent2] }, '/agents/attribution'));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ agents });
    expect(rpc).toHaveBeenCalledWith('check_rate_limit', {
      bucket_key: `agent-attribution:${owner.principal}`,
      limit_count: 60,
      window_seconds: 60,
    });
    expect(rpc).toHaveBeenCalledWith('matrix_agent_owner_attribution', {
      p_caller: owner.principal,
      p_mxids: [agentMxid, validAgent2],
    });
  });

  it('returns empty agents map when caller has no attribution visibility (zero enumeration)', async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === 'check_rate_limit') return { allowed: true };
      if (name === 'matrix_agent_owner_attribution') return {};
      throw new Error(`unexpected rpc ${name}`);
    });
    const response = await matrixAgentAttribution(rpc)(owner, request({ mxids: [agentMxid] }, '/agents/attribution'));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ agents: {} });
  });

  it('returns 429 with Retry-After when rate limit is exceeded', async () => {
    const rpc = vi.fn(async (name: string) => {
      if (name === 'check_rate_limit') return [{ allowed: false, retry_after_seconds: 17 }];
      throw new Error(`unexpected rpc ${name}`);
    });
    const response = await matrixAgentAttribution(rpc)(owner, request({ mxids: [agentMxid] }, '/agents/attribution'));
    expect(response.status).toBe(429);
    expect(response.headers.get('Retry-After')).toBe('17');
    expect(await response.json()).toEqual({ error: 'matrix_429', details: { reason: 'rate_limited' } });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it('rejects empty, oversized, non-agent, and malformed mxids before touching DB', async () => {
    const rpc = vi.fn();
    const handle = matrixAgentAttribution(rpc);
    const tooMany = Array.from({ length: 21 }, (_, i) => `@agent-${i.toString(16).padStart(20, '0')}:atumplatform.com`);

    for (const input of [
      { mxids: [] },
      { mxids: tooMany },
      { mxids: ['@alice:atumplatform.com'] },
      { mxids: ['@app-moon:atumplatform.com'] },
      { mxids: ['@agent-short:atumplatform.com'] },
      { mxids: [agentMxid], extra: 1 },
      { other: [agentMxid] },
    ]) {
      expect((await handle(owner, request(input, '/agents/attribution'))).status).toBe(400);
    }
    expect((await handle(owner, new Request('https://api.test/agents/attribution', { method: 'GET' }))).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });
});
