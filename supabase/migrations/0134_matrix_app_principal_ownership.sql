-- Dark Matrix app-identity prerequisite. Reuse the canonical pairwise subject
-- and installation tables; no shadow auth.users identity, link or launch grant.
-- Legacy ownership columns are temporary until the coordinated M4 cutover.
begin;

alter table atum.app_subjects
  add column principal uuid references atum.principals(id) on delete restrict,
  add constraint app_subjects_principal_binding_key unique(id,app_id,principal);
alter table atum.app_installations
  add column principal uuid references atum.principals(id) on delete restrict,
  add constraint app_installations_principal_binding_fk
    foreign key(subject_id,app_id,principal)
    references atum.app_subjects(id,app_id,principal) on delete restrict
    deferrable initially immediate,
  -- MATCH SIMPLE owner FKs do not protect tombstones with null owners.
  add constraint app_installations_subject_app_fk
    foreign key(subject_id,app_id) references atum.app_subjects(id,app_id);

alter table atum.app_subjects drop constraint app_subjects_check1;
alter table atum.app_subjects add constraint app_subjects_owner_state_check check (
  (status='active' and num_nonnulls(user_id,principal)=1 and is_primary
    and superseded_by_subject_id is null and merged_at is null and deleted_at is null)
  or (status='merged_alias' and user_id is not null and principal is null and not is_primary
    and superseded_by_subject_id is not null and merged_at is not null and deleted_at is null)
  or (status='deleted' and user_id is null and principal is null and not is_primary and deleted_at is not null)
);
alter table atum.app_installations drop constraint app_installations_check1;
alter table atum.app_installations add constraint app_installations_owner_state_check check (
  (status='active' and num_nonnulls(user_id,principal)=1 and merged_into_installation_id is null
    and revoked_at is null and merged_at is null and deleted_at is null)
  or (status='revoked' and num_nonnulls(user_id,principal)=1 and merged_into_installation_id is null
    and revoked_at is not null and merged_at is null and deleted_at is null)
  or (status='merged' and user_id is not null and principal is null and merged_into_installation_id is not null
    and merged_at is not null and deleted_at is null)
  or (status='deleted' and user_id is null and principal is null and deleted_at is not null)
);

create unique index app_subjects_primary_principal_app_key
  on atum.app_subjects(app_id,principal) where status='active' and is_primary and principal is not null;
create unique index app_installations_live_principal_app_key
  on atum.app_installations(app_id,principal) where status in ('active','revoked') and principal is not null;
create index app_subjects_principal_idx on atum.app_subjects(principal) where principal is not null;
create index app_installations_principal_idx on atum.app_installations(principal) where principal is not null;

-- This trigger belongs to legacy user-addressed chat. Its null actor filter
-- means "all users", not "a Matrix principal". Never let principal retirement
-- revoke another identity domain's jobs; Matrix dispatch uses its own ledger.
drop trigger addressed_subject_authority_changed on atum.app_subjects;
create trigger addressed_subject_authority_changed after update of status,user_id,is_primary on atum.app_subjects
  for each row when (old.user_id is not null)
  execute function atum_private.addressed_app_authority_changed();

-- Never convert a legacy row or reassign a Matrix identity. A future explicit
-- retirement may clear the principal only as part of an ownerless tombstone.
create function atum.guard_app_principal_owner() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.principal is distinct from old.principal
    and not (old.principal is not null and new.principal is null
      and new.user_id is null and new.status='deleted') then
    raise exception 'app_principal_owner_is_immutable' using errcode='22023';
  end if;
  return new;
end $$;
create trigger app_subjects_principal_owner_guard before update on atum.app_subjects
  for each row execute function atum.guard_app_principal_owner();
create trigger app_installations_principal_owner_guard before update on atum.app_installations
  for each row execute function atum.guard_app_principal_owner();
revoke all on function atum.guard_app_principal_owner() from public,anon,authenticated,service_role;

create function atum.matrix_app_installation(p_principal uuid,p_app uuid)
returns table(installation_id uuid,app_subject_id uuid,subject_token text,installation_status text)
language plpgsql security definer set search_path='' as $$
declare s atum.app_subjects; i atum.app_installations;
begin
  if p_principal is null or p_app is null then raise exception 'matrix_invalid'; end if;
  -- Serialize same-owner/app creation without sharing a legacy-user lock key.
  perform pg_advisory_xact_lock(hashtextextended('atum.identity.p:'||p_app::text||':'||p_principal::text,0));
  perform 1 from atum.principals p join atum.principal_identities identity on identity.principal=p.id
    where p.id=p_principal and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.apps app join atum.app_versions version on version.id=app.active_version_id and version.app_id=app.id
    where app.id=p_app and app.status='active' and version.status='approved' and version.conformance_status='passed'
    for share of app,version;
  if not found then raise exception 'matrix_denied'; end if;

  select * into s from atum.app_subjects subject
    where subject.app_id=p_app and subject.principal=p_principal and subject.status='active' and subject.is_primary
    for update;
  if found then
    select * into i from atum.app_installations installation where installation.subject_id=s.id for update;
    if not found then raise exception 'matrix_conflict'; end if;
    -- Resolving identity is not reconnect consent. Never revive a revoked row.
    if i.status<>'active' then raise exception 'matrix_denied'; end if;
  else
    insert into atum.app_subjects(app_id,principal,subject_token)
      values(p_app,p_principal,atum.new_pairwise_subject_token()) returning * into s;
    insert into atum.app_installations(app_id,principal,subject_id)
      values(p_app,p_principal,s.id) returning * into i;
    perform atum.record_app_identity_event(p_app,null,null,null,s.id,null,
      'subject_created','subject-created:'||s.id::text,'{}'::jsonb);
    perform atum.record_app_identity_event(p_app,null,null,i.id,s.id,null,
      'installation_created','installation-created:'||i.id::text,'{}'::jsonb);
  end if;
  return query select i.id,s.id,s.subject_token,i.status;
end $$;
revoke all on function atum.matrix_app_installation(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_app_installation(uuid,uuid) to service_role;
comment on function atum.matrix_app_installation(uuid,uuid) is
  'Service-only Matrix principal identity preparation. Not app membership, account linking, launch eligibility or consent.';
commit;
