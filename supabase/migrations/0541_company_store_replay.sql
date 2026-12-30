-- Restore uncertain purchases independently of current listing publication.
-- This is a read-only seam; it never creates a target, holds money or starts delivery.
begin;
create function atum.company_store_replay(p_actor uuid,p_company uuid,p_key uuid,p_intent jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.company_store_actions;
begin
 perform atum.company_store_authorize(p_actor,p_company,true);
 if p_key is null or p_intent is null or jsonb_typeof(p_intent)<>'object'
  or not(p_intent ?& array['offerId','offerVersion','target'])
  or p_intent-array['offerId','offerVersion','target','consentRenewal']<>'{}'::jsonb then
  raise exception 'matrix_invalid';
 end if;
 -- Same key/actor/intent contract as begin. A concurrent first attempt not yet
 -- committed returns null; begin's existing advisory lock serializes reservation.
 select * into prior from atum_private.company_store_actions where company=p_company and request=p_key;
 if not found then return null; end if;
 if prior.actor<>p_actor or prior.intent<>p_intent then
  raise exception 'matrix_request_conflict' using errcode='PT409';
 end if;
 return jsonb_build_object('agentId',prior.agent,'result',prior.result);
end $$;
revoke all on function atum.company_store_replay(uuid,uuid,uuid,jsonb)
 from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_store_replay(uuid,uuid,uuid,jsonb) to service_role;
notify pgrst,'reload schema';
commit;
