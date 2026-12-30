-- Team Space email-bound invitations: additive 1.9 authority and a private,
-- unsent P1 outbox. SES delivery, feedback and landing behavior are P2.
--
-- Lock order:
--   create: actor/request -> inviter budget -> email fingerprint -> target person
--           (when present) -> company -> link/outbox
--   claim:  actor/request -> target person -> company -> link
-- The admission step reuses 0277's exact membership/link transaction through
-- one private helper; the public legacy route can never opt into email claim.
--
-- Rollback: supabase/rollbacks/0367_team_space_email_invitations.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.company_invite_links') is null
    or to_regprocedure('atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)') is null
    or to_regclass('atum_private.human_matrix_users') is null then
    raise exception '0367 requires Team Space administration and human Matrix identity authority';
  end if;
end $$;

alter table atum_private.company_invite_links
  add column binding_kind text not null default 'share' check(binding_kind in ('share','email')),
  add column email_fingerprint bytea,
  add column fingerprint_key_version smallint,
  add column claimed_by uuid references atum.principals(id),
  add column claimed_at timestamptz,
  add column terminal_at timestamptz,
  add constraint company_invite_links_email_binding check (
    (binding_kind='share' and email_fingerprint is null and fingerprint_key_version is null
      and claimed_by is null and claimed_at is null)
    or
    (binding_kind='email' and email_fingerprint is not null and octet_length(email_fingerprint)=32
      and fingerprint_key_version between 1 and 255 and max_uses=1
      and ((claimed_by is null and claimed_at is null) or (claimed_by is not null and claimed_at is not null)))
  );

create unique index company_invite_links_one_pending_email
  on atum_private.company_invite_links(company,email_fingerprint,fingerprint_key_version)
  where binding_kind='email' and claimed_at is null and revoked_at is null and terminal_at is null;
create index company_invite_links_email_claim
  on atum_private.company_invite_links(email_fingerprint,fingerprint_key_version,expires_at)
  where binding_kind='email' and claimed_at is null and revoked_at is null and terminal_at is null;

create table atum_private.company_email_invitation_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_workspaces(principal),
  email_fingerprint bytea not null check(octet_length(email_fingerprint)=32),
  fingerprint_key_version smallint not null check(fingerprint_key_version between 1 and 255),
  locale text not null check(locale in ('vi','en')),
  target_kind text not null check(target_kind in ('existing','pending')),
  invitation uuid not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request)
);
create index company_email_invitation_actor_budget
  on atum_private.company_email_invitation_requests(actor,created_at desc);

create table atum_private.company_email_claim_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  issuer text not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request)
);

create table atum_private.company_email_invitation_outbox (
  id uuid primary key,
  invitation uuid not null references atum_private.company_invite_links(id),
  delivery_generation integer not null default 1 check(delivery_generation>=1),
  email_fingerprint bytea not null check(octet_length(email_fingerprint)=32),
  fingerprint_key_version smallint not null check(fingerprint_key_version between 1 and 255),
  recipient_ciphertext bytea,
  token_ciphertext bytea,
  locale text not null check(locale in ('vi','en')),
  state text not null default 'queued' check(state in ('queued','cancelled')),
  attempts integer not null default 0 check(attempts>=0),
  due_at timestamptz not null default clock_timestamp(),
  lease_until timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(invitation,delivery_generation),
  check((state='queued')=(recipient_ciphertext is not null and token_ciphertext is not null))
);
create index company_email_invitation_outbox_target_budget
  on atum_private.company_email_invitation_outbox(email_fingerprint,fingerprint_key_version,created_at desc);

alter table atum_private.company_email_invitation_requests enable row level security;
alter table atum_private.company_email_claim_requests enable row level security;
alter table atum_private.company_email_invitation_outbox enable row level security;
revoke all on atum_private.company_email_invitation_requests,
  atum_private.company_email_claim_requests,
  atum_private.company_email_invitation_outbox
  from public,anon,authenticated,service_role;

