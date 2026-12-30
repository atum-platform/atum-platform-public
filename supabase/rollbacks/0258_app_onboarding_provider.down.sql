-- Roll back 0258 only before any iOS onboarding fact exists.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum.app_link_initiations where origin='ios')
    or exists(select 1 from atum_private.app_bot_consents where accepted_via='ios') then
    raise exception '0258 rollback refused: iOS onboarding facts exist';
  end if;
end $guard$;

drop function atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text);

drop function atum.app_bot_consent(uuid,text,integer,text);
drop function atum.app_bot_consent(uuid,text,integer,text,text);
create function atum.app_bot_consent(p_principal uuid,p_slug text,p_version integer,p_locale text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found or p_locale !~ '^[A-Za-z0-9-]{2,32}$'
    then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  if p_version<>b.disclosure_version
    then raise exception 'disclosure_version_stale' using errcode='PT409'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active')
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  insert into atum_private.app_bot_consents(
    principal,app_id,disclosure_version,locale,accepted_via,revoked_at)
  values(p_principal,b.app_id,p_version,p_locale,'desktop',null)
  on conflict(principal,app_id) do update set
    disclosure_version=excluded.disclosure_version,locale=excluded.locale,
    accepted_at=clock_timestamp(),revoked_at=null;
  return atum.app_bot_status(p_principal,p_slug);
end $$;
revoke all on function atum.app_bot_consent(uuid,text,integer,text) from public,anon,authenticated;
grant execute on function atum.app_bot_consent(uuid,text,integer,text) to service_role;

alter table atum_private.app_bot_consents
  drop constraint app_bot_consents_accepted_via_check,
  add constraint app_bot_consents_accepted_via_check check (accepted_via='desktop');

create or replace function atum.matrix_issue_app_link_initiation_v2(
  target_principal uuid,target_app_id uuid,candidate_origin text,candidate_ticket_hash text,
  candidate_provider_attempt_hash text,candidate_redirect_uri text,
  ticket_ttl_seconds integer default 120,binding_ttl_seconds integer default 1800)
returns jsonb language plpgsql security definer set search_path='' as $$
declare issued jsonb;
begin
  if candidate_origin is distinct from 'desktop'
    or not atum_private.valid_matrix_link_return(candidate_redirect_uri,'desktop')
    then raise exception 'link_initiation_invalid_request' using errcode='22023'; end if;
  issued:=atum_private.issue_app_link_initiation_v2_owned(null,target_principal,target_app_id,candidate_origin,
    candidate_ticket_hash,candidate_provider_attempt_hash,ticket_ttl_seconds,binding_ttl_seconds);
  update atum.app_link_initiations set return_redirect_uri=candidate_redirect_uri
    where id=(issued->>'initiation_id')::uuid;
  return issued;
end $$;
revoke all on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)
  from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)
  to service_role;

alter table atum.app_link_initiations
  drop constraint app_link_initiations_origin_check,
  drop constraint matrix_return_owner,
  drop constraint matrix_return_uri_valid,
  add constraint app_link_initiations_origin_check check (origin in ('desktop','browser')),
  add constraint matrix_return_owner check (
    return_redirect_uri is null or (principal is not null and origin='desktop')),
  add constraint matrix_return_uri_valid check (
    return_redirect_uri is null or atum_private.valid_matrix_link_return(return_redirect_uri));

drop function atum_private.valid_matrix_link_return(text,text);
create or replace function atum_private.valid_matrix_link_return(uri text) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/atum/app-link/[A-Za-z0-9_-]{43}$'
    and case when uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/' then
      split_part(split_part(uri,'/',3),':',2)::integer between 1024 and 65535 else false end,false);
$$;
revoke all on function atum_private.valid_matrix_link_return(text) from public,anon,authenticated,service_role;

commit;
