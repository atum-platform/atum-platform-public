-- Exact rollback for 0315. Refuses after admitted Bot API work exists.
begin;
set local lock_timeout='5s';
do $$ begin
  if exists(select 1 from atum_private.bot_api_admissions)
    or exists(select 1 from atum_private.bot_api_outbound)
    or exists(select 1 from atum_private.bot_api_media) then
    raise exception '0315 rollback refused: Bot API authority contains admitted work';
  end if;
end $$;

-- Restore the 0266 host catalog body before dropping Bot API tables, removing
-- the 0315 dependency while preserving the pre-existing host RPC.
create or replace function atum.app_bot_host_bots(p_host uuid,p_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.app_bot_host_check(p_host,p_digest);
  return jsonb_build_object('profile','atum.app-bots-host/1','bots',(
    select coalesce(jsonb_agg(jsonb_build_object(
      'slug',b.slug,'app_id',b.app_id,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
      'avatar',jsonb_build_object('url',b.avatar_path,'sha256',b.avatar_sha256),'device_id',d.device_id,
      'device_generation',b.device_generation,'device_published',d.published_at is not null,'state',b.state,
      'groups_enabled',b.groups_enabled,'retrieval_enabled',b.retrieval_enabled,
      'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile,
      'issuer',b.issuer,'mas_user',b.mas_user,'session_state',b.session_state,'session_id',b.session_id,
      'session_expires_at',b.session_expires_at,'session_operation_id',b.session_operation_id,
      'session_begun_at',b.session_begun_at,'session_fence',b.session_fence,
      'devices',(select coalesce(jsonb_agg(jsonb_build_object('generation',old.generation,'device_id',old.device_id,
        'ed25519',old.ed25519,'curve25519',old.curve25519,'published_at',old.published_at,'retired_at',old.retired_at)
        order by old.generation),'[]'::jsonb) from atum_private.app_bot_devices old
        where old.app_id=b.app_id and old.published_at is not null)
    ) order by b.slug),'[]'::jsonb)
    from atum_private.app_bots b join atum_private.app_bot_devices d
      on d.app_id=b.app_id and d.generation=b.device_generation
  ));
end $$;

drop function if exists atum.bot_api_prune(timestamptz,integer);
drop function if exists atum.bot_api_access_revoke(uuid);
drop function if exists atum.bot_api_health(uuid);
drop function if exists atum.bot_api_operator_replay(uuid,uuid,text);
drop function if exists atum.bot_api_operator_drop(uuid,uuid,text);
drop function if exists atum.bot_api_operator_resume(uuid,text);
drop function if exists atum.bot_api_operator_pause(uuid,text);
drop function if exists atum.bot_api_operator_set_mode(uuid,text,text);
drop function if exists atum.bot_api_failed_token_ratelimit_check(text,text,integer);
drop function if exists atum.bot_api_ratelimit_check(uuid,text,text,integer);
drop function if exists atum.bot_api_media_resolve_path(text);
drop function if exists atum.bot_api_media_fetch(uuid,text);
drop function if exists atum.bot_api_outbound_publish(uuid,uuid,uuid,text,bigint,text,text);
drop function if exists atum.bot_api_outbound_claim(uuid,text,integer);
drop function if exists atum.bot_api_outbound_lease(uuid,uuid,text);
drop function if exists atum.bot_api_outbound_idempotency_lookup(uuid,text,text);
drop function if exists atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer);
drop function if exists atum.bot_api_chat_resolve(uuid,bigint);
drop function if exists atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamptz,text,integer);
drop function if exists atum.bot_api_webhook_claim(uuid,text,integer);
drop function if exists atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer);
drop function if exists atum.bot_api_webhook_info(uuid);
drop function if exists atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb);
drop function if exists atum.bot_api_pairwise_id(uuid,text,text);
drop function if exists atum.bot_api_token_revoke(uuid,text);
drop function if exists atum.bot_api_token_authenticate(text,text);
drop function if exists atum.bot_api_token_put(uuid,text,text,timestamptz,text,timestamptz);
drop function if exists atum.bot_api_app_register(uuid);
drop function if exists atum_private.bot_api_next_message_id(uuid,bigint);
drop function if exists atum_private.bot_api_constant_time_equal(bytea,bytea);
drop function if exists atum_private.bot_api_random_text(integer);
drop function if exists atum_private.bot_api_audit(uuid,text,uuid,text,jsonb);
drop function if exists atum_private.bot_api_app(uuid);

drop table atum_private.bot_api_operator_audit;
drop table atum_private.bot_api_failed_token_rate_limits;
drop table atum_private.bot_api_rate_limits;
drop table atum_private.bot_api_deliveries;
drop table atum_private.bot_api_media;
drop table atum_private.bot_api_outbound;
drop table atum_private.bot_api_admissions;
drop table atum_private.bot_api_webhooks;
drop table atum_private.bot_api_chat_sequences;
drop table atum_private.bot_api_pairwise_ids;
drop table atum_private.bot_api_tokens;
drop table atum_private.bot_api_apps;
commit;