-- Cheap authority preflight before the Shell performs any MAS email lookup.
create function atum.company_email_invitation_authorize(p_actor uuid,p_company uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
  return true;
end $$;

-- Preserve 0277's reviewed admission transaction under a private helper. The
-- email branch may be called only after verified-fingerprint matching. Ordinary
-- share redemption also goes through this helper; neither caller can select the
-- other's binding kind.
alter function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  rename to company_invite_link_command_pre_0367;
revoke all on function atum.company_invite_link_command_pre_0367(uuid,text,uuid,uuid,uuid,jsonb,text)
  from public,anon,authenticated,service_role;

create function atum_private.company_invite_link_admit(
  p_actor uuid,p_request uuid,p_token_digest text,p_email_claim boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_link atum_private.company_invite_links; v_result jsonb; v_role text;
begin
  select * into v_link from atum_private.company_invite_links where token_digest=p_token_digest;
  if not found then raise exception 'invite_link_unavailable'; end if;
  if p_email_claim is true and v_link.binding_kind<>'email'
    or p_email_claim is false and v_link.binding_kind<>'share' then
    raise exception 'email_invite_claim_required' using errcode='PT409';
  end if;
  if p_email_claim and (v_link.claimed_at is not null or v_link.terminal_at is not null) then
    raise exception 'invite_link_unavailable';
  end if;
  if p_email_claim and (
    (select count(*) from atum_private.company_memberships
      where member=p_actor and state in ('active','invited','revoking'))>=10
      and not exists(select 1 from atum_private.company_memberships where company=v_link.company and member=p_actor)
    or (select count(*) from atum_private.company_memberships
      where company=v_link.company and state in ('active','invited','revoking'))>=100
      and not exists(select 1 from atum_private.company_memberships where company=v_link.company and member=p_actor)
  ) then raise exception 'email_invite_capacity' using errcode='PT409'; end if;
  v_result:=atum.company_invite_link_command_pre_0367(
    p_actor,'redeem',null,null,p_request,jsonb_build_object('requestId',p_request),p_token_digest);
  if p_email_claim then
    -- 0277 now holds the company/link locks. Revalidate inviter authority under
    -- that fence; a demotion/revocation causes this whole admission to roll back.
    v_role:=atum_private.company_role_v13(v_link.created_by,v_link.company);
    if v_role not in ('owner','admin') then raise exception 'invite_link_unavailable'; end if;
    update atum_private.company_invite_links
      set claimed_by=p_actor,claimed_at=clock_timestamp(),terminal_at=clock_timestamp(),uses=max_uses
      where id=v_link.id and binding_kind='email' and claimed_at is null and terminal_at is null;
    if not found then raise exception 'invite_link_unavailable'; end if;
    update atum_private.company_email_invitation_outbox
      set state='cancelled',recipient_ciphertext=null,token_ciphertext=null,updated_at=clock_timestamp()
      where invitation=v_link.id and state='queued';
  end if;
  return v_result;
end $$;

create function atum.company_invite_link_command(
  p_actor uuid,p_operation text,p_company uuid,p_link uuid,p_request uuid,p_input jsonb,p_token_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_binding text;
  v_result jsonb;
begin
  if p_operation in ('preview','redeem') then
    select binding_kind into v_binding from atum_private.company_invite_links where token_digest=p_token_digest;
    if v_binding='email' then raise exception 'email_invite_claim_required' using errcode='PT409'; end if;
  end if;
  if p_operation='redeem' then
    return atum_private.company_invite_link_admit(p_actor,p_request,p_token_digest,false);
  end if;
  v_result:=atum.company_invite_link_command_pre_0367(
    p_actor,p_operation,p_company,p_link,p_request,p_input,p_token_digest);
  if p_operation='revoke' and exists(select 1 from atum_private.company_invite_links
      where id=p_link and binding_kind='email') then
    update atum_private.company_email_invitation_outbox
      set state='cancelled',recipient_ciphertext=null,token_ciphertext=null,updated_at=clock_timestamp()
      where invitation=p_link and state='queued';
  end if;
  return v_result;
end $$;

create function atum.company_email_invitation_create(
  p_actor uuid,p_company uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_target_matrix_user text,p_link uuid,p_token_digest text,p_recipient_ciphertext bytea,
  p_token_ciphertext bytea,p_locale text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_email_invitation_requests; v_role text; v_target uuid; v_handle text;
  v_invitation uuid; v_existing atum_private.company_invite_links; v_result jsonb; v_admin jsonb;
  v_has_existing boolean:=false;
begin
  if p_actor is null or p_company is null or p_request is null or p_link is null
    or p_email_fingerprint is null or octet_length(p_email_fingerprint)<>32
    or p_fingerprint_key_version not between 1 and 255 or p_locale not in ('vi','en')
    or p_token_digest !~ '^[0-9a-f]{64}$'
    or p_recipient_ciphertext is null or octet_length(p_recipient_ciphertext) not between 30 and 2048
    or p_token_ciphertext is null or octet_length(p_token_ciphertext) not between 30 and 2048
    or p_target_matrix_user is not null and (length(p_target_matrix_user)>1024
      or p_target_matrix_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
    then raise exception 'matrix_invalid'; end if;

  perform pg_advisory_xact_lock(hashtextextended('company-email-request:'||p_actor::text||':'||p_request::text,367));
  if exists(select 1 from atum_private.company_email_invitation_requests where request=p_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_email_invitation_requests where actor=p_actor and request=p_request;
  if found then
    if (v_prior.company,v_prior.email_fingerprint,v_prior.fingerprint_key_version,v_prior.locale)
      is distinct from (p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale)
      then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    if v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;

  -- Serialize both inviter windows before counting accepted commands.
  perform pg_advisory_xact_lock(hashtextextended('company-email-inviter:'||p_actor::text,367));
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '24 hours')>=20
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '1 hour')>=10
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-email-target:'||
    p_fingerprint_key_version::text||':'||encode(p_email_fingerprint,'hex'),367));

  if p_target_matrix_user is not null then
    select h.principal,atum_private.company_member_handle(h.principal) into v_target,v_handle
      from atum_private.human_matrix_users h
      join atum.principal_identities i on i.principal=h.principal and i.issuer=h.issuer and i.subject=h.mas_user
      join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
      where h.matrix_user=p_target_matrix_user
        and h.issuer=(select issuer from atum_private.company_workspaces where principal=p_company);
    if v_target is null or v_handle is null then raise exception 'email_invite_identity_unavailable'; end if;
    v_admin:=atum.company_admin_command(p_actor,'invitation-create',p_company,null,
      jsonb_build_object('requestId',p_request,'memberHandle',v_handle,'role','member'));
    v_invitation:=(v_admin#>>'{invitation,id}')::uuid;
    v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
      'mailStatus','accepted','expiresAt',v_admin#>'{invitation,expiresAt}','replayed',false);
    insert into atum_private.company_email_invitation_requests
      (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
      values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'existing',v_invitation,v_result);
    return v_result;
  end if;

  -- Expiry is made terminal under the target lock; no volatile now() appears in
  -- the uniqueness predicate.
  update atum_private.company_invite_links set terminal_at=clock_timestamp()
    where company=p_company and binding_kind='email' and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version and claimed_at is null
      and revoked_at is null and terminal_at is null and expires_at<=clock_timestamp();
  select * into v_existing from atum_private.company_invite_links
    where company=p_company and binding_kind='email' and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version and claimed_at is null
      and revoked_at is null and terminal_at is null;
  v_has_existing:=found;

  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;

  if v_has_existing then
    v_invitation:=v_existing.id;
    v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
      'mailStatus','accepted','expiresAt',extract(epoch from v_existing.expires_at)::bigint,'replayed',false);
    insert into atum_private.company_email_invitation_requests
      (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
      values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'pending',v_invitation,v_result);
    return v_result;
  end if;

  if (select count(*) from atum_private.company_invite_links
      where company=p_company and revoked_at is null and terminal_at is null
        and expires_at>clock_timestamp() and uses<max_uses)>=20
    then raise exception 'invite_link_limit_reached' using errcode='PT409'; end if;
  if (select count(*) from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
        and created_at>clock_timestamp()-interval '24 hours')>=3
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if exists(select 1 from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
        and created_at>clock_timestamp()-interval '1 hour')
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;

  insert into atum_private.company_invite_links
    (id,company,token_digest,created_by,expires_at,max_uses,binding_kind,email_fingerprint,fingerprint_key_version)
    values(p_link,p_company,p_token_digest,p_actor,clock_timestamp()+interval '7 days',1,
      'email',p_email_fingerprint,p_fingerprint_key_version)
    returning * into v_existing;
  insert into atum_private.company_email_invitation_outbox
    (id,invitation,email_fingerprint,fingerprint_key_version,recipient_ciphertext,token_ciphertext,locale)
    values(gen_random_uuid(),p_link,p_email_fingerprint,p_fingerprint_key_version,
      p_recipient_ciphertext,p_token_ciphertext,p_locale);
  v_invitation:=p_link;
  v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
    'mailStatus','accepted','expiresAt',extract(epoch from v_existing.expires_at)::bigint,'replayed',false);
  insert into atum_private.company_email_invitation_requests
    (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
    values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'pending',v_invitation,v_result);
  return v_result;
end $$;

create function atum.company_email_invitation_claim(
  p_actor uuid,p_issuer text,p_request uuid,p_fingerprints jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_email_claim_requests; v_link atum_private.company_invite_links;
  v_item jsonb; v_fingerprint bytea; v_version smallint; v_outcomes jsonb:='[]'::jsonb;
  v_state text; v_internal_request uuid; v_result jsonb;
begin
  if p_actor is null or p_request is null or p_issuer is null or length(p_issuer) not between 1 and 2048
    or jsonb_typeof(p_fingerprints)<>'array' or jsonb_array_length(p_fingerprints) not between 1 and 8
    then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_actor(p_actor);
  perform 1 from atum.principal_identities where principal=p_actor and issuer=p_issuer;
  if not found then raise exception 'matrix_denied'; end if;
  for v_item in select value from jsonb_array_elements(p_fingerprints) loop
    if jsonb_typeof(v_item)<>'object' or (select count(*) from jsonb_object_keys(v_item))<>2
      or not v_item ?& array['fingerprint','keyVersion']
      or left(v_item->>'fingerprint',2)<>E'\\x'
      or substr(v_item->>'fingerprint',3) !~ '^[0-9a-f]{64}$'
      or (v_item->>'keyVersion') !~ '^[0-9]{1,3}$'
      or (v_item->>'keyVersion')::integer not between 1 and 255 then raise exception 'matrix_invalid'; end if;
  end loop;

  perform pg_advisory_xact_lock(hashtextextended('company-email-claim:'||p_actor::text||':'||p_request::text,367));
  if exists(select 1 from atum_private.company_email_claim_requests where request=p_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_email_claim_requests where actor=p_actor and request=p_request;
  if found then
    if v_prior.issuer<>p_issuer then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    -- A stale success is never replay authority after removal or retirement.
    select coalesce(jsonb_agg(case when o->>'state' in ('claimed','settled') and not exists(
      select 1 from atum_private.company_invite_links l
      join atum_private.company_workspaces w on w.principal=l.company and w.retired_at is null
      join atum_private.company_memberships m on m.company=l.company and m.member=p_actor and m.state='active'
      where l.id=(o->>'invitationId')::uuid and l.claimed_by=p_actor)
      then jsonb_build_object('companyId',o->>'companyId','invitationId',o->>'invitationId',
        'state','unavailable','retryable',true) else o end),'[]'::jsonb)
      into v_outcomes from jsonb_array_elements(v_prior.result->'outcomes') o;
    return jsonb_build_object('schemaVersion',10,'outcomes',v_outcomes,'replayed',true);
  end if;

  for v_link in
    select distinct l.* from atum_private.company_invite_links l
    join jsonb_array_elements(p_fingerprints) f
      on l.email_fingerprint=decode(substr(f->>'fingerprint',3),'hex')
      and l.fingerprint_key_version=(f->>'keyVersion')::smallint
    where l.binding_kind='email' and l.claimed_at is null and l.revoked_at is null
      and l.terminal_at is null and l.expires_at>clock_timestamp()
    order by l.created_at,l.id
  loop
    begin
      v_internal_request:=gen_random_uuid();
      perform atum_private.company_invite_link_admit(p_actor,v_internal_request,v_link.token_digest,true);
      v_state:=case when exists(select 1 from atum_private.company_memberships
        where company=v_link.company and member=p_actor and state='active') then 'claimed' else 'settled' end;
      v_outcomes:=v_outcomes||jsonb_build_array(jsonb_build_object('companyId',v_link.company,
        'invitationId',v_link.id,'state',v_state,'retryable',false));
    exception when raise_exception or sqlstate 'PT409' or sqlstate 'PT429' then
      v_outcomes:=v_outcomes||jsonb_build_array(jsonb_build_object('companyId',v_link.company,
        'invitationId',v_link.id,'state',case when sqlerrm in ('invite_link_unavailable','matrix_denied')
          then 'unavailable' else 'capacity' end,'retryable',true));
    end;
  end loop;
  v_result:=jsonb_build_object('schemaVersion',10,'outcomes',v_outcomes,'replayed',false);
  insert into atum_private.company_email_claim_requests(actor,request,issuer,result)
    values(p_actor,p_request,p_issuer,v_result);
  return v_result;
end $$;

revoke all on function atum_private.company_invite_link_admit(uuid,uuid,text,boolean)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_email_invitation_authorize(uuid,uuid),
  atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text),
  atum.company_email_invitation_claim(uuid,text,uuid,jsonb),
  atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  from public,anon,authenticated;
grant execute on function atum.company_email_invitation_authorize(uuid,uuid),
  atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text),
  atum.company_email_invitation_claim(uuid,text,uuid,jsonb),
  atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  to service_role;

commit;
