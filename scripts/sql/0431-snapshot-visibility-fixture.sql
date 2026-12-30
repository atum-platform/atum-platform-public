-- Disposable PostgreSQL fixture only, run before 0431 by the native harness.
create table public.openrouter_snapshot_cases(owner uuid, agent uuid, choice text, before_snapshot jsonb);
create function public.openrouter_snapshot_for_case(p_owner uuid,p_agent uuid,p_model text)
returns jsonb language plpgsql as $$
declare result jsonb;
begin
  delete from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent;
  if p_model is not null then
    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
    values(p_owner,p_agent,1,p_model,'medium','08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c');
  end if;
  result:=atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
  delete from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent;
  return result;
end $$;
do $fixture$
declare owner uuid;agent uuid;model text;
begin
  owner:=(atum.matrix_resolve_principal('https://openrouter-snapshot.test/','snapshot-owner')->>'principal')::uuid;
  agent:=atum.matrix_assign_agent(owner,'https://openrouter-snapshot.test/','snapshot-agent','@snapshot-agent:openrouter-snapshot.test');
  foreach model in array array[null::text,'nguyet-thuc','nhat-thuc'] loop
    insert into public.openrouter_snapshot_cases values(owner,agent,model,
      public.openrouter_snapshot_for_case(owner,agent,model));
  end loop;
end $fixture$;
