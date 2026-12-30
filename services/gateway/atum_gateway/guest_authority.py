"""Service-only guest and peer-bot entitlement adapter. Matrix verification uses native events.

verify(room,event) must fetch the event and current joined members, room join
rule and history visibility using the agent's existing Matrix custody. It returns
sender/members/private only after transport verification. enroll(contact) returns
only the capped guest key (when contact is a UUID) or the calling owner's own
audience_type='owner', purpose='chat' key (when contact is None for peer_bot),
never the other owner's credentials. No guest HTTP caller may supply either.
"""
import inspect
import json
import os

from .audience_turn import receipt_json, turn_id, verified_input_digest


async def _call_enroll(enroll_fn, contact, conn):
    """Thread the active DB connection into enroll() when it accepts `conn`,
    avoiding nested simultaneous pool checkouts while remaining compatible with
    legacy 1-arg enroll callbacks."""
    try:
        params = inspect.signature(enroll_fn).parameters
    except (TypeError, ValueError):
        return await enroll_fn(contact)
    if 'conn' in params or any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values()):
        return await enroll_fn(contact, conn=conn)
    return await enroll_fn(contact)


class _NeedEnroll(Exception):
    pass


class _AudienceRollback(Exception):
    pass


class _PeerBotRollback(Exception):
    pass


class _StrangerRollback(Exception):
    def __init__(self, payload=None):
        super().__init__('stranger_rollback')
        self.payload = payload


class StrangerPublicBioRuntimeRequired(ValueError):
    """Raised fail-closed when a stranger turn arrives without explicit runtime public_bio enforcement."""
    pass


def funded(state, ceiling, *, completed=False):
    # Native settlement's in_flight/unknown describes provider reconciliation,
    # not revocation. Both the confirmed and pending limits must fit the cap.
    if completed:
        # Publication spends no model budget. Exhaustion must not erase a paid result.
        return (ceiling is not None and not state.get('final')
            and state.get('disable_reason') in (None, 'wallet_empty')
            and (not state.get('provider_disabled') or state.get('disable_reason') == 'wallet_empty'))
    return (ceiling is not None and not any(state.get(k) for k in
        ('final', 'provider_disabled', 'disable_reason', 'sent_disabled'))
        and 0 < state.get('applied_limit', 0) <= ceiling
        and state.get('settled', 0) < min(ceiling, state.get('applied_limit', 0))
        and (state.get('sent_limit') is None or 0 < state['sent_limit'] <= ceiling))


def _members_and_invited(proof):
    members = proof.get('members')
    invited = proof.get('invited')
    if not isinstance(members, list) or not isinstance(invited, list):
        return None
    if any(not isinstance(m, str) for m in members) or any(not isinstance(m, str) for m in invited):
        return None
    return set(members), set(invited)


def _peer_bot_members_valid(proof, grant, assistant_mxid):
    if proof.get('private') is not True:
        return False
    parsed = _members_and_invited(proof)
    if parsed is None:
        return False
    actual, invited = parsed
    allowed = {
        grant.get('initiator_mxid'),
        grant.get('peer_mxid'),
        grant.get('initiator_agent_mxid'),
        grant.get('peer_agent_mxid'),
    }
    required = {grant.get('initiator_agent_mxid'), grant.get('peer_agent_mxid')}
    if None in allowed or assistant_mxid not in required:
        return False
    return required <= actual <= allowed and invited <= allowed


