-- Data drop. Disable refresh in the running Shell, unsubscribe and drain first.
-- This destroys hint history, fences and link confirmations. Never rewind update IDs.
begin;
lock table atum_private.bot_api_apps,atum_private.bot_api_webhooks,
  atum_private.bot_api_admissions,atum_private.bot_api_deliveries in share row exclusive mode;
do $$
begin
  if exists(select from atum_private.bot_api_deliveries d join atum_private.bot_api_admissions a on a.id=d.admission_id
    where a.source_kind='chip_refresh' and d.state in ('pending','retry','paused','leased')) then
    raise exception '0656 drain chip_refresh before rollback';
  end if;
end $$;

-- Guard both sides of every patch. CREATE OR REPLACE preserves owner and ACLs.
do $patch$
declare
  sig regprocedure;
  body text;
  before_hash text;
  after_hash text;
begin

  sig := 'atum.bot_api_chat_resolve(uuid,bigint)'::regprocedure;
  before_hash := 'af70f430f96d82f6066f68ffc47e8a2fd6c2f318a577661ca29ae10dc990fe12';
  after_hash := '1047f9c31d9ffc284015476b8f59148705d01dc195c384b1e0a621474a9583b4';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$and mode='bot_api' and source_kind<>'chip_refresh' order$old$,$new$and mode='bot_api' order$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_operator_replay(uuid,uuid,text)'::regprocedure;
  before_hash := '2eba7871324f71bbe73dae2dfd9f3912469360798d9037fe6c1a01e75950479f';
  after_hash := '4b882979f94e33bc283e4ea5872aba1ecb6c7f4b9948c0bd8aac6e208d24b4f9';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$  if exists(select from atum_private.bot_api_admissions where id=d.admission_id and source_kind='chip_refresh') then
    raise exception 'bot_api_invalid' using errcode='22023';
  end if;
  if d.state not in$old$,$new$  if d.state not in$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_claim(uuid,text,integer)'::regprocedure;
  before_hash := 'd0b6b81e8ba273fc65bc1ad7787130cf5b7fcfcc20773e1af808bc2ad24b3f6e';
  after_hash := '3a81cfae8556eb63746269b2f39cf0594ed0a8a2a52b1c86149283f2921621d6';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$    items :=$old$,$new$    select * into src from atum_private.bot_api_admissions where id = r.admission_id;
    items :=$new$);
  body := replace(body,$old$    select * into src from atum_private.bot_api_admissions where id = r.admission_id;
    if src.source_kind='chip_refresh' then
      exit when hint_count>=2;
      update atum_private.bot_api_chip_refresh_state
        set fenced_at=clock_timestamp(),fenced_binding_revision=binding_revision,fence_reason='leased'
        where delivery_id=r.delivery_id and fenced_at is null;
      if not found then raise exception 'bot_api_lease_lost' using errcode='PT409'; end if;
      hint_count := hint_count+1;
    end if;
    update atum_private.bot_api_deliveries
    set state = 'leased',$old$,$new$    update atum_private.bot_api_deliveries
    set state = 'leased',$new$);
  body := replace(body,$old$    order by (adm.source_kind = 'chip_refresh'), d.update_id$old$,$new$    order by d.update_id$new$);
  body := replace(body,$old$          -- Message/start, dismissal and refresh advance independently.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))
          and ((adm.source_kind = 'chip_refresh') = (hadm.source_kind = 'chip_refresh'))$old$,$new$          -- Message FIFO and chip_dismiss FIFO are strictly isolated per chat.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))$new$);
  body := replace(body,$old$      and d.next_attempt_at <= clock_timestamp()
      and (adm.source_kind<>'chip_refresh' or d.attempt=0)$old$,$new$      and d.next_attempt_at <= clock_timestamp()$new$);
  body := replace(body,$old$and lease_expires_at <= clock_timestamp()
    and not exists(select from atum_private.bot_api_admissions adm
      where adm.id=bot_api_deliveries.admission_id and adm.source_kind='chip_refresh');$old$,$new$and lease_expires_at <= clock_timestamp();$new$);
  body := replace(body,$old$  effective_limit := least(p_limit, w.max_connections);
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
  if cardinality(allowed_hosts) = 0 then return items; end if;$old$,$new$  effective_limit := least(p_limit, w.max_connections);$new$);
  body := replace(body,$old$  -- Check even an empty host list during refresh revalidation.$old$,$new$  if cardinality(allowed_hosts) = 0 then return items; end if;$new$);
  body := replace(body,$old$  allowed_hosts text[];
  hint_count integer := 0;
  hint atum_private.bot_api_chip_refresh_state;
  eligibility jsonb;
  sweep_at timestamptz;$old$,$new$  allowed_hosts text[];$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamp with time zone,text,integer)'::regprocedure;
  before_hash := '313bf51e55eb95d6a8ede9434006084e083620ec9a468b14b5a94b4963f8302b';
  after_hash := '06a374d4cfc49a925938b3b0f5fc7c429eb2b055d9567dad76bc96b3e82c2365';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$  if v_source_kind not in ('chip_dismiss','chip_refresh') then$old$,$new$  if v_source_kind <> 'chip_dismiss' then$new$);
  body := replace(body,$old$  if v_source_kind = 'chip_refresh' then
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
  elsif p_outcome = 'quarantined' then$old$,$new$  if p_outcome = 'quarantined' then$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_info(uuid)'::regprocedure;
  before_hash := 'a748b6cbfaecf18174dc5bf947365dcc0edfa776a03f6ced0b1b4cf3f14e4661';
  after_hash := '57f2cc5375d7c66afdcbfc4b58a482b96f71ae4dabc2ec08a768825738929420';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$coalesce(array_remove(w.allowed_updates,'chip_refresh'),$old$,$new$coalesce(w.allowed_updates,$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);

  sig := 'atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer)'::regprocedure;
  before_hash := 'd21c684ee61efb16f5f42f54f5d48c087e58a80e6d3505a873e73d93cab43dfb';
  after_hash := '59c8fd64a17cda08ab7b52e08d9b1199f8c7456ef47713d2006b6cdbfae36688';
  body := pg_get_functiondef(sig);
  if encode(sha256(convert_to(body,'UTF8')),'hex')<>before_hash then
    raise exception '0656 predecessor drift: %',sig;
  end if;
  body := replace(body,$old$    -- A refresh never survives a configuration change, even on resubscription.
    update atum_private.bot_api_deliveries d
      set state='dead_letter',terminal_reason='dropped_by_allowed_updates',terminal_at=clock_timestamp(),
          lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
      from atum_private.bot_api_admissions adm
      where adm.id=d.admission_id and adm.source_kind='chip_refresh' and d.app_id=p_app
        and d.state in ('pending','retry','paused','leased');
    get diagnostics dropped = row_count;
    if not ('chip_dismiss' = any(p_allowed_updates)) then$old$,$new$    if not ('chip_dismiss' = any(p_allowed_updates)) then$new$);
  body := replace(body,$old$array['message','chip_dismiss']::text[],
      array['message','chip_refresh'], array['message','chip_dismiss','chip_refresh'])$old$,$new$array['message','chip_dismiss']::text[])$new$);
  execute body;
  if encode(sha256(convert_to(pg_get_functiondef(sig),'UTF8')),'hex')<>after_hash then
    raise exception '0656 patch mismatch: %',sig;
  end if;
  execute format('revoke all on function %s from public,anon,authenticated',sig);
  execute format('grant execute on function %s to service_role',sig);
