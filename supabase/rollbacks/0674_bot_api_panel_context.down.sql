-- Rollback for 0674_bot_api_panel_context.sql.
--
-- Restores the 0652 body of `atum.bot_api_ingress_admit` byte for byte and drops the helper.
-- Operational rollback is the empty `BOT_API_PANEL_CONTEXT_APP_IDS` grant, not this file: 0674 also
-- scrubs a stored context out of `reply_to_message`, and the 0652 body would copy it. This file
-- therefore refuses to run while any stored update still carries a context.
begin;
do $$
begin
  if to_regprocedure('atum_private.bot_api_panel_context_field(jsonb)') is null then
    raise exception '0674 is not applied';
  end if;
end $$;
-- Admissions insert into this table, so none can commit a context between the check and the swap.
lock table atum_private.bot_api_admissions in share row exclusive mode;
do $$
begin
  if exists(select from atum_private.bot_api_admissions where public_update->'message' ? 'atum_panel_context') then
    raise exception '0674 rollback refused: context-bearing admissions exist';
  end if;
end $$;

do $patch$
declare
  fn constant regprocedure := 'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure;
  src text := pg_get_functiondef(fn);
  a constant text := 'message_body:=message_body||atum_private.bot_api_panel_context_field(p_draft);'||chr(10)||' ';
  b constant text := $s$-'atum_panel_context'$s$;
begin
  if encode(sha256(convert_to(src,'UTF8')),'hex') <>
     '331a2cf47e029329c9061b4d9febcc4c5ddb5a823463a57166a433fc655fe161'
     or array_length(string_to_array(src,a),1) is distinct from 2
     or array_length(string_to_array(src,b),1) is distinct from 2 then
    raise exception '0674 successor drift';
  end if;
  execute replace(replace(src,a,''),b,'');
  if encode(sha256(convert_to(pg_get_functiondef(fn),'UTF8')),'hex') <>
     'dbd1c9c572657eab7023a5da928bcaeaf24b6bb282d7cb3eeec6b3c7d5741dff' then
    raise exception '0674 rollback failed to restore the 0652 body';
  end if;
end $patch$;
revoke all on function atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  to service_role;

drop function atum_private.bot_api_panel_context_field(jsonb);
commit;
