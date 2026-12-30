-- Owner 2026-11-16: personal ChatGPT through the owner's Mac, with explicit training/transfer confirmation.
begin;
alter table atum_private.chatgpt_relays add column connection_id uuid not null default gen_random_uuid();
create function atum_private.chatgpt_relay_connection_rotate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.device_service_id is distinct from old.device_service_id or (old.state<>'enabled' and new.state='enabled') then
  new.connection_id:=gen_random_uuid();
 end if;
 return new;
end $$;
revoke all on function atum_private.chatgpt_relay_connection_rotate() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create trigger chatgpt_relay_connection_rotate before update on atum_private.chatgpt_relays
 for each row execute function atum_private.chatgpt_relay_connection_rotate();
create table atum_private.provider_training_confirmations (
 owner uuid not null references atum.principals(id) on delete restrict,
 provider text not null check(provider='openai_codex'),
 wording_version text not null, wording_sha256 text not null,
 locale text not null check(locale in ('en','vi')),
 confirmed_at timestamptz, revoked_at timestamptz,
 connection_id uuid, device_service_id uuid, relay_revision bigint,
 revision bigint not null check(revision between 1 and 9007199254740991),
 transfer_wording_version text not null, transfer_wording_sha256 text not null,
 transfer_confirmed_at timestamptz,
 pending_revoke uuid,
 primary key(owner,provider)
);
-- Secret-free change audit also retains completed revoke receipts across later reconfirmation.
create table atum_private.provider_training_confirmation_audit (
 id bigint generated always as identity primary key,
 owner uuid not null references atum.principals(id) on delete restrict,
 action text not null check(action in ('confirm','revoke')),
 revision bigint not null, request_id uuid, completed boolean not null default false,
 created_at timestamptz not null default clock_timestamp(), unique(owner,request_id)
);
alter table atum_private.provider_training_confirmations enable row level security;
alter table atum_private.provider_training_confirmation_audit enable row level security;
revoke all on atum_private.provider_training_confirmations,atum_private.provider_training_confirmation_audit
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create table atum_private.chatgpt_relay_admissions (
 invocation uuid primary key, owner uuid not null references atum.principals(id), agent uuid not null,
 generation bigint not null, computer uuid not null, incarnation uuid not null, connection_id uuid not null, relay_revision bigint not null,
 confirmation_revision bigint, google_latched boolean not null,
 model text not null, effort text not null, expires_at timestamptz not null,
 finished boolean not null default false
);
alter table atum_private.chatgpt_relay_admissions enable row level security;
revoke all on atum_private.chatgpt_relay_admissions from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.training_confirmation_json(p_owner uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('current',coalesce(c.confirmed_at is not null and c.revoked_at is null
   and c.pending_revoke is null and c.transfer_confirmed_at is not null and c.wording_version='chatgpt-google-v1'
   and c.transfer_wording_version='chatgpt-google-transfer-v1'
   and r.state='enabled' and r.migrated_at is null
   and c.connection_id=r.connection_id and c.device_service_id=r.device_service_id,false),
  'wordingVersion',c.wording_version,'connectionId',
   case when r.state='enabled' and r.migrated_at is null then r.connection_id::text end,
  'confirmedAt',c.confirmed_at,'revision',c.revision)
 from (select p_owner as owner) o
 left join atum_private.provider_training_confirmations c on c.owner=o.owner and c.provider='openai_codex'
 left join atum_private.chatgpt_relays r on r.owner=o.owner
$$;

create function atum.provider_training_confirmation(p_owner uuid,p_action text,p_input jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.provider_training_confirmations; r atum_private.chatgpt_relays;
 a atum_private.provider_training_confirmation_audit; v_request uuid; v_locale text; v_wording text; v_transfer text;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 if p_action='read' then return atum_private.training_confirmation_json(p_owner); end if;
 -- Same owner and relay lock order as 0336. Identity cannot change during confirmation.
 perform pg_advisory_xact_lock(hashtextextended('atum.chatgpt-relay:'||p_owner::text,336));
 select * into c from atum_private.provider_training_confirmations where owner=p_owner and provider='openai_codex' for update;
 if p_action='confirm' then
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input-array['wordingVersion','connectionId','transferWordingVersion']<>'{}'::jsonb
   then raise exception 'matrix_invalid'; end if;
  if c.pending_revoke is not null then raise exception 'training_conflict' using errcode='PT409'; end if;
  select * into r from atum_private.chatgpt_relays where owner=p_owner for share;
  if p_input->>'wordingVersion' is distinct from 'chatgpt-google-v1'
   or p_input->>'transferWordingVersion' is distinct from 'chatgpt-google-transfer-v1'
   or r.state is distinct from 'enabled' or r.migrated_at is not null
   or p_input->>'connectionId' is distinct from r.connection_id::text
   then raise exception 'training_conflict' using errcode='PT409'; end if;
  if (atum_private.training_confirmation_json(p_owner)->>'current')::boolean then
   return atum_private.training_confirmation_json(p_owner); end if;
  -- owner_languages comes from 0441, which production holds: read it only when installed.
  if to_regclass('atum_private.owner_languages') is not null then
   execute 'select case when language=''vi'' then ''vi'' else ''en'' end from atum_private.owner_languages where owner=$1'
    into v_locale using p_owner;
  end if;
  v_locale:=coalesce(v_locale,'en');
  v_wording:=case when v_locale='vi' then 'Tôi đã tắt ‘Improve the model for everyone’ trong ChatGPT → Settings → Data controls.'
   else 'I turned off ‘Improve the model for everyone’ in ChatGPT → Settings → Data controls.' end;
  v_transfer:=case when v_locale='vi' then 'Gửi dữ liệu Google của trợ lý này đến OpenAI để trả lời yêu cầu của bạn.'
   else 'Send this assistant’s Google data to OpenAI to answer your requests.' end;
  insert into atum_private.provider_training_confirmations values(p_owner,'openai_codex','chatgpt-google-v1',
   encode(extensions.digest(convert_to(v_wording,'utf8'),'sha256'),'hex'),v_locale,clock_timestamp(),null,
   r.connection_id,r.device_service_id,r.revision,coalesce(c.revision,0)+1,'chatgpt-google-transfer-v1',
   encode(extensions.digest(convert_to(v_transfer,'utf8'),'sha256'),'hex'),clock_timestamp(),null)
  on conflict(owner,provider) do update set wording_version=excluded.wording_version,wording_sha256=excluded.wording_sha256,
   locale=excluded.locale,confirmed_at=excluded.confirmed_at,revoked_at=null,connection_id=excluded.connection_id,
   device_service_id=excluded.device_service_id,relay_revision=excluded.relay_revision,revision=excluded.revision,transfer_wording_version=excluded.transfer_wording_version,
   transfer_wording_sha256=excluded.transfer_wording_sha256,transfer_confirmed_at=excluded.transfer_confirmed_at;
  insert into atum_private.provider_training_confirmation_audit(owner,action,revision)
   select p_owner,'confirm',revision from atum_private.provider_training_confirmations where owner=p_owner and provider='openai_codex';
  return atum_private.training_confirmation_json(p_owner);
 end if;
 if p_action not in ('revoke','finish') or p_action is null or not atum_private.json_keys_exact(p_input,array['requestId'])
  or not atum_private.json_uuid(p_input->'requestId') then raise exception 'matrix_invalid'; end if;
 v_request:=(p_input->>'requestId')::uuid;
 select * into a from atum_private.provider_training_confirmation_audit where owner=p_owner and request_id=v_request;
 if a.completed then return jsonb_build_object('current',false,'revision',a.revision,'completed',true); end if;
 if c.pending_revoke is not null and c.pending_revoke<>v_request then
  -- A restarted owner can adopt the committed fence without retaining its original key.
  if exists(select 1 from atum_private.chatgpt_relay_admissions where owner=p_owner and not finished and expires_at>clock_timestamp()) then
   return jsonb_build_object('completed',false);
  end if;
  update atum_private.provider_training_confirmation_audit set completed=true
   where owner=p_owner and request_id=c.pending_revoke;
  insert into atum_private.provider_training_confirmation_audit(owner,action,revision,request_id,completed)
   values(p_owner,'revoke',c.revision,v_request,true);
  update atum_private.provider_training_confirmations set pending_revoke=null where owner=p_owner and provider='openai_codex';
  return jsonb_build_object('current',false,'revision',c.revision,'completed',true);
 end if;
 if p_action='revoke' then
  if a.id is null and c.pending_revoke is null and not coalesce((atum_private.training_confirmation_json(p_owner)->>'current')::boolean,false)
   and not exists(select 1 from atum_private.chatgpt_relay_admissions where owner=p_owner and not finished and expires_at>clock_timestamp()) then
   update atum_private.provider_training_confirmations set revoked_at=coalesce(revoked_at,clock_timestamp())
    where owner=p_owner and provider='openai_codex';
   insert into atum_private.provider_training_confirmation_audit(owner,action,revision,request_id,completed)
    values(p_owner,'revoke',coalesce(c.revision,0),v_request,true);
   return jsonb_build_object('current',false,'revision',coalesce(c.revision,0),'completed',true);
  end if;
  if a.id is null then
   -- Revoke admission before waiting for leases. This committed fence also blocks concurrent confirmation.
   insert into atum_private.provider_training_confirmations(owner,provider,wording_version,wording_sha256,locale,
    revoked_at,revision,transfer_wording_version,transfer_wording_sha256,pending_revoke)
   values(p_owner,'openai_codex','chatgpt-google-v1','', 'vi',clock_timestamp(),coalesce(c.revision,0)+1,
    'chatgpt-google-transfer-v1','',v_request)
   on conflict(owner,provider) do update set revoked_at=clock_timestamp(),revision=excluded.revision,pending_revoke=v_request;
   insert into atum_private.provider_training_confirmation_audit(owner,action,revision,request_id)
    select p_owner,'revoke',revision,v_request from atum_private.provider_training_confirmations where owner=p_owner and provider='openai_codex';
  end if;
  return jsonb_build_object('completed',false);
 end if;
 if a.id is null or c.pending_revoke is distinct from v_request or exists(
   select 1 from atum_private.chatgpt_relay_admissions where owner=p_owner and not finished and expires_at>clock_timestamp()) then raise exception 'training_drain_pending'; end if;
 update atum_private.provider_training_confirmation_audit set completed=true where id=a.id;
 update atum_private.provider_training_confirmations set pending_revoke=null where owner=p_owner and provider='openai_codex';
 return jsonb_build_object('current',false,'revision',a.revision,'completed',true);
end $$;
revoke all on function atum_private.training_confirmation_json(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.provider_training_confirmation(uuid,text,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.provider_training_confirmation(uuid,text,jsonb) to service_role;

-- Platform host admission lease. Tombstones prevent reexecution after lost responses.
create function atum.host_chatgpt_relay(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_invocation uuid,p_connection uuid,p_revision bigint,
 p_google boolean,p_confirmation bigint,p_action text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.chatgpt_relays; a atum_private.chatgpt_relay_admissions; c jsonb;
 v_model text; v_effort text; latched boolean;
begin
 if p_action not in ('admit','check','complete','release') or p_action is null or p_invocation is null then raise exception 'matrix_invalid'; end if;
 -- Serialize admission with the committed revoke fence.
 perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
 select * into a from atum_private.chatgpt_relay_admissions where invocation=p_invocation for update;
 if p_action='release' then
  if a.owner is distinct from p_owner or a.agent is distinct from p_agent or a.generation is distinct from p_generation then raise exception 'runtime_binding_invalid'; end if;
  if a.computer is distinct from p_computer or a.incarnation is distinct from p_incarnation
   or not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest)
   then raise exception 'runtime_host_denied'; end if;
  update atum_private.chatgpt_relay_admissions set finished=true where invocation=p_invocation;
  return '{}'::jsonb;
 end if;
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if not exists(select 1 from atum.principals p join atum_private.cloud_enrollments e on e.owner=p.id
  where p.id=p_owner and p.kind='human' and p.state='active' and e.agent=p_agent and e.kind='cloud' and e.state='active')
  then raise exception 'runtime_ineligible'; end if;
 if exists(select 1 from atum_private.provider_training_confirmations where owner=p_owner and pending_revoke is not null)
  then raise exception 'subscription_revoked'; end if;
 select * into r from atum_private.chatgpt_relays where owner=p_owner for share;
 if r.state is distinct from 'enabled' or r.migrated_at is not null then raise exception 'subscription_relay_unavailable'; end if;
 if r.connection_id is distinct from p_connection or r.revision is distinct from p_revision then raise exception 'subscription_connection_changed'; end if;
 select model,effort into v_model,v_effort from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent for share;
 if not found or not exists(select 1 from atum_private.chatgpt_relay_models where owner=p_owner and device_service_id=r.device_service_id and model=v_model)
  then raise exception 'subscription_relay_unavailable'; end if;
 -- 0290's legacy google_route_state deliberately returns 'none'. S2 uses durable witnesses.
 latched:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences f where f.owner=p_owner and f.agent=p_agent and f.latched);
 if p_google is null or latched and not p_google then raise exception 'subscription_revoked'; end if;
 c:=atum_private.training_confirmation_json(p_owner);
 if p_google and (not (c->>'current')::boolean or (c->>'revision')::bigint is distinct from p_confirmation)
  then raise exception 'subscription_revoked'; end if;
 if not p_google and p_confirmation is not null then raise exception 'matrix_invalid'; end if;
 if p_action='admit' then
  if a.invocation is not null then raise exception 'idempotency_conflict'; end if;
  begin
   insert into atum_private.chatgpt_relay_admissions values(p_invocation,p_owner,p_agent,p_generation,p_computer,p_incarnation,p_connection,p_revision,
    p_confirmation,p_google,v_model,v_effort,clock_timestamp()+interval '75 seconds',false) returning * into a;
  exception when unique_violation then raise exception 'idempotency_conflict';
  end;
 else
  if a.invocation is not null and a.expires_at<=clock_timestamp() then raise exception 'subscription_relay_expired'; end if;
  if a.invocation is null or a.finished
   or (a.owner,a.agent,a.generation,a.connection_id,a.relay_revision,a.confirmation_revision,a.google_latched,a.model,a.effort)
    is distinct from (p_owner,p_agent,p_generation,p_connection,p_revision,p_confirmation,p_google,v_model,v_effort)
   then raise exception 'subscription_revoked'; end if;
 end if;
 if p_action='complete' then update atum_private.chatgpt_relay_admissions set finished=true where invocation=p_invocation; end if;
 return jsonb_build_object('owner',p_owner,'agent',p_agent,'generation',p_generation,'invocation_id',p_invocation,
  'device_service_id',r.device_service_id,'connection_id',r.connection_id,'relay_revision',r.revision,
  'chatgpt_google_revision',p_confirmation,'model',v_model,'effort',v_effort,
  'expires_at',floor(extract(epoch from a.expires_at)*1000)::bigint);
end $$;
revoke all on function atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text) to service_role;

create index chatgpt_relay_admissions_live_owner on atum_private.chatgpt_relay_admissions(owner) where not finished;
create function atum_private.chatgpt_relay_prune() returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
 delete from atum_private.chatgpt_relay_admissions where expires_at<clock_timestamp()-interval '7 days'
$$;
revoke all on function atum_private.chatgpt_relay_prune() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $$ begin
 if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
  perform cron.schedule('atum-chatgpt-relay-retention','35 * * * *','select atum_private.chatgpt_relay_prune()');
 end if;
end $$;
-- Accept either reviewed predecessor: 0441's (full history) or 0337's (production, which holds 0439–0441).
do $$ begin
 if coalesce(md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))),'')
    not in ('4963b71b4a382d546de5bee9d67c0124','f4cf639b67309f43374d0af7a64a0a0d') then
  raise exception '0492 predecessor drift: owner language account eraser';
 end if;
end $$;

alter function atum_private.operator_erase_account_provider_location_state(uuid) rename to operator_erase_account_provider_location_state_pre_0492;
create function atum_private.operator_erase_account_provider_location_state(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare had boolean; prior boolean;
begin
 -- The existing eraser requires a fenced, inactive human. Preserve that authority check.
 perform pg_advisory_xact_lock(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
 select exists(select 1 from atum_private.provider_training_confirmations where owner=p_owner) into had;
 prior:=atum_private.operator_erase_account_provider_location_state_pre_0492(p_owner);
 delete from atum_private.chatgpt_relay_admissions where owner=p_owner;
 delete from atum_private.provider_training_confirmation_audit where owner=p_owner;
 delete from atum_private.provider_training_confirmations where owner=p_owner;
 return had or prior;
end $$;
revoke all on function atum_private.operator_erase_account_provider_location_state(uuid),
 atum_private.operator_erase_account_provider_location_state_pre_0492(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
