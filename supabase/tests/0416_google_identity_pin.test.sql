begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(37);
\ir ../../scripts/cloud-file-test-fixture.sql
-- 0416: the Google account an owner connected is pinned. Sections: A schema and privileges, B first connect pins,
-- C the same account reconnects, D a different account is refused and nothing changes (the reproduced attack),
-- E malformed pins and the order-safe legacy payload, F disconnect releases the pin, G an unconfirmed revoke keeps it.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

select set_config('g.cipher','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),true);
select set_config('g.cipher2','v1.'||repeat('D',16)||'.'||repeat('E',22)||'.'||repeat('F',32),true);
select set_config('g.scopes',array_to_json(array[
  'openid','https://www.googleapis.com/auth/userinfo.email',
  'https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events',
  'https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify',
  'https://www.googleapis.com/auth/calendar',
  'https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly',
  'https://www.googleapis.com/auth/spreadsheets',
  'https://www.googleapis.com/auth/documents'])::text,true);

-- One full callback: begin, take, then finish with the given `connected` body (or the refused body).
create function pg_temp.id(n integer) returns text language sql as $$
  select '41600000-0000-4000-8000-'||lpad(n::text,12,'0') $$;
create function pg_temp.callback(n integer,p_body jsonb) returns jsonb language plpgsql as $$
begin
  perform atum.google_connection_begin(current_setting('f.owner')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','requestId',pg_temp.id(n+500),'operationId',pg_temp.id(n),
    'returnTo','desktop','stateHash',repeat(to_hex(n%16),64),
    'verifierCiphertext',current_setting('g.cipher'),'keyVersion',1));
  perform atum.google_connection_callback_take(repeat(to_hex(n%16),64));
  return atum.google_connection_callback_finish(pg_temp.id(n)::uuid,p_body);
end $$;
create function pg_temp.connected(p_cipher text,p_pin jsonb) returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.google-connection/1','state','connected',
    'refreshCiphertext',p_cipher,'keyVersion',1,'scopes',current_setting('g.scopes')::jsonb)||p_pin $$;
create function pg_temp.status() returns jsonb language sql as $$
  select atum.google_connection_status(current_setting('f.owner')::uuid) $$;

-- ══ A. Schema and privileges ═════════════════════════════════════════════════════════════════════
select ok((select count(*)=2 from information_schema.columns where table_schema='atum_private'
    and table_name='google_connections' and column_name in ('google_sub','google_email')),
  'the connection row has the pinned account columns');
