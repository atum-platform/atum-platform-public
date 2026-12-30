-- Model access is an account entitlement, independent of provider allowance.
-- Free: Bình Minh. Verified funded: Bình Minh + Nguyệt Thực. Nhật Thực reserved.
create function atum_private.managed_funding_denial(target_subject_id uuid,target_access_alias text)
returns text language sql stable security definer set search_path='' as $$
  select case
    when target_access_alias='binh-minh' then null
    when target_access_alias='nhat-thuc' then 'model_reserved'
    when target_access_alias='nguyet-thuc' and exists(
      select 1 from atum_private.proton_wallets w where w.user_id=target_subject_id and w.funded
    ) then null
    when target_access_alias='nguyet-thuc' then 'funding_required'
    else 'model_reserved' end;
$$;
revoke all on function atum_private.managed_funding_denial(uuid,text) from public,anon,authenticated,service_role;

-- Preserve the tested grant/budget implementation; historical entry points are
-- no longer callable by API roles, so direct PostgREST cannot bypass policy.
alter function atum.owner_managed_access_state_for_alias(text) rename to owner_managed_access_state_for_alias_v0104;
alter function atum.reserve_owner_managed_alias(text) rename to reserve_owner_managed_alias_v0104;
alter function atum.authorize_owner_managed_provider_call(uuid,uuid,integer) rename to authorize_owner_managed_provider_call_v0104;
revoke all on function atum.owner_managed_access_state_for_alias_v0104(text),
  atum.reserve_owner_managed_alias_v0104(text),atum.authorize_owner_managed_provider_call_v0104(uuid,uuid,integer)
  from public,anon,authenticated,service_role;

create function atum.owner_managed_access_state_for_alias(target_access_alias text)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
declare caller uuid := auth.uid(); denial text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if target_access_alias is null or target_access_alias not in ('binh-minh','nguyet-thuc','nhat-thuc') then
    raise exception 'owner_managed_alias_unavailable' using errcode='22023';
  end if;
  if not atum.public_managed_subject_eligible(caller) then
    return jsonb_build_object('state','denied','access_alias',target_access_alias);
  end if;
  denial := atum_private.managed_funding_denial(caller,target_access_alias);
  if denial is not null then
    return jsonb_build_object('state','denied','access_alias',target_access_alias,'reason',denial);
  end if;
  return atum.owner_managed_access_state_for_alias_v0104(target_access_alias);
end;
$$;
create function atum.reserve_owner_managed_alias(target_access_alias text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare caller uuid := auth.uid(); denial text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if target_access_alias is null or target_access_alias not in ('binh-minh','nguyet-thuc','nhat-thuc') then
    raise exception 'owner_managed_alias_unavailable' using errcode='22023';
  end if;
  if not atum.public_managed_subject_eligible(caller) then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  denial := atum_private.managed_funding_denial(caller,target_access_alias);
  if denial is not null then raise exception '%',denial using errcode='42501'; end if;
  return atum.reserve_owner_managed_alias_v0104(target_access_alias);
end;
$$;
create function atum.authorize_owner_managed_provider_call(target_reservation_id uuid,target_subject_id uuid,target_request_bytes integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare alias text; denial text;
begin
  select r.access_alias into alias from atum.owner_managed_reservations r
    where r.id=target_reservation_id and r.subject_id=target_subject_id;
  if alias is null then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  denial := atum_private.managed_funding_denial(target_subject_id,alias);
  if denial is not null then raise exception '%',denial using errcode='42501'; end if;
  return atum.authorize_owner_managed_provider_call_v0104(target_reservation_id,target_subject_id,target_request_bytes);
end;
$$;
revoke all on function atum.owner_managed_access_state_for_alias(text),atum.reserve_owner_managed_alias(text),
  atum.authorize_owner_managed_provider_call(uuid,uuid,integer) from public,anon,authenticated,service_role;
grant execute on function atum.owner_managed_access_state_for_alias(text),atum.reserve_owner_managed_alias(text) to authenticated;
grant execute on function atum.authorize_owner_managed_provider_call(uuid,uuid,integer) to service_role;
