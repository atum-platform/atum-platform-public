-- 0674: optional panel context on Bot API messages (spec/bot-api/v1.7).
--
-- Adds one private helper and patches only the service-only `atum.bot_api_ingress_admit`. No table,
-- column, policy or client grant changes. New admissions may carry `message.atum_panel_context`, and
-- the projection of an earlier message into `reply_to_message` removes it.
--
-- Client-trust classification (AGENTS 3.1): `atum_panel_context` is client-asserted message content,
-- the same class as `text`. It is never identity, authorship, status or permission. `chat`, `from`, the
-- ids and the timestamps are still built only by SQL. Shell checks the per-app grant and the app's
-- registered routes before the service RPC. This function is a structural second check: a value that
-- breaks a rule yields no key, and the message is admitted exactly as before.
--
-- The patch refuses to run over anything but the 0652 body, and verifies its own result.
begin;

create or replace function atum_private.bot_api_panel_context_field(p_draft jsonb) returns jsonb
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare c jsonb := p_draft->'panel_context'; e jsonb; o jsonb;
begin
  if coalesce(p_draft->>'kind','') not in ('text','photo')
     or jsonb_typeof(c) is distinct from 'object' then return '{}'::jsonb; end if;
  -- Typed commands are ordinary message admissions, unlike synthetic starts.
  if (case p_draft->>'kind' when 'text' then p_draft->>'text' else p_draft->>'caption' end)
       ~* '^[[:space:]]*/start([[:space:]@]|$)' then return '{}'::jsonb; end if;
  if (c - array['surface','route_id','path','entity']) <> '{}'::jsonb
     or c->>'surface' is distinct from 'panel'
     or jsonb_typeof(c->'route_id') is distinct from 'string'
     or c->>'route_id' !~ '^[a-z][a-z0-9_-]{0,63}$' then return '{}'::jsonb; end if;
  o := jsonb_build_object('surface','panel','route_id',c->>'route_id');
  if c ? 'path' then
    if jsonb_typeof(c->'path') <> 'string' or octet_length(c->>'path') > 160
       or c->>'path' !~ '^/(?:[A-Za-z0-9._~-]{1,64}(?:/[A-Za-z0-9._~-]{1,64}){0,7})?$'
       or c->>'path' ~ '(^|/)\.\.?(/|$)' then return '{}'::jsonb; end if;
    o := o || jsonb_build_object('path', c->>'path');
  end if;
  if c ? 'entity' then
    e := c->'entity';
    if not (c ? 'path') or jsonb_typeof(e) is distinct from 'object' then return '{}'::jsonb; end if;
    if (e - array['kind','id','label']) <> '{}'::jsonb
       or jsonb_typeof(e->'kind') is distinct from 'string' or e->>'kind' !~ '^[a-z][a-z0-9_]{0,31}$'
       or jsonb_typeof(e->'id') is distinct from 'string' or e->>'id' !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$'
       or (e ? 'label' and (jsonb_typeof(e->'label') <> 'string'
           or char_length(e->>'label') not between 1 and 48
           or (e->>'label') is not NFC normalized
           -- Frozen v1.7 Cc, Cf and line/paragraph separators, independent of the DB locale.
           -- JSONB cannot contain U+0000. Include supplementary-plane formatting controls.
           or (e->>'label') collate "C" ~ U&'[\0001-\001f\007f-\009f\00ad\0600-\0605\061c\06dd\070f\0890-\0891\08e2\180e\200b-\200f\2028-\202e\2060-\2064\2066-\206f\feff\fff9-\fffb\+0110bd\+0110cd\+013430-\+01343f\+01bca0-\+01bca3\+01d173-\+01d17a\+0e0001\+0e0020-\+0e007f<>]'
           or e->>'label' ~ '://|[A-Za-z0-9_-]{32,}')) then return '{}'::jsonb; end if;
    o := o || jsonb_build_object('entity', e);
  end if;
  -- PG17 inserts one space per colon and comma. Only these two flat objects contain separators.
  if octet_length(o::text) - (2*(select count(*) from jsonb_object_keys(o))-1)
     - (case when e is null then 0 else 2*(select count(*) from jsonb_object_keys(e))-1 end) > 512
     then return '{}'::jsonb; end if;
  return jsonb_build_object('atum_panel_context', o);
end $$;
revoke all on function atum_private.bot_api_panel_context_field(jsonb)
  from public, anon, authenticated, service_role;

do $patch$
declare
  fn constant regprocedure := 'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure;
  src text := pg_get_functiondef(fn);
  a constant text := $s$update_body:=jsonb_build_object('update_id',u,'message',message_body);$s$;
  b constant text := $s$(x.public_update->'message')-'reply_to_message'$s$;
begin
  if encode(sha256(convert_to(src,'UTF8')),'hex') <>
     'dbd1c9c572657eab7023a5da928bcaeaf24b6bb282d7cb3eeec6b3c7d5741dff'
     or array_length(string_to_array(src,a),1) is distinct from 2
     or array_length(string_to_array(src,b),1) is distinct from 2 then
    raise exception '0674 predecessor drift';
  end if;
  src := replace(src,a,'message_body:=message_body||atum_private.bot_api_panel_context_field(p_draft);'
                      ||chr(10)||' '||a);
  execute replace(src,b,b||$s$-'atum_panel_context'$s$);
  if encode(sha256(convert_to(pg_get_functiondef(fn),'UTF8')),'hex') <>
     '331a2cf47e029329c9061b4d9febcc4c5ddb5a823463a57166a433fc655fe161' then
    raise exception '0674 successor drift';
  end if;
end $patch$;
revoke all on function atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  to service_role;

commit;
