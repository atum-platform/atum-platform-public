-- S2 host write-back uses the same definition CAS as the owner card.
begin;

do $migration$
declare
  body text;
  seam constant text := $old$'definitionRevision',a.definition_revision$old$;
begin
  body := pg_get_functiondef('atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure);
  if (length(body) - length(replace(body, seam, ''))) / length(seam) <> 1 then
    raise exception '0521 personal account predecessor drift';
  end if;
  execute replace(body, seam, seam || $new$,'identityRevision',a.identity_revision$new$);
end $migration$;

create function atum.host_write_card_soul(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint, p_expected_definition_revision bigint,
  p_expected_identity_revision bigint, p_soul text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_id uuid; body jsonb; saved jsonb;
begin
  if p_expected_definition_revision is null or p_expected_definition_revision not between 0 and 9007199254740990
    or p_expected_identity_revision is null or p_expected_identity_revision not between 1 and 9007199254740991
    or p_soul is null or octet_length(p_soul)>65536 or p_soul ~ '^[\t\n\v\f\r    -     　﻿]*$'
  then raise exception 'runtime_invalid'; end if;

  -- Take owner and answering authority before the assistant. The S1
  -- controller holds the same owner serial across its runtime/assistant
  -- locks (0473). Owner-chats (0510) and the native Mac host path (0515)
  -- can already hold runtime before reading the assistant, so never wait
  -- for runtime or host rows while holding the assistant lock. A busy row
  -- returns 55P03 (bridge 503) and is retried from a fresh account read.
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform atum.agent_runtime_guard(p_owner,p_agent,'hermes',p_generation,p_computer);
  select id into v_id from atum.assistants where owner_principal=p_owner and principal=p_agent;
  a := atum_private.matrix_owned_assistant(p_owner,v_id);
  perform 1 from atum_private.agent_runtime
    where owner=p_owner and agent=p_agent and generation=p_generation and computer=p_computer
      and incarnation=p_incarnation and runtime='hermes' and audience='owner'
      and state='active' and desired='running' for share nowait;
  if not found then raise exception 'runtime_stale'; end if;
  perform 1 from atum_private.agent_runtime_hosts
    where computer=p_computer and incarnation=p_incarnation and digest=p_digest for share nowait;
  if not found then raise exception 'runtime_host_denied'; end if;

  select definition into body from atum_private.assistant_definitions where assistant_id=a.id;
  if not found then raise exception 'matrix_denied'; end if;
  if a.identity_revision<>p_expected_identity_revision
    or (a.definition_revision<>p_expected_definition_revision and
        (a.definition_revision<>p_expected_definition_revision+1 or (body->>'soul') is distinct from p_soul))
  then raise exception 'revision_conflict' using errcode='PT409'; end if;

  saved := atum.matrix_write_agent_definition(p_owner,a.id,p_expected_definition_revision,
    p_expected_identity_revision,a.display_name,a.avatar,jsonb_set(body,'{soul}',to_jsonb(p_soul)));
  if (saved->>'identity_revision')::bigint is distinct from a.identity_revision
    or (saved->'definition'->>'soul') is distinct from p_soul then
    raise exception 'authority_unavailable';
  end if;
  if (saved->>'definition_revision')::bigint > a.definition_revision then
    return jsonb_build_object('definitionRevision',saved->'definition_revision',
      'previousDigest',encode(sha256(convert_to(body->>'soul','UTF8')),'hex'));
  end if;
  return jsonb_build_object('definitionRevision',saved->'definition_revision');
end $$;

revoke all on function atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text)
  from public,anon,authenticated,service_role;
do $$ begin
  if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
    grant execute on function atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text)
      to atum_host_bridge;
  end if;
end $$;
commit;
