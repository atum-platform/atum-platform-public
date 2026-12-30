begin;
set local lock_timeout='10s';

do $guard$ begin
  if exists(select 1 from atum_private.company_ai_runs where origin_kind='proactive_offer') then
    raise exception '0338 rollback refused: proactive Company AI runs exist';
  end if;
end $guard$;

revoke all on function atum.agent_chat_company_spaces(uuid,text[]),
  atum.company_ai_proactive_read(uuid,uuid),atum.company_ai_proactive_configure(uuid,uuid,jsonb),
  atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

drop function atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb);
drop function atum.company_ai_proactive_configure(uuid,uuid,jsonb);
drop function atum.company_ai_proactive_read(uuid,uuid);
drop function atum_private.company_ai_proactive_defer(text,timestamptz);
drop function atum_private.company_ai_proactive_window(timestamptz,text);
drop function atum_private.company_ai_proactive_next_due(uuid,timestamptz);
drop function atum_private.company_ai_proactive_setting_json(atum_private.company_ai_proactive_state);
drop function atum.agent_chat_company_spaces(uuid,text[]);

drop trigger company_ai_proactive_state_ensure on atum_private.company_ai_agents;
drop function atum_private.company_ai_proactive_state_ensure();

alter table atum_private.company_ai_runs drop constraint company_ai_runs_proactive_claim_0338;
alter table atum_private.company_ai_runs drop constraint company_ai_runs_origin_0338;
alter table atum_private.company_ai_proactive_state drop constraint company_ai_proactive_state_active_claim_fk;

drop table atum_private.company_ai_proactive_setting_requests;
drop table atum_private.company_ai_proactive_requests;
drop table atum_private.company_ai_proactive_findings;
drop table atum_private.company_ai_proactive_watermarks;
drop table atum_private.company_ai_proactive_state;
drop table atum_private.company_ai_proactive_claims;

alter table atum_private.company_ai_runs drop column proactive_claim,drop column origin_kind;

commit;
