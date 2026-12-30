-- 0656. Opt-in, single-attempt refresh hints. PG17 pins from a clean replay through 0655:
-- select encode(sha256(convert_to(pg_get_functiondef('<signature>'::regprocedure),'UTF8')),'hex');
begin;

alter table atum_private.bot_panel_bindings
  add column link_report_revision bigint,
  add column last_report_seq bigint check (last_report_seq between 1 and 9007199254740991),
  add column last_report_id text check (last_report_id ~ '^[A-Za-z0-9_-]{16,64}$'),
  add column last_report_state text check (last_report_state in ('linked','unlinked')),
  add column last_report_revision bigint;

create table atum_private.bot_api_chip_refresh_state (
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  chat_id bigint not null check (chat_id between 1 and 4503599627370495),
  last_enqueued_at timestamptz not null,
  last_reason text not null check (last_reason in ('expired','empty','never_set')),
  last_revision bigint not null check (last_revision >= 0),
  enqueue_count bigint not null default 1,
  delivery_id uuid references atum_private.bot_api_deliveries(delivery_id) on delete set null,
  principal uuid not null,
  binding_revision bigint not null,
  app_version_id uuid not null,
  room_ref text not null,
  access_epoch bigint not null,
  consent_disclosure_version integer not null,
  consent_accepted_at timestamptz not null,
  fenced_at timestamptz,
  fenced_binding_revision bigint,
  fence_reason text check (fence_reason in ('leased','gone_410','delivery_failed','lease_expired')),
  check ((fenced_at is null) = (fenced_binding_revision is null)),
  primary key (app_id, chat_id)
);
alter table atum_private.bot_api_chip_refresh_state enable row level security;
revoke all on atum_private.bot_api_chip_refresh_state from public,anon,authenticated,service_role;
create index bot_api_chip_refresh_state_recent on atum_private.bot_api_chip_refresh_state(app_id,last_enqueued_at desc);
create unique index bot_api_chip_refresh_state_delivery on atum_private.bot_api_chip_refresh_state(delivery_id)
  where delivery_id is not null;

-- These two constraints were explicitly named in 0622.
alter table atum_private.bot_api_webhooks drop constraint bot_api_webhooks_allowed_updates_check,
  add constraint bot_api_webhooks_allowed_updates_check check (allowed_updates in (
    array['message'],array['message','chip_dismiss'],array['message','chip_refresh'],
    array['message','chip_dismiss','chip_refresh']));
alter table atum_private.bot_api_admissions drop constraint bot_api_admissions_source_kind_check,
  add constraint bot_api_admissions_source_kind_check check (source_kind in ('message','start','chip_dismiss','chip_refresh'));

