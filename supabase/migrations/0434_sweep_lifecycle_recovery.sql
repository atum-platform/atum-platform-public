-- 0434: repair first-run quiet gating, bounded warm-up expiry and truthful diagnostics.
-- No historical nudge replay, grants, budget increases or held-migration dependency.
begin;
set local lock_timeout='10s';

-- Keep exact predecessor definitions for guarded rollback; no ledger/outcome rows are removed.
create table atum_private.sweep_lifecycle_rollback_0434(signature text primary key,definition text not null,applied_md5 text);
revoke all on atum_private.sweep_lifecycle_rollback_0434 from public,anon,authenticated,service_role;
insert into atum_private.sweep_lifecycle_rollback_0434(signature,definition)
select signature,pg_get_functiondef(to_regprocedure(signature)) from unnest(array[
'atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)',
'atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)',
'atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)',
'atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)',
'atum_private.agent_sweep_recover_expired(uuid)',
'atum_private.agent_sweep_cancel_claim(uuid,text,timestamp with time zone)',
'atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)',
'atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)',
'atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)',
'atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb)',
'atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamp with time zone)',
'atum_private.agent_sweep_claim_v11_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamp with time zone,jsonb,jsonb,boolean)',
'atum_private.agent_sweep_expire_pending()',
'atum.agent_sweep_pending_publications(integer)',
'atum_private.agent_sweep_warmup_setting_change()',
'atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)',
'atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid)']) signature;