select ok(not has_table_privilege('service_role','atum_private.google_connections','SELECT')
    and not has_table_privilege('authenticated','atum_private.google_connections','SELECT')
    and has_function_privilege('service_role','atum.google_connection_callback_finish(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.google_connection_callback_finish(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('anon','atum.google_connection_status(uuid)','EXECUTE'),
  'the pin is private custody: replaced functions keep their privileges, the table stays unreadable to API roles');

-- A pre-0416 legacy grant can still be replaced by an older Shell while genuinely unpinned.
select is(pg_temp.callback(12,pg_temp.connected(current_setting('g.cipher'),'{}'))->>'state','connected',
  'a legacy first connect remains accepted for an unpinned owner');
select is(pg_temp.callback(13,pg_temp.connected(current_setting('g.cipher2'),'{}'))->>'state','connected',
  'an existing unpinned grant still accepts a legacy replacement');
delete from atum_private.google_connections where owner=current_setting('f.owner')::uuid;
delete from atum_private.google_oauth_operations where operation in (pg_temp.id(12)::uuid,pg_temp.id(13)::uuid);

-- ══ B. The first successful connect pins the consenting account ═════════════════════════════════
select is(pg_temp.callback(1,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"1001","googleEmail":"Owner@Example.com"}'))->>'state','connected',
  'the first connect, carrying the verified id_token identity, activates the grant');
select is((select google_sub||'|'||google_email from atum_private.google_connections
    where owner=current_setting('f.owner')::uuid),'1001|owner@example.com',
  'it stores the Google subject and the email, lower-cased');
select is(pg_temp.status()->>'googleEmail','owner@example.com','status returns the pinned email to its owner');
select ok(not (pg_temp.status() ? 'refusal'),'and carries no refusal');
select is((select revision from atum_private.google_connections where owner=current_setting('f.owner')::uuid),1::bigint,
  'the grant is at revision 1');

-- ══ C. The same Google account may reconnect ═════════════════════════════════════════════════════
select is(pg_temp.callback(2,pg_temp.connected(current_setting('g.cipher2'),
    '{"googleSub":"1001","googleEmail":"owner@example.com"}'))->>'state','connected',
  'a reconnect by the same Google account is accepted');
select ok((select revision=2 and refresh_ciphertext=current_setting('g.cipher2') and google_sub='1001'
    from atum_private.google_connections where owner=current_setting('f.owner')::uuid),
  'it replaces the grant and keeps the pin');

-- ══ D. A different Google account is refused; the grant is untouched ════════════════════════════
select is(pg_temp.callback(3,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"2002","googleEmail":"attacker@example.net"}')),
  jsonb_build_object('profile','atum.google-connection/1','state','refused','operationId',pg_temp.id(3),
    'reason','google_account_mismatch'),
  'a callback for a different Google subject is refused with the closed reason google_account_mismatch');
select ok((select revision=2 and state='ready' and refresh_ciphertext=current_setting('g.cipher2')
      and google_sub='1001' and google_email='owner@example.com'
    from atum_private.google_connections where owner=current_setting('f.owner')::uuid),
  'the existing grant, its revision and its pin are exactly as they were');
select ok((select state='refused' and reason='google_account_mismatch' and verifier_ciphertext is null
    from atum_private.google_oauth_operations where operation=pg_temp.id(3)::uuid),
  'the operation is closed as refused and its verifier is discarded');
select is(pg_temp.status()->>'refusal','google_account_mismatch','status shows the refusal of the newest attempt');
select is(pg_temp.status()->>'googleEmail','owner@example.com','and still names the account that is connected');
select is(atum.google_connection_callback_take(repeat('3',64))->>'reason','google_account_mismatch',
  'replaying the same state returns the same refusal and never exchanges again');
-- The next successful attempt makes the refusal stale.
select is(pg_temp.callback(4,pg_temp.connected(current_setting('g.cipher2'),
    '{"googleSub":"1001","googleEmail":"owner@example.com"}'))->>'state','connected',
  'the owner''s own account can connect again after a refusal');
select ok(not (pg_temp.status() ? 'refusal'),'and the refusal no longer shows');
select ok(pg_temp.callback(5,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"2002","googleEmail":"attacker@example.net"}'))->>'reason'='google_account_mismatch'
    and pg_temp.status()->>'refusal'='google_account_mismatch',
  'a second foreign attempt is refused the same way');
update atum_private.google_oauth_operations set updated_at=clock_timestamp()-interval '16 minutes'
  where operation=pg_temp.id(5)::uuid;
select ok(not (pg_temp.status() ? 'refusal'),'a refusal older than fifteen minutes is not shown');
select is(pg_temp.callback(6,jsonb_build_object('profile','atum.google-connection/1','state','refused',
    'reason','google_account_mismatch'))->>'reason','google_account_mismatch',
  'Shell may record the mismatch reason directly on an exchanging operation');

-- ══ E. Malformed pins and the order-safe legacy payload ═════════════════════════════════════════
select is(pg_temp.err(format($q$select pg_temp.callback(7,%L::jsonb)$q$,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"1001"}'))),'P0001:matrix_invalid','a pin carrying only the subject is refused as invalid');
select is(pg_temp.err(format($q$select pg_temp.callback(8,%L::jsonb)$q$,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"1001","googleEmail":"not-an-email"}'))),'P0001:matrix_invalid','and so is an email that is not an address');
select is(pg_temp.err(format($q$select pg_temp.callback(9,%L::jsonb)$q$,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"10 01","googleEmail":"a@b.c"}'))),'P0001:matrix_invalid','and a subject with whitespace');
create temporary table before_legacy on commit drop as
  select to_jsonb(c) row_json from atum_private.google_connections c where owner=current_setting('f.owner')::uuid;
create temporary table legacy_refused on commit drop as
  select pg_temp.callback(10,pg_temp.connected(current_setting('g.cipher'),'{}')) r;
select ok((select r->>'state'='refused' and r->>'reason'='invalid' from legacy_refused),
  'an older Shell cannot replace a pinned grant without the Google identity');
select ok((select to_jsonb(c)=(select row_json from before_legacy)
    and c.refresh_ciphertext=current_setting('g.cipher2')
    from atum_private.google_connections c where owner=current_setting('f.owner')::uuid),
  'the entire pinned row, including ciphertext and revision, is unchanged');
select ok((select state='refused' and reason='invalid' and verifier_ciphertext is null
    from atum_private.google_oauth_operations where operation=pg_temp.id(10)::uuid),
  'the legacy operation is consumed with a closed refusal and its verifier cleared');
select is(atum.google_connection_callback_finish(pg_temp.id(10)::uuid,
    pg_temp.connected(current_setting('g.cipher'),'{}')),(select r from legacy_refused),
  'repeating an identity-free finish returns the same refusal');
select alike(pg_temp.err($q$update atum_private.google_connections set google_email=null
    where owner=current_setting('f.owner')::uuid$q$),'23514:%google_connections_pin_shape%',
  'the database refuses a half pin (subject without email)');

-- ══ F. A confirmed disconnect releases the pin ═══════════════════════════════════════════════════
create temporary table disconnecting on commit drop as select atum.google_connection_disconnect_begin(
  current_setting('f.owner')::uuid,jsonb_build_object('profile','atum.google-connection/1',
    'requestId',pg_temp.id(900),'expectedRevision',(select revision from atum_private.google_connections
      where owner=current_setting('f.owner')::uuid))) r;
select is(pg_temp.status()->>'googleEmail','owner@example.com','while the revoke is in flight the pin still stands');
create temporary table disconnected on commit drop as select atum.google_connection_disconnect_finish(
  current_setting('f.owner')::uuid,(select (r->>'operationId')::uuid from disconnecting),'confirmed') r;
select ok((select r->>'state'='disconnected' and not (r ? 'googleEmail') and not (r ? 'refusal') from disconnected),
  'a confirmed disconnect reports disconnected and no account');
select ok((select google_sub is null and google_email is null from atum_private.google_connections
    where owner=current_setting('f.owner')::uuid),'and clears the pin');
select alike(pg_temp.err($q$update atum_private.google_connections set google_sub='1',google_email='a@b.c'
    where owner=current_setting('f.owner')::uuid$q$),'23514:%pin_only_when_connected%',
  'a disconnected account can never carry a pin');
select is(pg_temp.callback(11,pg_temp.connected(current_setting('g.cipher'),
    '{"googleSub":"2002","googleEmail":"other@example.org"}'))->>'state','connected',
  'after a disconnect the owner may deliberately connect a different Google account');
select is(pg_temp.status()->>'googleEmail','other@example.org','which becomes the new pin');

-- ══ G. An unconfirmed revoke keeps the pin ═══════════════════════════════════════════════════════
create temporary table disconnecting2 on commit drop as select atum.google_connection_disconnect_begin(
  current_setting('f.owner')::uuid,jsonb_build_object('profile','atum.google-connection/1',
    'requestId',pg_temp.id(901),'expectedRevision',(select revision from atum_private.google_connections
      where owner=current_setting('f.owner')::uuid))) r;
create temporary table unknown on commit drop as select atum.google_connection_disconnect_finish(
  current_setting('f.owner')::uuid,(select (r->>'operationId')::uuid from disconnecting2),'unknown') r;
select ok((select r->>'state'='attention' and r->>'googleEmail'='other@example.org' from unknown),
  'when Google''s revoke is unconfirmed the account stays in attention and keeps its pin and email');

select * from finish();
rollback;