create function atum.bot_panel_report_binding(
  p_key text,p_digest text,p_user bigint,p_state text,p_report_id text,p_report_seq bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  app uuid := (atum.bot_api_token_authenticate(p_key,p_digest)->>'app_id')::uuid;
  person uuid;
  b atum_private.bot_panel_bindings;
  applied boolean;
  stale boolean;
  bump boolean;
begin
  perform atum_private.bot_api_app(app);
  if p_state is null or p_state not in ('linked','unlinked')
    or p_report_id is null or p_report_id !~ '^[A-Za-z0-9_-]{16,64}$'
    or p_report_seq is null or p_report_seq not between 1 and 9007199254740991 then
    raise exception 'bot_api_invalid' using errcode='22023';
  end if;
  select u.principal into person from atum_private.bot_api_pairwise_ids pw
    join atum_private.human_matrix_users u on u.matrix_user=pw.principal_ref
    join atum.principal_identities pi on pi.principal=u.principal and pi.issuer=u.issuer and pi.subject=u.mas_user
    where pw.app_id=app and pw.kind='person' and pw.numeric_id=p_user;
  if not found then raise exception 'bot_api_not_found' using errcode='22023'; end if;

  insert into atum_private.bot_panel_bindings(app_id,principal) values(app,person) on conflict do nothing;
  select * into strict b from atum_private.bot_panel_bindings where app_id=app and principal=person for update;
  applied := p_report_seq > coalesce(b.last_report_seq,0);
  stale := p_report_seq < coalesce(b.last_report_seq,0);
  if applied then
    bump := b.linked is distinct from (p_state='linked')
      or (p_state='linked' and b.link_report_revision is distinct from b.revision);
    update atum_private.bot_panel_bindings
      set revision=b.revision+bump::integer,linked=p_state='linked',
          link_report_revision=case when p_state='linked' then b.revision+bump::integer end,
          last_report_seq=p_report_seq,last_report_id=p_report_id,last_report_state=p_state,
          last_report_revision=b.revision+bump::integer
      where app_id=app and principal=person returning * into b;
    if p_state='linked' then
      update atum_private.bot_api_chip_refresh_state
        set fenced_at=null,fenced_binding_revision=null,fence_reason=null
        where app_id=app and chat_id=p_user and fenced_at is not null;
    end if;
    -- Only completeLink owns a receipt. Retire obsolete pending attempts.
    if bump then
      update atum_private.bot_panel_attempts set expires_at=clock_timestamp()
        where app_id=app and principal=person and receipt is null and revision<>b.revision
          and expires_at>clock_timestamp();
    end if;
  elsif not stale and (b.last_report_id is distinct from p_report_id or b.last_report_state is distinct from p_state) then
    raise exception 'bot_api_report_seq_conflict' using errcode='PT409';
  end if;
  return jsonb_build_object('applied',applied,'stale',stale,'duplicate',not applied and not stale,
    'binding_revision',b.revision,'linked',b.linked,'link_confirmed',
    b.linked is true and b.link_report_revision is not distinct from b.revision);
end $$;

-- Same validity predicate as 0623. Snapshot only: the Shell must also compare both
-- returned revisions with the original 409, since a later mutation can win.
create function atum.bot_api_chat_chips_revision_source(p_app uuid,p_expected_app_version_id uuid,p_chat_id bigint)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('revision',coalesce(c.revision,0),'binding_revision',coalesce(b.revision,0),
    'source',case when c.revision>0 then case
      when c.content_sha256=encode(sha256(convert_to('dismissed:'||c.revision,'UTF8')),'hex') then 'dismiss'
      else 'set' end end)
  from atum_private.bot_api_apps a
  left join atum_private.bot_api_pairwise_ids pw on pw.app_id=a.app_id and pw.kind='person' and pw.numeric_id=p_chat_id
  left join atum_private.human_matrix_users u on u.matrix_user=pw.principal_ref
  left join atum.principal_identities pi on pi.principal=u.principal and pi.issuer=u.issuer and pi.subject=u.mas_user
  left join atum_private.bot_panel_bindings b on b.app_id=a.app_id and b.principal=pi.principal
  left join atum_private.canonical_rooms cr on cr.owner=pi.principal and cr.app_id=a.app_id
  left join atum_private.bot_api_chat_chips c on c.app_id=a.app_id and c.chat_id=pw.numeric_id
    and not c.invalidated and c.access_epoch=a.access_epoch and c.binding_revision=coalesce(b.revision,0)
    and c.room_ref=coalesce(cr.room_id,(select admitted_room_ref from atum_private.bot_api_admissions
      where app_id=p_app and chat_id=p_chat_id and mode='bot_api' and source_kind in ('message','start')
      order by admitted_at desc limit 1))
    and a.transport_mode='bot_api' and a.access_revoked_at is null and c.app_version_id=p_expected_app_version_id
    and exists(select from atum.apps app join atum.app_versions v on v.id=app.active_version_id and v.app_id=app.id
      where app.id=p_app and app.status='active' and v.id=p_expected_app_version_id
        and v.status='approved' and v.conformance_status='passed')
  where a.app_id=p_app
$$;

-- Reuse the legacy wrapper (including the app lock, counts and defaults).
create function atum.bot_api_webhook_info(p_app uuid,p_include_refresh boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare info jsonb := atum.bot_api_webhook_info(p_app); kinds text[];
begin
  if p_include_refresh then
    select allowed_updates into kinds from atum_private.bot_api_webhooks where app_id=p_app;
    if found then return jsonb_set(info,'{info,allowed_updates}',to_jsonb(kinds)); end if;
  end if;
  return info;
end $$;

-- Caller holds the app lock. Consent (0630) locks the catalog and consent
-- rows. Capture both fields: 0266 preserves accepted_at only for a current,
-- uninterrupted grant. A revoke/reaccept establishes a new generation.
create function atum_private.bot_api_chip_refresh_eligibility(
  p_app uuid,p_principal uuid,p_app_version_id uuid,p_room_ref text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  a atum_private.bot_api_apps;
  chat bigint;
  binding bigint;
  consent atum_private.app_bot_consents;
  display text;
begin
  select * into a from atum_private.bot_api_apps where app_id=p_app;
  if not found or a.transport_mode<>'bot_api' or a.access_revoked_at is not null
    or not atum_private.bot_api_serving(p_app) then return '{"ok":false,"why":"inactive"}'; end if;
  perform from atum_private.bot_api_webhooks w where w.app_id=p_app and w.paused_at is null
    and 'chip_refresh'=any(w.allowed_updates) and w.url is not null
    and lower(split_part(split_part(w.url,'://',2),'/',1))=any(atum_private.bot_api_webhook_allowed_hosts(p_app));
  if not found then return '{"ok":false,"why":"endpoint"}'; end if;
  perform from atum.apps app join atum.app_versions v on v.id=app.active_version_id and v.app_id=app.id
    where app.id=p_app and app.status='active' and v.id=p_app_version_id
      and v.status='approved' and v.conformance_status='passed' for share;
  if not found then return '{"ok":false,"why":"version"}'; end if;
  perform from atum_private.canonical_rooms where owner=p_principal and app_id=p_app and room_id=p_room_ref for share;
  if not found then return '{"ok":false,"why":"room"}'; end if;
  select numeric_id into chat from atum_private.bot_api_pairwise_ids where app_id=p_app
    and kind='person' and principal_ref=atum_private.bot_api_person_ref(p_principal);
  if not found then return '{"ok":false,"why":"person"}'; end if;
  select revision into binding from atum_private.bot_panel_bindings
    where app_id=p_app and principal=p_principal and linked is true and link_report_revision=revision for share;
  if not found then return '{"ok":false,"why":"binding"}'; end if;
  if exists(select from atum_private.bot_api_chip_refresh_state
      where app_id=p_app and chat_id=chat and fenced_at is not null) then
    return '{"ok":false,"why":"fenced"}';
  end if;
  if atum_private.bot_panel_consent_state(a.bot_id,p_principal,clock_timestamp()) is distinct from 'current' then
    return '{"ok":false,"why":"consent"}';
  end if;
  select * into strict consent from atum_private.app_bot_consents where app_id=a.bot_id and principal=p_principal;
  select nullif(public_update#>>'{message,from,first_name}','') into display
    from atum_private.bot_api_admissions where app_id=p_app and chat_id=chat and mode='bot_api'
    and source_kind in ('message','start') order by admitted_at desc limit 1;
  return jsonb_build_object('ok',true,'chat_id',chat,'binding_revision',binding,'access_epoch',a.access_epoch,
    'consent_disclosure_version',consent.disclosure_version,'consent_accepted_at',consent.accepted_at,
    'first_name',coalesce(display,'Atum user'));
end $$;

create function atum_private.bot_api_chip_refresh_consider(
  p_principal uuid,p_app uuid,p_expected_app_version_id uuid,p_room_ref text,p_read_revision bigint
) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp set lock_timeout='50ms' as $$
declare
  a atum_private.bot_api_apps;
  c atum_private.bot_api_chat_chips;
  s atum_private.bot_api_chip_refresh_state;
  e jsonb;
  chat bigint;
  binding bigint;
  rev bigint;
  reason text;
  now_at timestamptz;
  locked boolean;
  body jsonb;
  admission uuid;
  delivery uuid;
begin
  -- Unlocked negatives first. Take no consent locks before the app row.
  if not exists(select from atum_private.bot_api_webhooks where app_id=p_app and url is not null
    and paused_at is null and 'chip_refresh'=any(allowed_updates)) then return 'skip:endpoint'; end if;
  select * into a from atum_private.bot_api_apps where app_id=p_app;
  if not found or a.transport_mode<>'bot_api' or not atum_private.bot_api_serving(p_app) then return 'skip:inactive'; end if;
  if not exists(select from atum.apps where id=p_app and active_version_id=p_expected_app_version_id)
    then return 'skip:version'; end if;
  if not exists(select from atum_private.canonical_rooms where owner=p_principal and app_id=p_app and room_id=p_room_ref)
    then return 'skip:room'; end if;
  select numeric_id into chat from atum_private.bot_api_pairwise_ids where app_id=p_app and kind='person'
    and principal_ref=atum_private.bot_api_person_ref(p_principal);
  if not found then return 'skip:person'; end if;
  select revision into binding from atum_private.bot_panel_bindings
    where app_id=p_app and principal=p_principal and linked is true and link_report_revision=revision;
  if not found then return 'skip:binding'; end if;

  -- Run the same reason, revision and throttle checks twice. Only the second
  -- pass may admit. Every enqueue for the app serializes here, including first inserts.
  foreach locked in array array[false,true] loop
    if locked then
      select * into a from atum_private.bot_api_apps where app_id=p_app for update nowait;
      e := atum_private.bot_api_chip_refresh_eligibility(p_app,p_principal,p_expected_app_version_id,p_room_ref);
      if not (e->>'ok')::boolean then return 'skip:'||(e->>'why'); end if;
      chat := (e->>'chat_id')::bigint;
      binding := (e->>'binding_revision')::bigint;
      select * into c from atum_private.bot_api_chat_chips where app_id=p_app and chat_id=chat for share;
    else
      select * into c from atum_private.bot_api_chat_chips where app_id=p_app and chat_id=chat;
    end if;
    now_at := clock_timestamp();
    rev := case when not c.invalidated and c.access_epoch=a.access_epoch and c.binding_revision=binding
      and c.room_ref=p_room_ref and c.app_version_id=p_expected_app_version_id then c.revision else 0 end;
    if rev is distinct from p_read_revision then return 'skip:changed'; end if;
    reason := case
      when rev=0 then 'never_set'
      when exists(select from jsonb_array_elements(c.chips) chip
        where (chip->>'expires_at')::bigint<=floor(extract(epoch from now_at)*1000)) then 'expired'
      when c.chips='[]' and c.updated_at<=now_at-interval '60 minutes' then 'empty'
    end;
    if reason is null then return 'skip:fresh'; end if;
    if locked then
      select * into s from atum_private.bot_api_chip_refresh_state where app_id=p_app and chat_id=chat for update;
    else
      select * into s from atum_private.bot_api_chip_refresh_state where app_id=p_app and chat_id=chat;
    end if;
    if s.fenced_at is not null then return 'skip:fenced'; end if;
    if s.last_enqueued_at>now_at-(case when reason='empty' then interval '1 hour' else interval '10 minutes' end)
      then return 'skip:cooldown'; end if;
    if exists(select from atum_private.bot_api_deliveries where delivery_id=s.delivery_id
      and state in ('pending','retry','paused','leased')) then return 'skip:in_flight'; end if;
  end loop;

  if (select count(*) from atum_private.bot_api_chip_refresh_state
      where app_id=p_app and last_enqueued_at>now_at-interval '1 minute')>=120 then return 'skip:app_rate'; end if;
  if a.next_update_id>=9007199254740991 then return 'skip:id_exhausted'; end if;
  body := jsonb_build_object('update_id',a.next_update_id,'chip_refresh',jsonb_build_object(
    'chat',jsonb_build_object('id',chat,'type','private','first_name',e->>'first_name'),
    'from',jsonb_build_object('id',chat,'is_bot',false,'first_name',e->>'first_name'),
    'date',floor(extract(epoch from now_at))::bigint,'reason',reason,'revision',rev));
  update atum_private.bot_api_apps set next_update_id=a.next_update_id+1,updated_at=now_at where app_id=p_app;
  insert into atum_private.bot_api_admissions(app_id,source_transport,room_ref,event_ref,source_kind,mode,
    admitted_room_ref,chat_id,update_id,public_update,access_epoch)
  values(p_app,'shell_native',p_room_ref,'chip_refresh:'||a.next_update_id,'chip_refresh','bot_api',
    p_room_ref,chat,a.next_update_id,body,a.access_epoch) returning id into admission;
  insert into atum_private.bot_api_deliveries(admission_id,app_id,chat_id,update_id,config_epoch,exact_body,exact_body_sha256)
  values(admission,p_app,chat,a.next_update_id,a.config_epoch,body::text,encode(sha256(convert_to(body::text,'UTF8')),'hex'))
    returning delivery_id into delivery;
  insert into atum_private.bot_api_chip_refresh_state as old(app_id,chat_id,last_enqueued_at,last_reason,last_revision,
    delivery_id,principal,binding_revision,app_version_id,room_ref,access_epoch,consent_disclosure_version,consent_accepted_at)
  values(p_app,chat,now_at,reason,rev,delivery,p_principal,binding,p_expected_app_version_id,p_room_ref,a.access_epoch,
    (e->>'consent_disclosure_version')::integer,(e->>'consent_accepted_at')::timestamptz)
  on conflict(app_id,chat_id) do update set last_enqueued_at=excluded.last_enqueued_at,last_reason=excluded.last_reason,
    last_revision=excluded.last_revision,enqueue_count=old.enqueue_count+1,delivery_id=excluded.delivery_id,
    principal=excluded.principal,binding_revision=excluded.binding_revision,app_version_id=excluded.app_version_id,
    room_ref=excluded.room_ref,access_epoch=excluded.access_epoch,consent_disclosure_version=excluded.consent_disclosure_version,
    consent_accepted_at=excluded.consent_accepted_at;
  return 'enqueued:'||reason;
exception when lock_not_available then return 'skip:busy';
end $$;

create function atum.matrix_app_bot_chat_chips_read(
  p_principal uuid,p_app uuid,p_expected_app_version_id uuid,p_room_ref text,p_include_langs boolean,p_request_refresh boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb;
begin
  v := atum.matrix_app_bot_chat_chips_read(p_principal,p_app,p_expected_app_version_id,p_room_ref,p_include_langs);
  if p_request_refresh then
    begin
      perform atum_private.bot_api_chip_refresh_consider(p_principal,p_app,p_expected_app_version_id,p_room_ref,(v->>'revision')::bigint);
    exception when others then null; -- Optional hint: roll back even a partial enqueue, preserve the read.
    end;
  end if;
  return v;
end $$;

revoke all on function atum_private.bot_api_chip_refresh_eligibility(uuid,uuid,uuid,text),
  atum_private.bot_api_chip_refresh_consider(uuid,uuid,uuid,text,bigint) from public,anon,authenticated,service_role;
revoke all on function atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean,boolean),
  atum.bot_api_webhook_info(uuid,boolean),atum.bot_api_chat_chips_revision_source(uuid,uuid,bigint),
  atum.bot_panel_report_binding(text,text,bigint,text,text,bigint) from public,anon,authenticated;
grant execute on function atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean,boolean),
  atum.bot_api_webhook_info(uuid,boolean),atum.bot_api_chat_chips_revision_source(uuid,uuid,bigint),
  atum.bot_panel_report_binding(text,text,bigint,text,text,bigint) to service_role;

-- Guard both sides of every patch. CREATE OR REPLACE preserves owner and ACLs.
do $patch$
declare
  sig regprocedure;
  body text;
  before_hash text;
  after_hash text;
begin

  sig := 'atum.bot_api_chat_resolve(uuid,bigint)'::regprocedure;
  before_hash := '1047f9c31d9ffc284015476b8f59148705d01dc195c384b1e0a621474a9583b4';
  after_hash := 'af70f430f96d82f6066f68ffc47e8a2fd6c2f318a577661ca29ae10dc990fe12';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$and mode='bot_api' order$old$,$new$and mode='bot_api' and source_kind<>'chip_refresh' order$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_operator_replay(uuid,uuid,text)'::regprocedure;
  before_hash := '4b882979f94e33bc283e4ea5872aba1ecb6c7f4b9948c0bd8aac6e208d24b4f9';
  after_hash := '2eba7871324f71bbe73dae2dfd9f3912469360798d9037fe6c1a01e75950479f';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$  if d.state not in$old$,$new$  if exists(select from atum_private.bot_api_admissions where id=d.admission_id and source_kind='chip_refresh') then
    raise exception 'bot_api_invalid' using errcode='22023';
  end if;
  if d.state not in$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_claim(uuid,text,integer)'::regprocedure;
  before_hash := '3a81cfae8556eb63746269b2f39cf0594ed0a8a2a52b1c86149283f2921621d6';
  after_hash := 'd0b6b81e8ba273fc65bc1ad7787130cf5b7fcfcc20773e1af808bc2ad24b3f6e';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$  allowed_hosts text[];$old$,$new$  allowed_hosts text[];
  hint_count integer := 0;
  hint atum_private.bot_api_chip_refresh_state;
  eligibility jsonb;
  sweep_at timestamptz;$new$);
  body := replace(body,$old$  if cardinality(allowed_hosts) = 0 then return items; end if;$old$,$new$  -- Check even an empty host list during refresh revalidation.$new$);
  body := replace(body,$old$  effective_limit := least(p_limit, w.max_connections);$old$,$new$  effective_limit := least(p_limit, w.max_connections);
  sweep_at := clock_timestamp();
  with expired as (
    update atum_private.bot_api_deliveries d set state='dead_letter',terminal_reason='chip_refresh_expired',
      terminal_at=sweep_at,updated_at=sweep_at,lease_owner=null,lease_expires_at=null
    from atum_private.bot_api_admissions adm
    where d.app_id=p_app and adm.id=d.admission_id and adm.source_kind='chip_refresh'
      and ((d.state in ('pending','retry','paused') and (d.attempt>0 or adm.admitted_at<=sweep_at-interval '5 minutes'))
        or (d.state='leased' and d.lease_expires_at<=sweep_at))
    returning d.delivery_id
  )
  update atum_private.bot_api_chip_refresh_state s set fence_reason='lease_expired'
    from expired x where x.delivery_id=s.delivery_id and s.fence_reason='leased';

  -- A missing state row or any change in the captured generation fails closed.
  for r in
    select d.* from atum_private.bot_api_deliveries d
    join atum_private.bot_api_admissions adm on adm.id=d.admission_id
    where d.app_id=p_app and adm.source_kind='chip_refresh' and d.state in ('pending','retry') and d.attempt=0
    for update of d
  loop
    select * into hint from atum_private.bot_api_chip_refresh_state
      where app_id=p_app and chat_id=r.chat_id and delivery_id=r.delivery_id;
    eligibility := atum_private.bot_api_chip_refresh_eligibility(p_app,hint.principal,hint.app_version_id,hint.room_ref);
    if (eligibility->>'ok')::boolean is not true or r.config_epoch<>a.config_epoch
      or (eligibility->>'chat_id')::bigint is distinct from r.chat_id
      or (eligibility->>'binding_revision')::bigint is distinct from hint.binding_revision
      or (eligibility->>'access_epoch')::bigint is distinct from hint.access_epoch
      or (eligibility->>'consent_disclosure_version')::integer is distinct from hint.consent_disclosure_version
      or (eligibility->>'consent_accepted_at')::timestamptz is distinct from hint.consent_accepted_at
      or coalesce((select c.revision from atum_private.bot_api_chat_chips c
        where c.app_id=p_app and c.chat_id=r.chat_id and not c.invalidated
          and c.access_epoch=hint.access_epoch and c.app_version_id=hint.app_version_id
          and c.binding_revision=hint.binding_revision and c.room_ref=hint.room_ref),0)<>hint.last_revision then
      update atum_private.bot_api_deliveries set state='dead_letter',terminal_reason='chip_refresh_superseded',
        terminal_at=clock_timestamp(),updated_at=clock_timestamp() where delivery_id=r.delivery_id;
    end if;
  end loop;
  if cardinality(allowed_hosts) = 0 then return items; end if;$new$);
  body := replace(body,$old$and lease_expires_at <= clock_timestamp();$old$,$new$and lease_expires_at <= clock_timestamp()
    and not exists(select from atum_private.bot_api_admissions adm
      where adm.id=bot_api_deliveries.admission_id and adm.source_kind='chip_refresh');$new$);
  body := replace(body,$old$      and d.next_attempt_at <= clock_timestamp()$old$,$new$      and d.next_attempt_at <= clock_timestamp()
      and (adm.source_kind<>'chip_refresh' or d.attempt=0)$new$);
  body := replace(body,$old$          -- Message FIFO and chip_dismiss FIFO are strictly isolated per chat.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))$old$,$new$          -- Message/start, dismissal and refresh advance independently.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))
          and ((adm.source_kind = 'chip_refresh') = (hadm.source_kind = 'chip_refresh'))$new$);
  body := replace(body,$old$    order by d.update_id$old$,$new$    order by (adm.source_kind = 'chip_refresh'), d.update_id$new$);
  body := replace(body,$old$    update atum_private.bot_api_deliveries
    set state = 'leased',$old$,$new$    select * into src from atum_private.bot_api_admissions where id = r.admission_id;
    if src.source_kind='chip_refresh' then
      exit when hint_count>=2;
      update atum_private.bot_api_chip_refresh_state
        set fenced_at=clock_timestamp(),fenced_binding_revision=binding_revision,fence_reason='leased'
        where delivery_id=r.delivery_id and fenced_at is null;
      if not found then raise exception 'bot_api_lease_lost' using errcode='PT409'; end if;
      hint_count := hint_count+1;
    end if;
    update atum_private.bot_api_deliveries
    set state = 'leased',$new$);
  body := replace(body,$old$    select * into src from atum_private.bot_api_admissions where id = r.admission_id;
    items :=$old$,$new$    items :=$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamp with time zone,text,integer)'::regprocedure;
  before_hash := '06a374d4cfc49a925938b3b0f5fc7c429eb2b055d9567dad76bc96b3e82c2365';
  after_hash := '313bf51e55eb95d6a8ede9434006084e083620ec9a468b14b5a94b4963f8302b';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$  if p_outcome = 'quarantined' then$old$,$new$  if v_source_kind = 'chip_refresh' then
    if p_lease_owner is null or p_lease_fence is null or p_config_epoch is null
      or d.lease_expires_at<=clock_timestamp() then
      raise exception 'bot_api_lease_lost' using errcode='PT409';
    end if;
    if p_outcome='accepted' and p_http_status is not null and p_http_status between 200 and 299 then
      effective := 'accepted';
      update atum_private.bot_api_chip_refresh_state
        set fenced_at=null,fenced_binding_revision=null,fence_reason=null where delivery_id=p_delivery;
    else
      effective := case when p_outcome='quarantined' then 'quarantined' else 'dead_letter' end;
      update atum_private.bot_api_chip_refresh_state
        set fence_reason=case when p_http_status=410 then 'gone_410' else 'delivery_failed' end
        where delivery_id=p_delivery and fenced_at is not null;
    end if;
  elsif p_outcome = 'quarantined' then$new$);
  body := replace(body,$old$  if v_source_kind <> 'chip_dismiss' then$old$,$new$  if v_source_kind not in ('chip_dismiss','chip_refresh') then$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_info(uuid)'::regprocedure;
  before_hash := '57f2cc5375d7c66afdcbfc4b58a482b96f71ae4dabc2ec08a768825738929420';
  after_hash := 'a748b6cbfaecf18174dc5bf947365dcc0edfa776a03f6ced0b1b4cf3f14e4661';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$coalesce(w.allowed_updates,$old$,$new$coalesce(array_remove(w.allowed_updates,'chip_refresh'),$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer)'::regprocedure;
  before_hash := '59c8fd64a17cda08ab7b52e08d9b1199f8c7456ef47713d2006b6cdbfae36688';
  after_hash := 'd21c684ee61efb16f5f42f54f5d48c087e58a80e6d3505a873e73d93cab43dfb';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$array['message','chip_dismiss']::text[])$old$,$new$array['message','chip_dismiss']::text[],
      array['message','chip_refresh'], array['message','chip_dismiss','chip_refresh'])$new$);
  body := replace(body,$old$    if not ('chip_dismiss' = any(p_allowed_updates)) then$old$,$new$    -- A refresh never survives a configuration change, even on resubscription.
    update atum_private.bot_api_deliveries d
      set state='dead_letter',terminal_reason='dropped_by_allowed_updates',terminal_at=clock_timestamp(),
          lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
      from atum_private.bot_api_admissions adm
      where adm.id=d.admission_id and adm.source_kind='chip_refresh' and d.app_id=p_app
        and d.state in ('pending','retry','paused','leased');
    get diagnostics dropped = row_count;
    if not ('chip_dismiss' = any(p_allowed_updates)) then$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);
end $patch$;
notify pgrst, 'reload schema';
commit;
