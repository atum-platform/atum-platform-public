-- Owner-approved, purpose-separated MiniMax video consent and custody.
begin;
set local lock_timeout = '5s';
alter table atum_private.hermes_usage_keys add column purpose text not null default 'chat' check(purpose in ('chat','video'));
drop index atum_private.hermes_one_spendable_key;
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer,purpose) where (state->>'final')::boolean is not true;
create table atum_private.video_generation_consents (
 owner uuid primary key references atum.principals(id) on delete restrict,
 wording_version text not null, locale text not null check(locale in ('en','vi')),
 checkbox_sha256 text not null, disclosure_sha256 text not null,
 confirmed_at timestamptz, revoked_at timestamptz,
 revision bigint not null check(revision between 1 and 9007199254740991)
);
create table atum_private.video_generation_revoke_receipts (
 owner uuid not null references atum.principals(id) on delete restrict,
 request_id uuid not null, revision bigint not null, primary key(owner,request_id)
);
alter table atum_private.video_generation_consents enable row level security;
alter table atum_private.video_generation_revoke_receipts enable row level security;
revoke all on atum_private.video_generation_consents,atum_private.video_generation_revoke_receipts from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum_private.video_consent_current(p_owner uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.video_generation_consents where owner=p_owner
 and wording_version='minimax-video-v1' and confirmed_at is not null and revoked_at is null)
