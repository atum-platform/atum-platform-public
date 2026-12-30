-- Team Space authority: billing custody, privacy conversion, stale admission receipts, and the group DM cap.
begin;
set local lock_timeout='10s';

do $pre_wallet_guard$
declare v record;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_wallet_v2(uuid,uuid)','v','276f9cec3586b3ec37ac7960a0b1fdcf'),
    ('atum.company_proton_topup_owner_authorize(uuid,uuid)','v','d3bddae4ebf8405d5cfa3452b82330ce'),
    ('atum.company_proton_topup_create(uuid,uuid,jsonb,text)','v','e4f7cdb6b8813ae09d0c7a3c7a0e7091'),
    ('atum.company_proton_topup_order(uuid,uuid,uuid)','v','2da8157b53a5585e91d467d35e1db9c9')
  ) expected(signature,volatility,body_md5) loop
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5
      from pg_proc p where p.oid=to_regprocedure(v.signature);
    if v_volatility is distinct from v.volatility::"char" or v_body_md5 is distinct from v.body_md5 then
      raise exception '0577 apply refused: % differs from 0369',v.signature;
    end if;
  end loop;
end
$pre_wallet_guard$;

-- The current human owner is the sole provider checkout purchaser. Existing
-- orders keep attribution and provider reconciliation, including polling by
-- the active admin who started an in-flight order. Voluntary
-- contributions from a person's own Protons remain an independent operation.
create or replace function atum.company_wallet_v2(p_actor uuid,p_company uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_checkout boolean;v_revision bigint;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;
  select coalesce(checkout_open,false) into v_checkout from ledger.settings where singleton;
  select revision into v_revision from atum_private.company_funding_policy where company=p_company;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'unit','micro_proton',
    'balances',atum_private.company_wallet_balances_v2(p_company),
    'checkoutOpen',coalesce(v_checkout,false),'canTopUp',v_role='owner' and coalesce(v_checkout,false),
    'aiEnabled',atum_private.company_ai_enabled_for_wallet(p_company),
    'policyRevision',coalesce(v_revision,1));
end $$;

create or replace function atum.company_proton_topup_owner_authorize(p_actor uuid,p_company uuid) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- Serialize against the existing company-level ownership transfer.
  perform 1 from atum_private.company_workspaces
    where principal=p_company and retired_at is null for share;
  if not found or atum_private.company_role_v13(p_actor,p_company)<>'owner' then
    raise exception 'matrix_denied';
  end if;
  return true;
end $$;

create or replace function atum.company_proton_topup_create(
  p_actor uuid,p_company uuid,p_input jsonb,p_checkout_origin text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;v_pack atum_private.matrix_proton_topup_packs;v_order atum_private.matrix_proton_topup_orders;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'schemaVersion'<>'2'
    or coalesce(p_input->>'requestId','')!~'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    or coalesce(p_input->>'packId','')!~'^[a-z0-9][a-z0-9-]{0,63}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','packId'))
    or p_checkout_origin is null or p_checkout_origin!~'^https://[A-Za-z0-9.-]+(:[0-9]+)?$' then
    raise exception 'matrix_invalid';
  end if;
  perform atum.company_proton_topup_owner_authorize(p_actor,p_company);
  if not coalesce((select checkout_open from ledger.settings where singleton),false) then
    raise exception 'matrix_checkout_unavailable';
  end if;
  v_request:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('matrix-proton-topup:'||p_company::text,161));
  select * into v_order from atum_private.matrix_proton_topup_orders
    where owner=p_company and idempotency_key=v_request;
  if found then
    if v_order.payee_kind<>'company' or v_order.pack_id<>p_input->>'packId' then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_proton_topup_envelope(v_order);
  end if;
  select * into v_pack from atum_private.matrix_proton_topup_packs
    where id=p_input->>'packId' and active;
  if not found then raise exception 'matrix_invalid';end if;
  if exists(select 1 from atum_private.matrix_proton_topup_orders
      where owner=p_company and status in ('creating','pending')) then
    raise exception 'matrix_order_pending';
  end if;
  insert into atum_private.matrix_proton_topup_orders
    (owner,payee_kind,payee_principal,purchased_by,idempotency_key,pack_id,amount_vnd,
     paid_micro_protons,bonus_micro_protons,checkout_origin)
  values(p_company,'company',p_company,p_actor,v_request,v_pack.id,v_pack.amount_vnd,
    v_pack.paid_micro_protons,v_pack.bonus_micro_protons,p_checkout_origin)
  returning * into v_order;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;