do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)');
 if md5(body) is distinct from 'c2291970a49dccb2177ece96f5935b4c' then raise exception '0434 predecessor drift: agent_sweep_cloud_dispatch_v11'; end if;
 if position($old$    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_cloud_dispatch_v11'; end if;
 execute replace(definition,$old$    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$,$new$    or (not (o.kind='warmup_nudge' and p_input->'activity'->'lastOwnerEvent'='null'::jsonb
      and p_input->'activity'->'lastDialogueAt'='null'::jsonb)
      and (p_input->'activity'->'lastDialogueAt'='null'::jsonb
        or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint)) then$new$);
end $patch$;

do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)');
 if md5(body) is distinct from '97830ebb208416955a83440e7fa57449' then raise exception '0434 predecessor drift: agent_sweep_cloud_dispatch_v2'; end if;
 if position($old$    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_cloud_dispatch_v2'; end if;
 execute replace(definition,$old$    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$,$new$    or (not (o.kind='warmup_nudge' and p_input->'activity'->'lastOwnerEvent'='null'::jsonb
      and p_input->'activity'->'lastDialogueAt'='null'::jsonb)
      and (p_input->'activity'->'lastDialogueAt'='null'::jsonb
        or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint)) then$new$);
end $patch$;

do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)');
 if md5(body) is distinct from '6bb488944222f7be96f81d74af90060b' then raise exception '0434 predecessor drift: agent_sweep_native_dispatch_v11'; end if;
 if position($old$    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_native_dispatch_v11'; end if;
 execute replace(definition,$old$    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$,$new$    or (not (o.kind='warmup_nudge' and req->'activity'->'lastOwnerEvent'='null'::jsonb
      and req->'activity'->'lastDialogueAt'='null'::jsonb)
      and (req->'activity'->'lastDialogueAt'='null'::jsonb
        or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint)) then$new$);
end $patch$;

do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)');
 if md5(body) is distinct from '9d0c38b7a8754cca730f70289b172437' then raise exception '0434 predecessor drift: agent_sweep_native_dispatch_v2'; end if;
 if position($old$    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_native_dispatch_v2'; end if;
 execute replace(definition,$old$    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then$old$,$new$    or (not (o.kind='warmup_nudge' and req->'activity'->'lastOwnerEvent'='null'::jsonb
      and req->'activity'->'lastDialogueAt'='null'::jsonb)
      and (req->'activity'->'lastDialogueAt'='null'::jsonb
        or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint)) then$new$);
end $patch$;

do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_recover_expired(uuid)');
 if md5(body) is distinct from '21ef4afa2a92d9cdb01664d13eb10071' then raise exception '0434 predecessor drift: agent_sweep_recover_expired'; end if;
 if position($old$  if o.state='claimed' then$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_recover_expired'; end if;
 execute replace(definition,$old$  if o.state='claimed' then$old$,$new$  -- Expired warm-up work follows the same bounded release and metering path as an
  -- executor's invalid result; never manufacture a legacy settlement or strand its index.
  if o.kind='warmup_nudge' then
    perform case when o.sweep_protocol_profile='atum.agent-sweep/2' then
      atum_private.agent_sweep_release_v2(o.owner,o.agent,o.execution_home,o.lease_token,
        jsonb_build_object('profile',o.sweep_protocol_profile,'operation','release',
          'occurrenceId',o.id,'leaseToken',o.lease_token,'reason','ambiguous_submission',
          'usage',jsonb_build_object('computeSeconds',case when o.state='dispatched' then 1800 else 0 end,
            'modelAttempts',case when o.state='dispatched' then 1 else 0 end,
            'inputTokens',0,'outputTokens',0,'modelMicroProtons',coalesce(o.sweep_model_hold_micro_protons,0))))
      else atum_private.agent_sweep_release_v11(o.owner,o.agent,o.execution_home,o.lease_token,
        jsonb_build_object('profile',o.sweep_protocol_profile,'operation','release',
          'occurrenceId',o.id,'leaseToken',o.lease_token,'reason','ambiguous_submission',
          'usage',jsonb_build_object('computeSeconds',case when o.state='dispatched' then 1800 else 0 end,
            'modelAttempts',case when o.state='dispatched' then 1 else 0 end,
            'inputTokens',0,'outputTokens',0,'modelMicroProtons',coalesce(o.sweep_model_hold_micro_protons,0)))) end;
    return true;
  end if;
  if o.state='claimed' then$new$);
end $patch$;

do $patch$
declare body text; definition text;
begin
 select prosrc,pg_get_functiondef(oid) into body,definition from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_cancel_claim(uuid,text,timestamp with time zone)');
 if md5(body) is distinct from '3e7e4176269c55e4558c7b3538a7a0b3' then raise exception '0434 predecessor drift: agent_sweep_cancel_claim'; end if;
 if position($old$skip_reason='revoked'$old$ in body)=0 then raise exception '0434 replacement absent: agent_sweep_cancel_claim'; end if;
 execute replace(definition,$old$skip_reason='revoked'$old$,$new$skip_reason=case when p_reason in ('cap_exhausted','daily_cap_exhausted') then 'cap_exhausted' else 'revoked' end$new$);
end $patch$;

alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_skip_reason_check,
 add constraint cloud_occurrences_skip_reason_check check(skip_reason in
 ('missed','unfunded','capacity_unavailable','stopped','revoked','access_ended','released','superseded','cap_exhausted'));
-- Lifecycle state `completed` is terminality. Health must read the execution outcome.
create view atum_private.agent_sweep_health as
 select s.agent,s.owner,s.enabled,s.next_due_at,s.warmup_next_due_at,s.active_occurrence,
   greatest(0,extract(epoch from (clock_timestamp()-least(s.next_due_at,s.warmup_next_due_at)))*1000)::bigint as overdue_ms,
   o.id as occurrence_id,o.kind,o.state as lifecycle_state,
   case when o.state='skipped' then coalesce(o.skip_reason,'skipped')
     when o.state='completed' then coalesce(o.outcome,'uncertain') else o.state end as outcome,
   coalesce(o.sweep_failure_code,o.outcome_code,o.skip_reason,
     case when o.outcome in ('failed','stopped','uncertain') then 'legacy_unclassified' end) as cause
 from atum_private.agent_sweep_state s left join lateral (
   select * from atum_private.cloud_occurrences x where x.agent=s.agent
     and x.kind in ('followup_sweep','warmup_nudge') order by x.created_at desc,x.id desc limit 1
 ) o on true;
revoke all on atum_private.agent_sweep_health from public,anon,authenticated,service_role;
do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$if s.warmup_release_count<p.warmup_release_limit then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$if s.warmup_release_count<p.warmup_release_limit then$old$,$new$if s.warmup_next_index between 1 and 4 and v_now<s.warmup_anchor_at+interval '48 hours'
    and s.enabled and s.warmup_release_count<p.warmup_release_limit then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$warmup_next_index=case when v_index<4 then v_index+1 else 5 end,$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$warmup_next_index=case when v_index<4 then v_index+1 else 5 end,$old$,$new$warmup_next_index=case when v_index<4 and s.warmup_next_index<5
      and v_now<s.warmup_anchor_at+interval '48 hours' then v_index+1 else 5 end,$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$warmup_next_due_at=case when v_index<4 then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$warmup_next_due_at=case when v_index<4 then$old$,$new$warmup_next_due_at=case when v_index<4 and s.warmup_next_index<5
      and v_now<s.warmup_anchor_at+interval '48 hours' then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)')) into definition;
 if position($old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$,$new$  if o.kind='warmup_nudge' and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'stale_lease',s.next_due_at);
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint);
  end if;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)')) into definition;
 if position($old$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));$old$,$new$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));
  if o.kind='warmup_nudge' then v_expiry:=least(v_expiry,s.warmup_anchor_at+interval '48 hours'); end if;$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)')) into definition;
 if position($old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)'; end if;
 execute replace(definition,$old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$,$new$  if o.kind='warmup_nudge' and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'stale_lease',s.next_due_at);
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint);
  end if;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)')) into definition;
 if position($old$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)'; end if;
 execute replace(definition,$old$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));$old$,$new$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));
  if o.kind='warmup_nudge' then v_expiry:=least(v_expiry,s.warmup_anchor_at+interval '48 hours'); end if;$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)')) into definition;
 if position($old$  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)'; end if;
 execute replace(definition,$old$  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$old$,$new$  if o.kind='warmup_nudge' and o.state<>'completed'
    and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    raise exception 'matrix_denied' using detail='stale_authority';
  end if;
  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$if s.warmup_release_count<p.warmup_release_limit then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$if s.warmup_release_count<p.warmup_release_limit then$old$,$new$if s.warmup_next_index between 1 and 4 and v_now<s.warmup_anchor_at+interval '48 hours'
    and s.enabled and s.warmup_release_count<p.warmup_release_limit then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$warmup_next_index=case when v_index<4 then v_index+1 else 5 end,$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$warmup_next_index=case when v_index<4 then v_index+1 else 5 end,$old$,$new$warmup_next_index=case when v_index<4 and s.warmup_next_index<5
      and v_now<s.warmup_anchor_at+interval '48 hours' then v_index+1 else 5 end,$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)')) into definition;
 if position($old$warmup_next_due_at=case when v_index<4 then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$warmup_next_due_at=case when v_index<4 then$old$,$new$warmup_next_due_at=case when v_index<4 and s.warmup_next_index<5
      and v_now<s.warmup_anchor_at+interval '48 hours' then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)')) into definition;
 if position($old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$,$new$  if o.kind='warmup_nudge' and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'stale_lease',s.next_due_at);
    return jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint);
  end if;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)')) into definition;
 if position($old$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb)'; end if;
 execute replace(definition,$old$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));$old$,$new$v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));
  if o.kind='warmup_nudge' then v_expiry:=least(v_expiry,s.warmup_anchor_at+interval '48 hours'); end if;$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)')) into definition;
 if position($old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)'; end if;
 execute replace(definition,$old$  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$old$,$new$  if o.kind='warmup_nudge' and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'stale_lease',s.next_due_at);
    return jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint);
  end if;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)')) into definition;
 if position($old$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean)'; end if;
 execute replace(definition,$old$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));$old$,$new$v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));
  if o.kind='warmup_nudge' then v_expiry:=least(v_expiry,s.warmup_anchor_at+interval '48 hours'); end if;$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb)')) into definition;
 if position($old$  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb)'; end if;
 execute replace(definition,$old$  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$old$,$new$  if o.kind='warmup_nudge' and o.state<>'completed'
    and (s.warmup_next_index=5 or v_now>=s.warmup_anchor_at+interval '48 hours') then
    raise exception 'matrix_denied' using detail='stale_authority';
  end if;
  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamp with time zone)')) into definition;
 if position($old$skip_reason='revoked'$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamp with time zone)'; end if;
 execute replace(definition,$old$skip_reason='revoked'$old$,$new$skip_reason=case when p_reason in ('cap_exhausted','daily_cap_exhausted') then 'cap_exhausted' else 'revoked' end$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamp with time zone)')) into definition;
 if position($old$active_occurrence=null,warmup_next_due_at=p_next,$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamp with time zone)'; end if;
 execute replace(definition,$old$active_occurrence=null,warmup_next_due_at=p_next,$old$,$new$active_occurrence=null,
    warmup_next_index=case when clock_timestamp()>=warmup_anchor_at+interval '48 hours' then 5 else warmup_next_index end,
    warmup_next_due_at=case when warmup_next_index<5 and clock_timestamp()<warmup_anchor_at+interval '48 hours' then p_next end,$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_claim_v11_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamp with time zone,jsonb,jsonb,boolean)')) into definition;
 if position($old$p_lease_token,p_lease_expires,p_authority,v_converted,p_queue);$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_claim_v11_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamp with time zone,jsonb,jsonb,boolean)'; end if;
 execute replace(definition,$old$p_lease_token,p_lease_expires,p_authority,v_converted,p_queue);$old$,$new$p_lease_token,case when v_kind='warmup_nudge' then least(p_lease_expires,s.warmup_anchor_at+interval '48 hours') else p_lease_expires end,p_authority,v_converted,p_queue);$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_expire_pending()')) into definition;
 if position($old$where state='pending' and expires_at<=clock_timestamp()$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_expire_pending()'; end if;
 execute replace(definition,$old$where state='pending' and expires_at<=clock_timestamp()$old$,$new$where state='pending' and (expires_at<=clock_timestamp() or exists(
        select 1 from atum_private.cloud_occurrences o join atum_private.agent_sweep_state s on s.agent=o.agent
        where o.id=agent_sweep_findings.occurrence and o.kind='warmup_nudge'
          and clock_timestamp()>=s.warmup_anchor_at+interval '48 hours'))$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum.agent_sweep_pending_publications(integer)')) into definition;
 if position($old$  select coalesce(jsonb_agg$old$ in definition)=0 then raise exception '0434 replacement absent: atum.agent_sweep_pending_publications(integer)'; end if;
 execute replace(definition,$old$  select coalesce(jsonb_agg$old$,$new$  perform atum_private.agent_sweep_expire_pending();
  select coalesce(jsonb_agg$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum_private.agent_sweep_warmup_setting_change()')) into definition;
 if position($old$warmup_next_due_at=atum_private.agent_sweep_local_window(
            clock_timestamp()+interval '10 minutes',coalesce(v_zone,'UTC'),8,21)$old$ in definition)=0 then raise exception '0434 replacement absent: atum_private.agent_sweep_warmup_setting_change()'; end if;
 execute replace(definition,$old$warmup_next_due_at=atum_private.agent_sweep_local_window(
            clock_timestamp()+interval '10 minutes',coalesce(v_zone,'UTC'),8,21)$old$,$new$warmup_next_due_at=case when warmup_next_index<5 and clock_timestamp()<warmup_anchor_at+interval '48 hours' then atum_private.agent_sweep_local_window(
            clock_timestamp()+interval '10 minutes',coalesce(v_zone,'UTC'),8,21) end$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)')) into definition;
 if position($old$  if result->>'outcome'='accepted'$old$ in definition)=0 then raise exception '0434 replacement absent: atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)'; end if;
 execute replace(definition,$old$  if result->>'outcome'='accepted'$old$,$new$  if p_kind in ('work_admission','matrix_publication') and p_fence->'operation'->>'kind'='job'
    and exists(select 1 from atum_private.cloud_occurrences o join atum_private.agent_sweep_state s on s.agent=o.agent
      where o.id::text=p_fence->'operation'->>'id' and o.owner=p_owner and o.agent=p_agent
        and o.kind='warmup_nudge' and clock_timestamp()>=s.warmup_anchor_at+interval '48 hours') then
    return jsonb_build_object('outcome','refused','reason','lease_expired');
  end if;
  if result->>'outcome'='accepted'$new$);
end $patch$;

do $patch$
declare definition text;
begin
 select pg_get_functiondef(to_regprocedure('atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid)')) into definition;
 if position($old$and occurrence.state='dispatched'$old$ in definition)=0 then raise exception '0434 replacement absent: atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid)'; end if;
 execute replace(definition,$old$and occurrence.state='dispatched'$old$,$new$and occurrence.state='dispatched' and (occurrence.kind<>'warmup_nudge' or exists(
        select 1 from atum_private.agent_sweep_state s where s.agent=occurrence.agent
          and clock_timestamp()<s.warmup_anchor_at+interval '48 hours'))$new$);
end $patch$;

update atum_private.sweep_lifecycle_rollback_0434 set applied_md5=md5((select prosrc from pg_proc where oid=to_regprocedure(signature)));
commit;