$$;
create function atum.video_generation_consent(p_owner uuid,p_action text,p_input jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.video_generation_consents; v_locale text; v_revision bigint; v_request uuid;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 if to_regclass('atum_private.owner_languages') is not null then
  execute 'select case when language=''vi'' then ''vi'' else ''en'' end from atum_private.owner_languages where owner=$1' into v_locale using p_owner;
 end if;
 v_locale:=coalesce(v_locale,'en');
 select * into c from atum_private.video_generation_consents where owner=p_owner for update;
 if p_action='confirm' then
  if not atum_private.json_keys_exact(p_input,array['wordingVersion']) or jsonb_typeof(p_input->'wordingVersion')<>'string' then raise exception 'matrix_invalid'; end if;
  if p_input->>'wordingVersion' is distinct from 'minimax-video-v1' then raise exception 'video_consent_conflict' using errcode='PT409'; end if;
  if not atum_private.video_consent_current(p_owner) then
   delete from atum_private.video_generation_demand where owner=p_owner;
   insert into atum_private.video_generation_consents values(p_owner,'minimax-video-v1',v_locale,
    case when v_locale='vi' then '8b1ddba977956f6eb18788f37a8cf103324340cb4c4ccc8c9ca419c60a65d1f1' else 'c6a62b6ab9e77b2cf058c155b230005a2b4af01a91c27184fdc6185ada83a5ca' end,case when v_locale='vi' then '5edfc042a10c709893beb2f961fa06227cf62552ea7aac0b09c3b26b66e366ac' else '0f233f9f8402ed9dc5ed3e78370ac08ae1982ae865f1bcd257366648bb12f880' end,clock_timestamp(),null,coalesce(c.revision,0)+1)
   on conflict(owner) do update set wording_version=excluded.wording_version,locale=excluded.locale,
    checkbox_sha256=excluded.checkbox_sha256,disclosure_sha256=excluded.disclosure_sha256,
    confirmed_at=excluded.confirmed_at,revoked_at=null,revision=excluded.revision;
  end if;
 elsif p_action='revoke' then
  if not atum_private.json_keys_exact(p_input,array['requestId']) or not atum_private.json_uuid(p_input->'requestId') then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  select revision into v_revision from atum_private.video_generation_revoke_receipts where owner=p_owner and request_id=v_request;
  if found then return jsonb_build_object('current',false,'revision',v_revision); end if;
  delete from atum_private.video_generation_demand where owner=p_owner;
  v_revision:=coalesce(c.revision,0)+1;
  insert into atum_private.video_generation_consents values(p_owner,'minimax-video-v1',v_locale,
   case when v_locale='vi' then '8b1ddba977956f6eb18788f37a8cf103324340cb4c4ccc8c9ca419c60a65d1f1' else 'c6a62b6ab9e77b2cf058c155b230005a2b4af01a91c27184fdc6185ada83a5ca' end,case when v_locale='vi' then '5edfc042a10c709893beb2f961fa06227cf62552ea7aac0b09c3b26b66e366ac' else '0f233f9f8402ed9dc5ed3e78370ac08ae1982ae865f1bcd257366648bb12f880' end,null,clock_timestamp(),v_revision)
  on conflict(owner) do update set revoked_at=clock_timestamp(),revision=excluded.revision;
  insert into atum_private.video_generation_revoke_receipts values(p_owner,v_request,v_revision);
  return jsonb_build_object('current',false,'revision',v_revision);
 elsif p_action is distinct from 'read' or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
 select * into c from atum_private.video_generation_consents where owner=p_owner;
 return jsonb_build_object('current',atum_private.video_consent_current(p_owner),
  'wordingVersion',c.wording_version,'provider','minimax','providerModel','minimax/hailuo-3-max',
  'locale',coalesce(c.locale,v_locale),'confirmedAt',c.confirmed_at,'revision',c.revision);
end $$;
revoke all on function atum_private.video_consent_current(uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.video_consent_current(uuid) to service_role;
revoke all on function atum.video_generation_consent(uuid,text,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.video_generation_consent(uuid,text,jsonb) to service_role;
-- Single admission predicate shared by selection and both pre/post-unseal checks.
create function atum_private.host_media_allowed(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb;
begin
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 return not (coalesce(selected->>'model'='google-protected',false) or coalesce(selected->'google_latched'='true'::jsonb,false)
  or exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched));
end $$;
revoke all on function atum_private.host_media_allowed(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.host_media_allowed(uuid,uuid,text,uuid,uuid,bigint) to service_role;
create table atum_private.video_generation_demand (
 owner uuid primary key references atum.principals(id), requested_at timestamptz not null
);
alter table atum_private.video_generation_demand enable row level security;
revoke all on atum_private.video_generation_demand from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum_private.video_funding_current(p_owner uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.video_consent_current(p_owner) and exists(select 1 from atum_private.agent_runtime r
 where r.owner=p_owner and r.runtime='hermes' and r.state='active' and r.desired='running'
 and not exists(select 1 from atum_private.google_agent_latches l where l.owner=r.owner and l.agent=r.agent)
 and not exists(select 1 from atum_private.agent_runtime_google_fences f where f.owner=r.owner and f.agent=r.agent and f.latched)) and exists(
 select 1 from atum_private.video_generation_demand where owner=p_owner and requested_at>clock_timestamp()-interval '30 minutes')
$$;
revoke all on function atum_private.video_funding_current(uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.video_funding_current(uuid) to service_role;
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_media text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected jsonb; policy jsonb; model jsonb; protected boolean; answer jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 selected:=atum.host_model_selection(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if p_media is null or p_media not in ('image','video','video_generate') then
  raise exception 'runtime_invalid';
 end if;
 -- Same durable latch predicate as 0505/0506, including ingress OFF.
 protected:=coalesce(selected->>'model'='google-protected',false) or coalesce(selected->'google_latched'='true'::jsonb,false)
  or exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 if protected then
  if p_media='video_generate' then raise exception 'media_protected_refused' using errcode='42501'; end if;
  -- Same shared predicate as protected chat, independent of witness freshness.
  if not atum_private.google_protected_route_available() then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
 end if;
 if p_media='video_generate' and not atum_private.video_consent_current(p_owner) then
  raise exception 'video_consent_required' using errcode='42501';
 end if;
 policy:=atum_private.host_media_policy();
 -- Preserve the complete 0506 envelope for unlatched agents, including policyVersion.
 if not protected then policy:=(policy-'protectedRouting')||jsonb_build_object('policyVersion','2026-11-17.1'); end if;
 select value into model from jsonb_array_elements(policy->'models')
  where value->>'alias'=policy->'mediaModels'->>p_media;
 if model is null then raise exception 'media_policy_unavailable'; end if;
 answer:=jsonb_build_object('provider','openrouter','model',model->>'alias',
  'providerModel',model->>'providerModel','inputModalities',model->'inputModalities',
  'outputModalities',model->'outputModalities','mediaModels',policy->'mediaModels','mediaPolicy',policy);
 if protected then
  if jsonb_typeof(policy#>array['protectedRouting',model->>'alias']) is distinct from 'array' then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  answer:=answer||jsonb_build_object('protected',true,'google_latched',true,'providerRouting',
   jsonb_build_object('zdr',true,'data_collection','deny','allow_fallbacks',false,
    'only',policy#>array['protectedRouting',model->>'alias']));
 end if;
 if p_media='video_generate' then
  insert into atum_private.video_generation_demand values(p_owner,clock_timestamp())
  on conflict(owner) do update set requested_at=excluded.requested_at;
  answer:=answer||jsonb_build_object('keyPurpose','video');
 end if;
 return answer;
end $$;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text) to service_role;


do $$ begin
 if coalesce(md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))),'') not in ('e6dcb6f334fcad77c7892e09ac8e46c2','a2a4fb728bba43e01ced78929464fa78') then
  raise exception '0508 predecessor drift: account eraser';
 end if;
end $$;
alter function atum_private.operator_erase_account_provider_location_state(uuid) rename to operator_erase_account_provider_location_state_pre_0508;
create function atum_private.operator_erase_account_provider_location_state(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior boolean; had boolean;
begin
 prior:=atum_private.operator_erase_account_provider_location_state_pre_0508(p_owner);
 select exists(select 1 from atum_private.video_generation_consents where owner=p_owner) into had;
 delete from atum_private.video_generation_demand where owner=p_owner;
 delete from atum_private.video_generation_revoke_receipts where owner=p_owner;
 delete from atum_private.video_generation_consents where owner=p_owner;
 return prior or had;
end $$;
revoke all on function atum_private.operator_erase_account_provider_location_state(uuid),atum_private.operator_erase_account_provider_location_state_pre_0508(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- Keep the original chat consumers deterministic when two purpose rows exist.
-- CREATE OR REPLACE preserves function identity and installed role grants.
do $purpose$
declare definition text; needle text;
begin
 needle:='where payer=p_owner and agent=p_agent and retired_at is null';
 definition:=pg_get_functiondef('atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text)'::regprocedure);
 if position(needle in definition)=0 then raise exception '0508 owner notice predecessor drift'; end if;
 execute replace(definition,needle,needle||' and purpose=''chat''');
 needle:='where payer=p_owner and (state->>''final'')::boolean is not true';
 definition:=pg_get_functiondef('atum.agent_runtime_signup_finish(uuid,uuid,uuid)'::regprocedure);
 if position(needle in definition)=0 then raise exception '0508 signup predecessor drift'; end if;
 execute replace(definition,needle,needle||' and k.purpose=''chat''');
end $purpose$;
-- Video custody is owner-scoped; it never pins its enrollment agent or seats.
do $scope$
declare definition text; signature text;
begin
 definition:=pg_get_functiondef('atum_private.hermes_runtime_finish_guard()'::regprocedure);
 if position('where agent=new.agent' in definition)=0 then raise exception '0508 finish guard drift'; end if;
 execute replace(definition,'where agent=new.agent','where purpose=''chat'' and agent=new.agent');
 foreach signature in array array['atum_private.hermes_due_seats(text)','atum_private.hermes_renew_seat(text,uuid,integer,bigint)'] loop
  definition:=pg_get_functiondef(signature::regprocedure);
  if position('k.key_hash=p_key' in definition)=0 then raise exception '0508 seat drift'; end if;
  execute replace(definition,'k.key_hash=p_key','k.purpose=''chat'' and k.key_hash=p_key');
 end loop;
end $scope$;
commit;