create or replace function atum.company_proton_topup_order(p_actor uuid,p_company uuid,p_order uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare v_order atum_private.matrix_proton_topup_orders;v_role text;
begin
  if p_order is null then raise exception 'matrix_invalid';end if;
  perform 1 from atum_private.company_workspaces
    where principal=p_company and retired_at is null for share;
  if not found then raise exception 'matrix_denied';end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;
  select * into v_order from atum_private.matrix_proton_topup_orders
    where id=p_order and payee_kind='company' and payee_principal=p_company;
  if v_role='admin' and (not found or v_order.purchased_by is distinct from p_actor
      or v_order.status not in ('creating','pending')) then
    raise exception 'matrix_denied';
  end if;
  if not found then raise exception 'matrix_not_found';end if;
  return atum_private.company_proton_topup_envelope(v_order);
end $$;

do $post_wallet_guard$
declare v record;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_wallet_v2(uuid,uuid)','v','4ac3cb7e8ef68d47892440d871258046'),
    ('atum.company_proton_topup_owner_authorize(uuid,uuid)','v','9db722befb32c2efa317575bb8fd3613'),
    ('atum.company_proton_topup_create(uuid,uuid,jsonb,text)','v','730fe3c0aef69ce8e502f714b6f1fdba'),
    ('atum.company_proton_topup_order(uuid,uuid,uuid)','v','fc5449430d78dec31ace6dc40d3ec297')
  ) expected(signature,volatility,body_md5) loop
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5
      from pg_proc p where p.oid=to_regprocedure(v.signature);
    if v_volatility is distinct from v.volatility::"char" or v_body_md5 is distinct from v.body_md5 then
      raise exception '0577 apply refused: % differs from the expected replacement',v.signature;
    end if;
  end loop;
end
$post_wallet_guard$;

-- Both visibility modes use an invite-only, shared-history Matrix room. Public
-- means discoverable and joinable through company admission, never public on Matrix.
create function atum.company_channel_set_visibility(
  p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  c atum_private.company_channels;
  prior atum_private.company_channel_v14_requests;
  actor_role text;
  request_id uuid;
  desired text;
  result jsonb;
begin
  if p_actor is null or p_company is null or p_channel is null
    or jsonb_typeof(p_input) is distinct from 'object'
    or not (p_input ?& array['requestId','visibility','expectedChannelGeneration'])
    or p_input - array['requestId','visibility','expectedChannelGeneration'] <> '{}'::jsonb
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'visibility','') not in ('public','private')
    or jsonb_typeof(p_input->'expectedChannelGeneration') is distinct from 'number'
    or p_input->>'expectedChannelGeneration' !~ '^[1-9][0-9]{0,15}$'
    or (p_input->>'expectedChannelGeneration')::numeric > 9007199254740991
  then raise exception 'matrix_invalid'; end if;

  request_id := (p_input->>'requestId')::uuid;
  desired := p_input->>'visibility';
  perform pg_advisory_xact_lock(hashtextextended('channel-v14:'||p_actor::text||':'||request_id::text,278));
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  actor_role := atum_private.company_role_v13(p_actor,p_company);

  select * into c from atum_private.company_channels where company=p_company and id=p_channel for update;
  if not found then raise exception 'channel_unavailable'; end if;
  if not atum_private.company_channel_audience(p_actor,p_company,p_channel)
    then raise exception 'channel_unavailable'; end if;
  if actor_role not in ('owner','admin') and (desired='public' or c.created_by<>p_actor)
    then raise exception 'matrix_denied'; end if;

  select * into prior from atum_private.company_channel_v14_requests where request=request_id;
  if found then
    if (prior.actor,prior.company,prior.channel,prior.operation,prior.input) is distinct from
       (p_actor,p_company,p_channel,'set_visibility'::text,p_input)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_set(prior.result,'{replayed}','true');
  end if;

  if c.generation<>(p_input->>'expectedChannelGeneration')::bigint
    then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
  if c.state='archived' then raise exception 'channel_archived' using errcode='PT409'; end if;
  if (c.system_key='default' or c.onboarding_role='random') and desired='private'
    then raise exception 'default_channel_protected' using errcode='PT409'; end if;
  if c.visibility<>desired then
    begin
      update atum_private.company_channels set visibility=desired,
        generation=generation+1,metadata_revision=metadata_revision+1
        where company=p_company and id=p_channel returning * into c;
    exception when unique_violation then
      raise exception 'channel_name_conflict' using errcode='PT409';
    end;
  end if;
  result := jsonb_build_object('schemaVersion',1,'channelId',p_channel,'visibility',c.visibility,
    'channelGeneration',c.generation,'metadataRevision',c.metadata_revision,'replayed',false);
  begin
    return atum_private.company_channel_v14_store(p_actor,request_id,'set_visibility',p_company,p_channel,p_input,result);
  exception when unique_violation then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end;