class GuestAuthority:
    def __init__(self, connect, verify, enroll, *, owner, agent, assistant_mxid,
                 stranger_public_bio_enforced=False, audience_scopes_enabled=None):
        self.connect, self.verify, self.enroll = connect, verify, enroll
        self.owner, self.agent, self.assistant_mxid = owner, agent, assistant_mxid
        self.stranger_public_bio_enforced = bool(stranger_public_bio_enforced)
        self.audience_scopes_enabled = (
            os.environ.get('ATUM_AUDIENCE_SCOPES_ENABLED') == 'true'
            if audience_scopes_enabled is None
            else bool(audience_scopes_enabled)
        )

    async def classify(self, room):
        with self.connect() as conn:
            row = conn.execute(
                'select atum.peer_bot_room_classify(%s,%s,%s)',
                (self.owner, self.agent, room),
            ).fetchone()
            return bool(row and row[0])

    async def reserve(self, room, sender, event, *, audience_generation=None, host_check=None):
        proof = await self.verify(room, event)
        if proof.get('sender') != sender or proof.get('private') is not True:
            return None
        parsed = _members_and_invited(proof)
        if parsed is None:
            return None
        members, invited = parsed

        # 1. Existing 2-member guest DM path (strictly preserved, now also rejecting outsider invites).
        if members == {sender, self.assistant_mxid} and invited <= {sender, self.assistant_mxid}:
            with self.connect() as conn:
                # Phase 1: short read-only lookup; release tx/row lock BEFORE await _call_enroll.
                with conn.transaction():
                    row = conn.execute('''select id,revision from atum.guest_contact_lock_for_turn(%s,%s,%s,%s)''',
                        (self.owner,self.agent,sender,room)).fetchone()
                    if row and audience_generation is None and self.audience_scopes_enabled and self.stranger_public_bio_enforced:
                        raise ValueError("audience_version_required")
                if row:
                    contact, revision = row
                    input_digest = (verified_input_digest(proof, room, event, sender, self.assistant_mxid)
                                    if audience_generation is not None else None)
                    # External/async enroll runs strictly outside any DB transaction or advisory lock.
                    enrolled = await _call_enroll(self.enroll, str(contact), conn)
                    try:
                        with conn.transaction():
                            if audience_generation is not None:
                                conn.execute("select pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||%s,159))",
                                             (self.owner,))
                                host_check(conn)
                            rechecked = conn.execute('''select id,revision from atum.guest_contact_lock_for_turn(%s,%s,%s,%s)''',
                                (self.owner,self.agent,sender,room)).fetchone()
                            if not rechecked or rechecked != row:
                                return None
                            key_hash = enrolled['key_hash']
                            ceiling = conn.execute('select atum.guest_usage_ceiling(%s,%s,%s,%s)',
                                (self.owner,self.agent,contact,key_hash)).fetchone()[0]
                            meter = conn.execute('''select state from atum_private.hermes_usage_keys
                                where key_hash=%s and payer=%s and agent=%s and audience_type='guest'
                                and audience_scope_id=%s for share''', (key_hash,self.owner,self.agent,contact)).fetchone()
                            if not meter or ceiling is None:
                                return None
                            state = meter[0]
                            # Fresh key synchronization is a coordinator responsibility. Never
                            # admit against an unconfirmed or overly funded provider limit.
                            saved = conn.execute("select state from atum_private.guest_events where agent=%s and room=%s and event=%s and contact=%s and revision=%s",
                                (self.agent,room,event,contact,revision)).fetchone()
                            if not funded(state, ceiling, completed=bool(saved and saved[0] in ('completed','delivered'))):
                                return None
                            conn.execute('''insert into atum_private.guest_events(agent,room,event,contact,revision)
                                values(%s,%s,%s,%s,%s) on conflict do nothing returning event''',
                                (self.agent,room,event,contact,revision)).fetchone()
                            receipt = conn.execute("select state,result,publication from atum_private.guest_events where agent=%s and room=%s and event=%s and contact=%s and revision=%s",
                                (self.agent,room,event,contact,revision)).fetchone()
                            if not receipt: return None
                            grant = dict(enrolled, contact=str(contact), revision=revision, room=room, sender=sender,
                                         event=event, state=receipt[0], answer=receipt[1], publication=receipt[2],
                                         duplicate=receipt[0] == "delivered")
                            if audience_generation is not None:
                                scoped = conn.execute(
                                    "select atum.audience_scope_compile(%s,%s,%s,%s,%s,%s,%s,%s,%s)",
                                    (self.owner, self.agent, room, event, sender, self.assistant_mxid,
                                     audience_generation, key_hash, input_digest),
                                ).fetchone()[0]
                                if scoped and scoped.get("denied") is True:
                                    raise _AudienceRollback()
                                if scoped:
                                    if enrolled["model"] != "openai/gpt-6-luna":
                                        raise ValueError("audience_model_unavailable")
                                    grant.update(scoped)
                                    grant["mode"] = "audience"
                            return grant
                    except _AudienceRollback:
                        return None

                # 1b. 2-member stranger DM path (strict 0604 stranger_pool isolation & public_bio only).
                try:
                    with conn.transaction():
                        if audience_generation is not None and host_check is not None:
                            host_check(conn)
                        srow = conn.execute('select atum.stranger_turn_admit(%s,%s,%s,%s,%s)',
                            (self.owner, self.agent, room, sender, event)).fetchone()
                        if srow and isinstance(srow[0], dict):
                            if not self.stranger_public_bio_enforced:
                                raise StrangerPublicBioRuntimeRequired('stranger_public_bio_runtime_required')
                            admitted = dict(srow[0])
                            status = admitted.get('status')
                            if status in ('pending_approval', 'daily_cap_exceeded') or admitted.get('duplicate'):
                                return admitted
                            if status != 'admitted':
                                return None
                            try:
                                enrolled = await _call_enroll(self.enroll, ('stranger_pool', str(self.agent)), conn)
                            except ValueError:
                                raise _StrangerRollback({
                                    'mode': 'stranger',
                                    'status': 'pool_cap_exceeded',
                                    'session': admitted.get('session'),
                                    'revision': admitted.get('revision'),
                                    'room': room,
                                    'event': event,
                                    'sender': sender,
                                    'owner_name': admitted.get('owner_name'),
                                })
                            key_hash = enrolled['key_hash']
                            ceiling = conn.execute('select atum.stranger_usage_ceiling(%s,%s,%s)',
                                (self.owner, self.agent, key_hash)).fetchone()[0]
                            meter = conn.execute('''select state from atum_private.hermes_usage_keys
                                where key_hash=%s and payer=%s and agent=%s and audience_type='stranger_pool'
                                and audience_scope_id=%s for share''', (key_hash, self.owner, self.agent, self.agent)).fetchone()
                            if not meter or ceiling is None or not funded(
                                meter[0], ceiling, completed=admitted.get('state') in ('completed', 'delivered')
                            ):
                                raise _StrangerRollback({
                                    'mode': 'stranger',
                                    'status': 'pool_cap_exceeded',
                                    'session': admitted.get('session'),
                                    'revision': admitted.get('revision'),
                                    'room': room,
                                    'event': event,
                                    'sender': sender,
                                    'owner_name': admitted.get('owner_name'),
                                })
                            return dict(enrolled, **admitted)
                except _StrangerRollback as rollback:
                    return rollback.payload

        # 2. Cross-owner peer-bot room path (strict 4-member room invariant + each-owner-pays).
        try:
            with self.connect() as conn:
                try:
                    with conn.transaction():
                        row = conn.execute('select atum.peer_bot_turn_admit(%s,%s,%s,%s,%s)',
                            (self.owner, self.agent, room, sender, event)).fetchone()
                        if not row or not row[0]:
                            return None
                        admitted = dict(row[0])
                        if not _peer_bot_members_valid(proof, admitted, self.assistant_mxid):
                            raise _PeerBotRollback()
                        if admitted.get('status') == 'parent_pending':
                            return {
                                'mode': 'peer_bot',
                                'status': 'parent_pending',
                                'retryable': True,
                            }
                        if admitted.get('duplicate'):
                            return admitted
                        raise _NeedEnroll()
                except _NeedEnroll:
                    pass
                enrolled = await _call_enroll(self.enroll, None, conn)
                with conn.transaction():
                    row = conn.execute('select atum.peer_bot_turn_admit(%s,%s,%s,%s,%s)',
                        (self.owner, self.agent, room, sender, event)).fetchone()
                    if not row or not row[0]:
                        return None
                    admitted = dict(row[0])
                    if not _peer_bot_members_valid(proof, admitted, self.assistant_mxid):
                        raise _PeerBotRollback()
                    if admitted.get('status') == 'parent_pending':
                        return {
                            'mode': 'peer_bot',
                            'status': 'parent_pending',
                            'retryable': True,
                        }
                    if admitted.get('duplicate'):
                        return admitted
                    return dict(enrolled, **admitted)
        except _PeerBotRollback:
            return None
        except Exception as exc:
            if getattr(exc, 'sqlstate', None) == 'PT429':
                return None
            raise

    async def audience_progress(self, phase, payload, generation, host_check):
        if phase == "audience_reply_pending":
            with self.connect() as conn, conn.transaction():
                host_check(conn)
                return conn.execute("select atum.audience_reply_pending(%s,%s,%s)",
                                    (self.owner, self.agent, generation)).fetchone()[0]
        grant = payload["grant"]
        turn = turn_id(grant.get("turn"))
        room, event, sender = payload["room"], payload["event"], payload["sender"]
        proof = await self.verify(room, event)
        members = _members_and_invited(proof)
        allowed = {sender, self.assistant_mxid}
        if (proof.get("private") is not True or proof.get("sender") != sender
            or members is None or members[0] != allowed or not members[1] <= allowed):
            if phase == "current":
                return {"current": False}
            raise ValueError("audience_revoked")
        digest = verified_input_digest(proof, room, event, sender, self.assistant_mxid)
        args = (self.owner, self.agent, turn, generation, digest)
        with self.connect() as conn, conn.transaction():
            conn.execute("select pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||%s,159))",
                         (self.owner,))
            host_check(conn)
            if phase == "current":
                return {"current": conn.execute("select atum.audience_turn_check(%s,%s,%s,%s,%s)", args).fetchone()[0]}
            if phase == "running":
                return conn.execute("select atum.audience_turn_running(%s,%s,%s,%s,%s)", args).fetchone()[0]
            if phase == "completed":
                if any(key in payload for key in ("answer", "publication", "intents", "published_event", "done", "published_proof")):
                    raise ValueError("audience_receipt_invalid")
                encoded = receipt_json(payload.get("receipt"), turn, digest)
                return conn.execute("select atum.audience_turn_complete(%s,%s,%s,%s,%s,%s::jsonb)",
                                    (*args, encoded)).fetchone()[0]
            if phase == "delivery_list":
                return conn.execute("select atum.audience_delivery_list(%s,%s,%s,%s,%s)", args).fetchone()[0]
            if phase == "delivery_claim":
                delivery = turn_id(payload.get("delivery"))
                return conn.execute("select atum.audience_delivery_claim(%s,%s,%s,%s,%s,%s)",
                                    (*args, delivery)).fetchone()[0]
        raise ValueError("audience_phase_refused")

    def _proof_valid_for_grant(self, proof, grant):
        if proof.get('private') is not True or proof.get('sender') != grant['sender']:
            return False
        if grant.get('mode') == 'peer_bot':
            return _peer_bot_members_valid(proof, grant, self.assistant_mxid)
        parsed = _members_and_invited(proof)
        if parsed is None:
            return False
        members, invited = parsed
        if members != {grant['sender'], self.assistant_mxid} or not (invited <= {grant['sender'], self.assistant_mxid}):
            return False
        if grant.get('mode') == 'stranger' and not self.stranger_public_bio_enforced:
            raise StrangerPublicBioRuntimeRequired('stranger_public_bio_runtime_required')
        return True

    def _current_on_conn(self, conn, grant, *, completed=False):
        if grant.get('mode') == 'peer_bot':
            if grant.get('key_hash'):
                key_ok = conn.execute("""select exists(select 1 from atum_private.hermes_usage_keys
                    where key_hash=%s and payer=%s and purpose='chat' and audience_type='owner'
                    and (state->>'final')::boolean is not true
                    and (%s or ((state->>'provider_disabled')::boolean is false and state->>'disable_reason' is null)))""",
                    (grant['key_hash'], self.owner, bool(completed))).fetchone()[0]
                if not key_ok:
                    return False
            return bool(conn.execute('select atum.peer_bot_turn_check(%s,%s,%s,%s,%s)',
                (self.owner, self.agent, grant['room'], grant['event'], grant['revision'])).fetchone()[0])

        if grant.get('mode') == 'stranger':
            if grant.get('key_hash'):
                meter = conn.execute('''select state,atum.stranger_usage_ceiling(%s,%s,key_hash)
                    from atum_private.hermes_usage_keys where key_hash=%s and payer=%s and agent=%s
                    and audience_type='stranger_pool' and audience_scope_id=%s''',
                    (self.owner, self.agent, grant['key_hash'], self.owner, self.agent, self.agent)).fetchone()
                if not meter or meter[1] is None:
                    return False
                state, ceiling = meter
                if not funded(state, ceiling, completed=completed):
                    return False
            return bool(conn.execute('select atum.stranger_turn_check(%s,%s,%s,%s,%s)',
                (self.owner, self.agent, grant['room'], grant['event'], grant['revision'])).fetchone()[0])

        if grant.get('key_hash'):
            meter = conn.execute('''select state,atum.guest_usage_ceiling(%s,%s,%s,key_hash)
                from atum_private.hermes_usage_keys where key_hash=%s and payer=%s and agent=%s
                and audience_type='guest' and audience_scope_id=%s''',
                (self.owner,self.agent,grant['contact'],grant['key_hash'],self.owner,self.agent,grant['contact'])).fetchone()
            if not meter or meter[1] is None: return False
            state,ceiling = meter
            saved = conn.execute("select state from atum_private.guest_events where agent=%s and room=%s and event=%s and contact=%s and revision=%s",
                (self.agent,grant['room'],grant['event'],grant['contact'],grant['revision'])).fetchone()
            if not funded(state, ceiling, completed=completed or bool(saved and saved[0] in ('completed','delivered'))): return False
        return bool(conn.execute('''select exists(select 1 from atum_private.guest_contacts
            where id=%s and owner=%s and agent=%s and revision=%s and enabled
            and room=%s and mxid=%s)''', (grant['contact'],self.owner,self.agent,
            grant['revision'],grant['room'],grant['sender'])).fetchone()[0])

    async def current(self, grant, *, completed=False):
        proof = await self.verify(grant['room'], grant['event'])
        if not self._proof_valid_for_grant(proof, grant):
            return False
        with self.connect() as conn:
            return self._current_on_conn(conn, grant, completed=completed)

    async def decline_once(self, room, sender):
        with self.connect() as conn, conn.transaction():
            return bool(conn.execute('''insert into atum_private.guest_declines(agent,room,sender)
                values(%s,%s,%s) on conflict do nothing returning sender''',
                (self.agent,room,sender)).fetchone())

    async def progress(self, grant, phase, answer=None, publication=None, *,
                       published_event=None, done=None, published_proof=None):
        mode = grant.get('mode')
        if mode == 'stranger' and not self.stranger_public_bio_enforced:
            raise StrangerPublicBioRuntimeRequired('stranger_public_bio_runtime_required')

        combined_current = getattr(self.current, '__func__', None) is GuestAuthority.current
        completed_flag = phase in ('completed', 'delivered') if mode in ('peer_bot', 'stranger') else phase == 'completed'
        if combined_current:
            proof = await self.verify(grant['room'], grant['event'])
            if not self._proof_valid_for_grant(proof, grant):
                raise ValueError('peer_bot_revoked' if mode == 'peer_bot' else 'stranger_revoked' if mode == 'stranger' else 'guest_revoked')
        else:
            if not await self.current(grant, completed=completed_flag):
                raise ValueError('peer_bot_revoked' if mode == 'peer_bot' else 'stranger_revoked' if mode == 'stranger' else 'guest_revoked')

        if mode == 'peer_bot':
            pub_event = published_event
            if pub_event is None and isinstance(publication, dict):
                pub_event = publication.get('published_event')
            is_done = done
            if is_done is None and isinstance(publication, dict) and 'done' in publication:
                is_done = bool(publication['done'])
            with self.connect() as conn, conn.transaction():
                if combined_current and not self._current_on_conn(conn, grant, completed=completed_flag):
                    raise ValueError('peer_bot_revoked')
                if phase == 'delivered':
                    if (not isinstance(published_proof, dict)
                            or not isinstance(pub_event, str) or not pub_event.startswith('$')
                            or pub_event == grant.get('event')
                            or published_proof.get('event_id') != pub_event
                            or published_proof.get('room_id') != grant.get('room')
                            or published_proof.get('sender') != self.assistant_mxid
                            or published_proof.get('source_event') != grant.get('event')
                            or not isinstance(published_proof.get('body_sha256'), str)
                            or len(published_proof['body_sha256']) != 64
                            or any(c not in '0123456789abcdef' for c in published_proof['body_sha256'])):
                        raise ValueError('peer_bot_publication_unverified')
                    if (isinstance(publication, dict)
                            and isinstance(publication.get('expected_body_sha256'), str)
                            and published_proof['body_sha256'] != publication['expected_body_sha256']):
                        raise ValueError('peer_bot_publication_unverified')
                row = conn.execute(
                    'select atum.peer_bot_turn_complete(%s,%s,%s,%s,%s,%s,%s,%s::jsonb,%s,%s)',
                    (self.owner, self.agent, grant['room'], grant['event'], grant['revision'],
                     phase, answer, json.dumps(publication) if publication is not None else None,
                     pub_event, is_done),
                ).fetchone()
            return dict(row[0])

        if mode == 'stranger':
            with self.connect() as conn, conn.transaction():
                if combined_current and not self._current_on_conn(conn, grant, completed=completed_flag):
                    raise ValueError('stranger_revoked')
                row = conn.execute(
                    'select atum.stranger_turn_complete(%s,%s,%s,%s,%s,%s,%s,%s::jsonb)',
                    (self.owner, self.agent, grant['room'], grant['event'], grant['revision'],
                     phase, answer, json.dumps(publication) if publication is not None else None),
                ).fetchone()
            return dict(row[0])

        with self.connect() as conn, conn.transaction():
            if combined_current and not self._current_on_conn(conn, grant, completed=completed_flag):
                raise ValueError('guest_revoked')
            args=(self.agent,grant['room'],grant['event'],grant['contact'],grant['revision'])
            row=conn.execute("select state,result,publication,lease_until > clock_timestamp() from atum_private.guest_events where agent=%s and room=%s and event=%s and contact=%s and revision=%s for update",args).fetchone()
            if not row: raise ValueError('guest_event_missing')
            state,result,intent,leased=row
            if phase=='running':
                if state in ('completed','delivered'): return dict(state=state,answer=result,publication=intent)
                if state=='running' and leased: raise ValueError('guest_turn_running')
                conn.execute("update atum_private.guest_events set state='running',lease_until=clock_timestamp()+interval '150 seconds' where agent=%s and room=%s and event=%s and contact=%s and revision=%s",args)
            elif phase=='completed':
                if state not in ('completed','delivered'):
                    if not isinstance(answer,str) or not answer: raise ValueError('guest_result_required')
                    conn.execute("update atum_private.guest_events set state='completed',result=%s,publication=%s::jsonb,lease_until=null where agent=%s and room=%s and event=%s and contact=%s and revision=%s",(answer,json.dumps(publication),*args))
                else: return dict(state=state,answer=result,publication=intent)
            elif phase=='delivered':
                if state not in ('completed','delivered'): raise ValueError('guest_result_missing')
                conn.execute("update atum_private.guest_events set state='delivered' where agent=%s and room=%s and event=%s and contact=%s and revision=%s",args)
            return dict(state=phase,answer=answer,publication=publication)
