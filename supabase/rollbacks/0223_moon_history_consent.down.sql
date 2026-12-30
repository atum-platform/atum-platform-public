-- Disable the history route and catalog capability before this rollback. A v2
-- acceptance proves the new words were used and makes restoring v1 ambiguous.
begin;

do $$
declare current_version integer;
begin
  select disclosure_version into current_version
  from atum_private.app_bots where slug='moon' for update;
  if current_version is distinct from 2 then
    raise exception '0223 rollback refused: Moon disclosure is not version 2';
  end if;
  if exists (
    select 1 from atum_private.app_bot_consents c
    join atum_private.app_bots b on b.app_id=c.app_id
    where b.slug='moon' and c.disclosure_version=2 and c.revoked_at is null
  ) then
    raise exception '0223 rollback refused: Moon history disclosure has been accepted';
  end if;
  update atum_private.app_bots set disclosure_version=1 where slug='moon';
end $$;

create or replace function atum.app_bot_status(p_principal uuid,p_slug text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; bot jsonb; c atum_private.app_bot_consents; link jsonb;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active')
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  select x into bot from jsonb_array_elements(atum.app_bot_catalog(p_principal)) x where x->>'slug'=p_slug;
  select * into c from atum_private.app_bot_consents where principal=p_principal and app_id=b.app_id;
  link:=atum.matrix_app_connection_state(p_principal,b.app_id);
  return jsonb_build_object('profile','atum.app-bot-status/1','bot',bot,
    'consent',jsonb_build_object('state',case when c.principal is null then 'required'
      when c.revoked_at is not null then 'revoked' else 'accepted' end,
      'disclosure_version',b.disclosure_version,'locale',case when c.revoked_at is null then c.locale else null end,
      'accepted_at',c.accepted_at),
    'link',jsonb_build_object('state',coalesce(link->>'state','never_linked'),
      'ready',coalesce(link->>'readiness'='ready',false),
      'available',coalesce((link->>'available')::boolean,false)));
end $$;

commit;