end $$;
revoke all on function atum.company_channel_set_visibility(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.company_channel_set_visibility(uuid,uuid,uuid,jsonb) to service_role;

-- Preserve old attachment references in immutable Matrix events. Fresh writes
-- still assert the current visibility. Both old and new reads require the
-- current admission and the exact persisted file reference or download grant.
create or replace function atum_private.company_file_target_assert_v12(p_actor uuid,p_company uuid,p_audience jsonb,
  p_viewer_epoch bigint,p_audience_generation bigint,p_write boolean) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_epoch bigint; v_kind text; v_target uuid; c atum_private.company_channels;
  cv atum_private.company_conversations;
begin
  if p_actor is null or p_company is null or p_audience is null or jsonb_typeof(p_audience)<>'object'
    or p_viewer_epoch is null or p_viewer_epoch<1 or p_audience_generation is null or p_audience_generation<1
    then raise exception 'target_mismatch' using errcode='PT409'; end if;
  select admission_epoch into v_epoch from atum_private.company_memberships
    where company=p_company and member=p_actor and state='active';
  if not found then raise exception 'audience_revoked' using errcode='42501'; end if;
  if v_epoch<>p_viewer_epoch then raise exception 'admission_epoch_stale' using errcode='PT409'; end if;
  v_kind:=p_audience->>'kind';
  if v_kind='channel' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_audience) k)
        is distinct from array['channel_id','kind','visibility']::text[]
      or coalesce(p_audience->>'channel_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or p_audience->>'visibility' not in ('public','private') then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    v_target:=(p_audience->>'channel_id')::uuid;
    if not atum_private.company_channel_audience(p_actor,p_company,v_target)
      then raise exception 'audience_revoked' using errcode='42501'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=v_target;
    if not found or p_write and c.visibility<>p_audience->>'visibility' then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    if p_write and c.state<>'active' then
      raise exception 'audience_revoked' using errcode='42501';
    end if;
  elsif v_kind='conversation' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_audience) k)
        is distinct from array['conversation_id','kind']::text[]
      or coalesce(p_audience->>'conversation_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    v_target:=(p_audience->>'conversation_id')::uuid;
    if not atum_private.company_conversation_audience(p_actor,p_company,v_target)
      then raise exception 'audience_revoked' using errcode='42501'; end if;
    select * into cv from atum_private.company_conversations where company=p_company and id=v_target;
    if not found then raise exception 'target_mismatch' using errcode='PT409'; end if;
    if p_write and cv.state='read_only' then
      raise exception 'audience_revoked' using errcode='42501';
    end if;
  else raise exception 'target_mismatch' using errcode='PT409'; end if;
end $$;

-- A native client may reconnect with an old successful join/accept request.
-- Recheck its exact admission incarnation under the predecessor's company lock.
alter function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)
  rename to company_channel_command_v14_pre_0577;
