-- 0441: the current-owner language the cloud controller words fallback bodies in (owner 2026-11-10,
-- LOCALE-HARDCODED-1110; audit _atum-ops-scratch-1019/audits/2026-11-10-locale-hardcoded-audit.md, S1 step 2).
--
-- A headless controller cannot read a human's Matrix account data (an agent's identity would read the
-- AGENT's account data) and cannot know an English Mac's language. This stores ONE current value per
-- owner, reported best effort by the owner's own authenticated clients, and delivers it on the controller
-- assignment beside ownerTimeZone (0247) and ownerLocation (0333). It is a server PROJECTION of the setting
-- the desktop already owns (Matrix account data io.atum.desktop.language, apps/desktop
-- src/matrix/display-preferences.ts), not a second user-facing setting. The older SQL
-- account_preferences.snapshot.app.language (0124, vi/en only, auth.users-keyed) is not reused: its principal-keyed
-- rows are fenced to pet data by 0205's matrix_scope check and share one revision with pet writers, so a
-- language write there would bump every pet revision; nothing writes it for the Matrix desktop. It is left untouched.
--
-- The five languages the desktop ships (DESKTOP_LOCALES): en, vi, ja, zh, zh-hant. The wire id is the desktop's
-- (a phone maps Traditional Chinese to zh-hant at the boundary).
--
-- Precedence (explicit > first confirmed supported effective language > the documented legacy default vi):
--   * 'explicit'  - the language the owner chose in the app. The latest explicit report wins; it replaces anything.
--   * 'reported'  - the supported effective (system) language of a client for an owner who never chose. The FIRST
--                   reported value is kept; later reports and every report after an explicit choice are ignored
--                   (a real choice is never overwritten by a guess, and a second Mac does not flip the first).
--   * no row      - the controller keeps its configured legacy default (vi). Never inferred from the time zone,
--                   a consent language, an onboarding language or a pair language.
-- The report returns the language now stored, so a client can tell its own value was kept from another one winning.
--
-- A changed language touches the owner's non-revoked cloud enrollments so 0159's cloud_enrollment_change trigger
-- advances change_id and the controller's next assignments poll (<= 5 s) sees it. A report that stores nothing new
-- writes nothing and bumps nothing. No history and no per-device row. A language word the controller already
-- sealed into an outbox intent is not rewritten here; the controller keeps its retry body.
--
-- The assignments feed is 0333's body verbatim plus exactly one jsonb pair; jsonb_strip_nulls removes it for an owner
-- with no row, so that assignment is byte-identical to 0333's output. The reader is the controller's existing
-- assignment credential (cloud_controller_current): no new route, no new grant, no profile or credential data.
--
-- Erasure is explicit, never an FK cascade: the principal is retained as a tombstone. atum.owner_language_erase(uuid)
-- is wired into 0337's account-erasure step (atum_private.operator_erase_account_provider_location_state), which is
-- extended here without replacing Apple's token tombstoning or its retained predecessor.
--
-- Depends on the Apple 0439/0440 wrapper after 0438, plus 0159, 0233, 0247, 0333 and 0337.
-- Allocated 0441 after the Apple migrations; the assembled I1A ceiling is 0442.
-- Rollback: supabase/rollbacks/0441_owner_language.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.cloud_enrollments') is null then
    raise exception '0441 refused: 0159 (cloud execution authority) must be applied first';
  end if;
  if to_regclass('atum_private.owner_locations') is null then
    raise exception '0441 refused: 0333 (owner location) must be applied first';
  end if;
  if to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)') is null then
    raise exception '0441 refused: 0233 (mobile agent lifecycle) must be applied first';
  end if;
  if to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)') is null then
    raise exception '0441 refused: 0337 (account erasure step) must be applied first';
  end if;
end $$;

do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))) is distinct from 'b54548101f2170a57a72e4fefc6e199c' then
    raise exception '0441 predecessor drift: Apple account eraser (apply 0439 and 0440 first)';
  end if;
end $$;

