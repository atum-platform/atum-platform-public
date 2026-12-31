-- Returns the disconnect finish to the body its schema had before 0688: the
-- original comparison when 0684 is absent, 0684's null-safe one when present.
-- Without 0684 this reopens the late-result defect that 0688 closes.
-- With both installed, either rollback order works: this file then 0684's,
-- or 0684's then this file. One statement, as in the migration.
do $guard$
declare
  fn constant regprocedure := to_regprocedure('atum.google_connection_disconnect_finish(uuid,uuid,text)');
  status_fn constant regprocedure := to_regprocedure('atum.google_connection_status(uuid)');
  body_a constant text := '5ca9be292c0b5390382761ddd2c8c7f4';
  body_b constant text := '2ade2329b90cc0314de75b112d6258e1';
  body_c constant text := '6bbaca8861e2fea07557971baa83d393';
  compare constant text[] := array['c.disconnect_operation is distinct from p_operation',
    'c.disconnect_operation<>p_operation'];
  outcome constant text[] := array['p_operation is null or p_outcome is null or p_outcome not in',
    'p_operation is null or p_outcome not in'];
  lock_before constant text := current_setting('lock_timeout');
  limit_before constant text := current_setting('transaction_timeout');
  edits text[]; upgraded boolean; status_digest text; digest text; body text;
  column_count int; helper_count int; kept jsonb; kept_after jsonb;
begin
  perform set_config('lock_timeout','200ms',true);
  perform set_config('transaction_timeout','2s',true);
  if fn is null or status_fn is null then
    raise exception '0688 rollback requires the Google disconnect functions';
  end if;

  select md5(p.prosrc) into status_digest from pg_proc p where p.oid=status_fn;
  select count(*) into column_count from pg_attribute t
    where t.attrelid='atum_private.google_oauth_operations'::regclass and t.attnum>0 and not t.attisdropped
      and t.attname in ('requested_scopes','base_revision','base_state');
  helper_count := (to_regprocedure('atum_private.google_personal_scopes(text[])') is not null)::int
    + (to_regprocedure('atum_private.google_legacy_begin_snapshot()') is not null)::int;
  upgraded := case
    when status_digest='98f7c82b304ecd4e06986fd8605756a1' and column_count=0 and helper_count=0 then false
    when status_digest='1dfc22fec194872fa05b003ca94c94d2' and column_count=3 and helper_count=2 then true
  end;
  if upgraded is null then
    raise exception '0688 rollback: unrecognized Google consent schema'
      using detail=format('status %s, columns %s, helpers %s',
        coalesce(status_digest,'missing'),column_count,helper_count);
  end if;

  select md5(p.prosrc),to_jsonb(p)-'prosrc' into digest,kept from pg_proc p where p.oid=fn;
  if digest is distinct from body_c then
    raise exception '0688 rollback drift: %', fn
      using detail=format('0684 present %s, found %s',upgraded,coalesce(digest,'missing'));
  end if;
  if upgraded then edits:=outcome; else edits:=outcome||compare; end if;

  body:=pg_get_functiondef(fn);
  for i in 1..cardinality(edits) by 2 loop
    if (length(body)-length(replace(body,edits[i],'')))/length(edits[i]) is distinct from 1 then
      raise exception '0688 rollback expected one occurrence: %', edits[i];
    end if;
    body:=replace(body,edits[i],edits[i+1]);
  end loop;
  execute body;

  select md5(p.prosrc),to_jsonb(p)-'prosrc' into digest,kept_after from pg_proc p where p.oid=fn;
  if digest is distinct from (case when upgraded then body_b else body_a end) then
    raise exception '0688 rollback unexpected result: %', fn
      using detail=format('found %s',coalesce(digest,'missing'));
  end if;
  if kept_after is distinct from kept or (kept_after->>'prosecdef') is distinct from 'true' then
    raise exception '0688 rollback changed function metadata: %', fn;
  end if;

  perform set_config('lock_timeout',lock_before,true);
  perform set_config('transaction_timeout',limit_before,true);
end $guard$;