revoke all on function atum.company_channel_command_v14_pre_0577(uuid,uuid,uuid,jsonb) from public,anon,authenticated,service_role;
create function atum.company_channel_command_v14(p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  result jsonb;
  operation text := p_input->>'operation';
  request_id uuid;
  channel_visibility text;
  invitation_id uuid;
begin
  if operation in ('join','accept','decline') and p_actor is not null and p_company is not null
    and p_channel is not null and jsonb_typeof(p_input->'requestId')='string' then
    -- The predecessor compares generations before checking privacy. Take its
    -- lock order and conceal unoffered private channels before that comparison.
    request_id := (p_input->>'requestId')::uuid;
    perform pg_advisory_xact_lock(hashtextextended('channel-v14:'||p_actor::text||':'||request_id::text,278));
    perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    perform atum_private.company_role_v13(p_actor,p_company);
    select visibility into channel_visibility from atum_private.company_channels
      where company=p_company and id=p_channel;
    if not found then raise exception 'channel_unavailable'; end if;
    if channel_visibility='private' and operation='decline' then
      begin
        invitation_id := (p_input->>'invitationId')::uuid;
      exception when invalid_text_representation then
        raise exception 'channel_unavailable';
      end;
    end if;
    if channel_visibility='private'
      and (operation='decline' or not atum_private.company_channel_audience(p_actor,p_company,p_channel))
      and (operation='join' or not exists(
        select 1 from atum_private.company_channel_invitations i
        join atum_private.company_channel_admissions a on a.company=i.company and a.channel=i.channel
          and a.member=i.member and a.generation=i.admission_generation
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
        where i.company=p_company and i.channel=p_channel and i.member=p_actor
          and i.state='pending' and i.expires_at>clock_timestamp()
          and a.state='invited' and a.membership_epoch=m.admission_epoch and m.state='active'
          and (operation='accept' or i.id=invitation_id)
      )) then raise exception 'channel_unavailable'; end if;
  end if;

  result := atum.company_channel_command_v14_pre_0577(p_actor,p_company,p_channel,p_input);
  if result->'replayed'='true'::jsonb and operation in ('join','accept') and not exists(
    select 1 from atum_private.company_channel_admissions a
    join atum_private.company_memberships m on m.company=a.company and m.member=a.member
    where a.company=p_company and a.channel=p_channel and a.member=p_actor
      and a.state='active' and m.state='active' and a.membership_epoch=m.admission_epoch
      and a.generation=(result#>>'{admission,admissionGeneration}')::bigint
      and a.membership_epoch=(result#>>'{admission,admissionEpoch}')::bigint
  ) then raise exception 'channel_unavailable'; end if;
  return result;
end $$;
revoke all on function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb) to service_role;

-- Mattermost server model ChannelGroupMaxUsers=8, including the initiator.
-- The immutable participant set's parent is locked by the open command's
-- upsert. Existing nine-person rooms and receipt replays remain readable.
create function atum_private.company_conversation_check_new_size() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if exists(select 1 from new_participants n
    where (select count(*) from atum_private.company_conversation_participants p
      where p.company=n.company and p.conversation=n.conversation)>8)
    then raise exception 'participant_limit' using errcode='PT409'; end if;
  return null;
end $$;
revoke all on function atum_private.company_conversation_check_new_size() from public,anon,authenticated,service_role;
create trigger company_conversation_check_new_size
after insert on atum_private.company_conversation_participants
referencing new table as new_participants
for each statement execute function atum_private.company_conversation_check_new_size();

commit;