create table atum_private.owner_languages (
  owner uuid primary key references atum.principals(id),
  language text not null check (language in ('en','vi','ja','zh','zh-hant')),
  source text not null check (source in ('explicit','reported'))
);
alter table atum_private.owner_languages enable row level security;
revoke all on atum_private.owner_languages from public,anon,authenticated,service_role;

create function atum.owner_language_report(p_owner uuid,p_language text,p_source text) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_language text; v_changed integer; v_known boolean;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  -- A value outside the closed sets is ignored, never stored, and tells the caller nothing was kept.
  if p_language is null or p_language not in ('en','vi','ja','zh','zh-hant')
    or p_source is null or p_source not in ('explicit','reported') then return null; end if;
  -- Serialize before the prior-value read, even when no language row exists yet.
  perform 1 from atum.principals p where p.id=p_owner for update;
  if not found then raise exception 'matrix_denied'; end if;
  select l.language into v_language from atum_private.owner_languages l where l.owner=p_owner;
  v_known:=found;
  if p_source='reported' then
    -- First confirmed effective language only: an existing row, explicit or not, is kept.
    if v_known then return v_language; end if;
    insert into atum_private.owner_languages(owner,language,source) values(p_owner,p_language,'reported')
      on conflict (owner) do nothing;
    get diagnostics v_changed=row_count;
    if v_changed=0 then
      -- A concurrent report committed first: it is the first one.
      select l.language into v_language from atum_private.owner_languages l where l.owner=p_owner;
      return v_language;
    end if;
  else
    -- The latest explicit choice wins; concurrent reports already hold the retained principal row lock.
    insert into atum_private.owner_languages(owner,language,source) values(p_owner,p_language,'explicit')
      on conflict (owner) do update set language=excluded.language,source='explicit'
        where atum_private.owner_languages.language is distinct from excluded.language
          or atum_private.owner_languages.source is distinct from 'explicit';
    get diagnostics v_changed=row_count;
    -- Only a changed language is worth waking the controller: promoting a reported value to explicit is bookkeeping.
    if v_changed>0 and v_known and v_language=p_language then v_changed:=0; end if;
  end if;
  if v_changed>0 then
    -- 0159's trigger advances change_id on every update of a non-revoked enrollment.
    update atum_private.cloud_enrollments e set updated_at=clock_timestamp()
      where e.owner=p_owner and e.kind='cloud' and e.state<>'revoked';
  end if;
  return p_language;
end $$;

-- 0333:201-230 verbatim (the assignments feed), plus exactly one jsonb pair: ownerLanguage.
create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'ownerTimeZone',(select z.zone from atum_private.owner_time_zones z where z.owner=e.owner),
      'ownerLocation',(select case when l.enabled and coalesce(l.city,l.region,l.country) is not null
          then jsonb_strip_nulls(jsonb_build_object('city',l.city,'region',l.region,'country',l.country))
        end from atum_private.owner_locations l where l.owner=e.owner),
      'ownerLanguage',(select g.language from atum_private.owner_languages g where g.owner=e.owner),
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

create function atum.owner_language_erase(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  delete from atum_private.owner_languages l where l.owner=p_owner;
  return found;
end $$;

-- Preserve Apple's tombstoning and retained eraser, then erase the owner-language projection.
create or replace function atum_private.operator_erase_account_provider_location_state(p_owner uuid)
returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
      declare language_erased boolean; prior_erased boolean;
      begin
        -- Keep the wrapped eraser's own error for an absent principal.
        if p_owner is null then raise exception 'matrix_invalid'; end if;
        perform atum_private.apple_tombstone_account(p_owner);
        prior_erased:=atum_private.operator_erase_account_provider_location_state_pre_apple(p_owner);
        language_erased:=atum.owner_language_erase(p_owner);
        return prior_erased or language_erased;
      end $$;

revoke all on function atum.owner_language_report(uuid,text,text),atum.owner_language_erase(uuid)
  from public,anon,authenticated;
grant execute on function atum.owner_language_report(uuid,text,text),atum.owner_language_erase(uuid)
  to service_role;

revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

revoke all on function atum_private.operator_erase_account_provider_location_state(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
