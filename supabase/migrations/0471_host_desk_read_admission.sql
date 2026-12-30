-- Strict cross-instance desk cooldown; reuse the existing transient rate-limit store.
begin;
create function atum.host_desk_read_admit(p_owner uuid,p_agent uuid,p_read text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
 v_bucket text:='host-desk:'||p_owner::text||':'||p_agent::text||':'||p_read;
 v_now timestamptz;
 v_last timestamptz;
begin
 if p_owner is null or p_agent is null or p_read is null or p_read not in ('schedule','memory','files') then
  raise exception 'desk_invalid' using errcode='22023';
 end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended(v_bucket,0));
 v_now:=clock_timestamp();
 select max(window_start) into v_last from atum.rate_limits where bucket=v_bucket;
 if v_last is not null and v_last>v_now-interval '10 seconds' then return false; end if;
 delete from atum.rate_limits where bucket=v_bucket;
 insert into atum.rate_limits(bucket,window_start,count) values(v_bucket,v_now,1);
 return true;
end $$;
revoke all on function atum.host_desk_read_admit(uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.host_desk_read_admit(uuid,uuid,text) to service_role;
commit;