end $patch$;

delete from atum_private.bot_api_deliveries d using atum_private.bot_api_admissions a
  where d.admission_id=a.id and a.source_kind='chip_refresh';
delete from atum_private.bot_api_admissions where source_kind='chip_refresh';
update atum_private.bot_api_webhooks set allowed_updates=array_remove(allowed_updates,'chip_refresh')
  where 'chip_refresh'=any(allowed_updates);
drop function atum.matrix_app_bot_chat_chips_read(uuid,uuid,uuid,text,boolean,boolean),
  atum.bot_api_webhook_info(uuid,boolean),atum.bot_api_chat_chips_revision_source(uuid,uuid,bigint),
  atum.bot_panel_report_binding(text,text,bigint,text,text,bigint),
  atum_private.bot_api_chip_refresh_consider(uuid,uuid,uuid,text,bigint),
  atum_private.bot_api_chip_refresh_eligibility(uuid,uuid,uuid,text);
alter table atum_private.bot_api_webhooks drop constraint bot_api_webhooks_allowed_updates_check,
  add constraint bot_api_webhooks_allowed_updates_check check (allowed_updates in (array['message'],array['message','chip_dismiss']));
alter table atum_private.bot_api_admissions drop constraint bot_api_admissions_source_kind_check,
  add constraint bot_api_admissions_source_kind_check check (source_kind in ('message','start','chip_dismiss'));
alter table atum_private.bot_panel_bindings drop column link_report_revision,drop column last_report_seq,
  drop column last_report_id,drop column last_report_state,drop column last_report_revision;
drop table atum_private.bot_api_chip_refresh_state;
notify pgrst, 'reload schema';
commit;
