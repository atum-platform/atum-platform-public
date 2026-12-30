-- Operator archive, never a history-bypass flag. All copied bytes remain immutable.
begin;
create table atum_private.company_legacy_archive (
 batch uuid not null, company uuid not null, agent uuid not null, actor uuid not null,
 source_table text not null, primary_key jsonb not null, row_data jsonb not null,
 archived_at timestamptz not null default transaction_timestamp(),
 primary key(batch,source_table,primary_key)
);
alter table atum_private.company_legacy_archive enable row level security;
revoke all on atum_private.company_legacy_archive from public,anon,authenticated,service_role;
create function atum_private.company_archive_immutable() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin raise exception 'company_archive_append_only'; end $$;
-- Row-level for update/delete so a cleanup that matches no archived row is not refused; truncate is statement-level.
create trigger company_archive_immutable before update or delete
 on atum_private.company_legacy_archive for each row execute function atum_private.company_archive_immutable();
create trigger company_archive_immutable_truncate before truncate
 on atum_private.company_legacy_archive for each statement execute function atum_private.company_archive_immutable();

-- Derive keys from actual PKs rather than guessing composite identifiers.
create function atum_private.company_archive_key(p_table regclass,p_row jsonb) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
 select jsonb_object_agg(a.attname,p_row->a.attname)
 from pg_index i cross join lateral unnest(i.indkey) k(attnum)
 join pg_attribute a on a.attrelid=i.indrelid and a.attnum=k.attnum
 where i.indrelid=p_table and i.indisprimary
$$;
revoke all on function atum_private.company_archive_key(regclass,jsonb) from public,anon,authenticated,service_role;

create function atum.company_archive_legacy_history(p_company uuid,p_agent uuid,p_actor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
 b uuid:=gen_random_uuid(); t record; f record; r record; predicate text; n bigint;
 added bigint; removed bigint:=0; progress bigint; blocked boolean; live boolean;
 counts jsonb; digest_value text;
 roots text[]:=array['atum_private.company_ai_runs','atum_private.cloud_agent_home',
 'atum_private.cloud_agent_home_history','atum_private.agent_home_checkpoints',
 'atum_private.agent_home_placements','atum_private.cloud_agent_queue',
 'atum_private.cloud_agent_outbox','atum.matrix_invocations','atum_private.cloud_occurrences'];
begin
 if atum_private.company_role(p_actor,p_company) is distinct from 'admin' then raise exception 'company_archive_denied'; end if;
 if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'company_archive_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if not exists(select 1 from atum_private.company_ai_agents a join atum_private.cloud_enrollments e
 on e.agent=a.agent and e.owner=a.company and e.executor=a.executor
 where a.company=p_company and a.agent=p_agent and a.state='ready'
 and e.kind='company_ai' and e.state='active' and e.trust='trusted') then raise exception 'company_archive_denied'; end if;
 if exists(select 1 from atum_private.agent_runtime where agent=p_agent and
 (runtime<>'controller' or state<>'active' or desired<>'running')) then raise exception 'company_archive_runtime_denied'; end if;
 if to_regclass('atum_private.company_agent_homes') is not null then
 roots:=array_append(roots,'atum_private.company_agent_homes'); end if;
 -- Lock FK descendants before snapshotting; no cascading delete can escape the archive.
 -- Lock leases too: the shared answering fence covers native /1 and /2 writers (0532).
 lock table atum_private.company_ai_leases,atum_private.matrix_executor_leases in share row exclusive mode;
 for t in with recursive tables(oid) as (
 select unnest(roots)::regclass::oid union select c.conrelid from pg_constraint c join tables x on c.confrelid=x.oid where c.contype='f')
 select oid::regclass as rel from tables order by oid loop
 execute format('lock table %s in share row exclusive mode',t.rel);
 end loop;
 if exists(select 1 from atum_private.company_ai_leases l join atum_private.company_ai_agents a on a.executor=l.executor where a.agent=p_agent and l.expires_at>clock_timestamp())
 or exists(select 1 from atum_private.matrix_executor_leases where agent=p_agent and expires_at>clock_timestamp()) then raise exception 'company_fresh_busy'; end if;
 if to_regclass('atum_private.company_agent_homes') is not null then
 execute 'select exists(select 1 from atum_private.company_agent_home_leases l join atum_private.company_agent_homes h using(home) where h.agent=$1 and l.state=''held'' and l.expires_at>clock_timestamp())' into live using p_agent;
 if live then raise exception 'company_fresh_busy'; end if; end if;
 if exists(select 1 from atum_private.company_ai_runs where agent=p_agent and state not in ('published','cancelled','stopped','failed'))
 or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent and state not in ('done','dropped'))
 or exists(select 1 from atum_private.cloud_agent_outbox where agent_principal=p_agent and state not in ('published','superseded'))
 or exists(select 1 from atum.matrix_invocations where agent=p_agent and state<>'completed')
 or exists(select 1 from atum_private.agent_home_checkpoints where agent_principal=p_agent and state='reserved')
 then raise exception 'company_archive_pending_work'; end if;
 for t in select unnest(roots)::regclass as rel loop
 predicate:=case t.rel::text
 when 'atum_private.company_ai_runs' then 'agent=$3'
 when 'atum.matrix_invocations' then 'agent=$3'
 when 'atum_private.cloud_occurrences' then 'agent=$3'
 when 'atum_private.company_agent_homes' then 'agent=$3 and generation>0'
 when 'atum_private.agent_home_checkpoints' then 'agent_principal=$3 and state<>''genesis'''
 when 'atum_private.agent_home_placements' then 'agent_principal=$3 and selected_generation>1'
 else 'agent_principal=$3' end;
 execute format('insert into atum_private.company_legacy_archive(batch,company,agent,actor,source_table,primary_key,row_data)
 select $1,$2,$3,$4,%L,atum_private.company_archive_key(%L::regclass,to_jsonb(s)),to_jsonb(s) from %s s where %s',t.rel::text,t.rel::text,t.rel,predicate)
 using b,p_company,p_agent,p_actor;
 end loop;
 -- Follow real FK rows (including funding receipts and home metadata). Nothing is nulled,
 -- constraints/triggers remain enabled, no ON DELETE CASCADE is trusted to preserve bytes.
 loop
 added:=0;
 for f in select c.*,c.conrelid::regclass as child,c.confrelid::regclass as parent from pg_constraint c
 where c.contype='f' and c.confrelid in (select distinct source_table::regclass from atum_private.company_legacy_archive where batch=b) loop
 select string_agg(format('to_jsonb(s)->%L = a.row_data->%L',ca.attname,pa.attname),' and ')
 into predicate from unnest(f.conkey,f.confkey) k(ck,pk)
 join pg_attribute ca on ca.attrelid=f.conrelid and ca.attnum=k.ck
 join pg_attribute pa on pa.attrelid=f.confrelid and pa.attnum=k.pk;
 execute format('insert into atum_private.company_legacy_archive(batch,company,agent,actor,source_table,primary_key,row_data)
 select $1,$2,$3,$4,%L,atum_private.company_archive_key(%L::regclass,to_jsonb(s)),to_jsonb(s)
 from %s s join atum_private.company_legacy_archive a on a.batch=$1 and a.source_table=%L and %s on conflict do nothing',f.child::text,f.child::text,f.child,f.parent::text,predicate)
 using b,p_company,p_agent,p_actor;
 get diagnostics n=row_count; added:=added+n;
 end loop;
 exit when added=0;
 end loop;
 if exists(select 1 from atum_private.company_legacy_archive where batch=b and
 ((row_data ? 'company' and row_data->>'company' is distinct from p_company::text)
 or (row_data ? 'agent' and row_data->>'agent' is distinct from p_agent::text)
 or (row_data ? 'agent_principal' and row_data->>'agent_principal' is distinct from p_agent::text)))
 then raise exception 'company_archive_scope_denied'; end if;
 -- Preserve financial and product records in their native live stores. Unexpected
 -- dependencies require an explicit design, never a recursive financial purge.
 if exists(select 1 from atum_private.company_legacy_archive where batch=b and
 (source_table like 'ledger.%' or source_table in ('atum_private.company_funding_reservations',
 'atum.cloud_admission_reservations','atum_private.cloud_model_grants') or source_table like 'atum_private.company_board%'))
 then raise exception 'company_archive_financial_or_board_dependency'; end if;
 -- Deferred NO ACTION cycles (run <-> funding) are checked at transaction commit.
 set constraints all deferred;
 loop
 progress:=0;
 for r in select * from atum_private.company_legacy_archive where batch=b order by source_table,primary_key loop
 blocked:=false;
 for f in select c.*,c.conrelid::regclass as child from pg_constraint c where c.contype='f'
 and c.confrelid=r.source_table::regclass and not(c.condeferrable and c.confdeltype='a') loop
 select string_agg(format('to_jsonb(s)->%L = $1->%L',ca.attname,pa.attname),' and ')
 into predicate from unnest(f.conkey,f.confkey) k(ck,pk)
 join pg_attribute ca on ca.attrelid=f.conrelid and ca.attnum=k.ck
 join pg_attribute pa on pa.attrelid=f.confrelid and pa.attnum=k.pk;
 execute format('select exists(select 1 from %s s where %s)',f.child,predicate) into live using r.row_data;
 if live then blocked:=true; exit; end if;
 end loop;
 if not blocked then
 execute format('delete from %s s where to_jsonb(s)=$1',r.source_table::regclass) using r.row_data;
 get diagnostics n=row_count; progress:=progress+n;
 end if;
 end loop;
 removed:=removed+progress;
 exit when progress=0;
 end loop;
 if removed<>(select count(*) from atum_private.company_legacy_archive where batch=b) then raise exception 'company_archive_dependency_refused'; end if;
 perform atum_private.company_fresh_empty(p_company,p_agent);
 -- Return cumulative immutable receipt on retry, never replace or duplicate old rows.
 select jsonb_object_agg(x.source_table,x.n) into counts from
 (select source_table,count(*) n from atum_private.company_legacy_archive where company=p_company and agent=p_agent group by source_table) x;
 select encode(extensions.digest(coalesce(string_agg(jsonb_build_array(source_table,primary_key,row_data)::text,E'\n' order by source_table,primary_key,batch),''),'sha256'),'hex') into digest_value
 from atum_private.company_legacy_archive where company=p_company and agent=p_agent;
 return jsonb_build_object('archivedNow',removed,'counts',coalesce(counts,'{}'::jsonb),'sha256',digest_value);
end $$;
revoke all on function atum.company_archive_legacy_history(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_archive_legacy_history(uuid,uuid,uuid) to service_role;
-- /1 runs contain event/pointer metadata, not plaintext. Return the exact native
-- references; NULL text is explicitly unavailable, never a fabricated summary.
create function atum.company_archived_legacy_turns(p_company uuid,p_agent uuid,p_actor uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
 if atum_private.company_role(p_actor,p_company) is distinct from 'admin' then raise exception 'company_archive_denied'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('task',r.row_data->'task',
 'run',r.row_data,'promptText',null,'answerText',null,'textState','external_bytes_required',
 'outbox',(select coalesce(jsonb_agg(o.row_data),'[]'::jsonb) from atum_private.company_legacy_archive o
 where o.company=p_company and o.agent=p_agent and o.source_table='atum_private.cloud_agent_outbox'
 and o.row_data->'queue_seq'=r.row_data->'queue_seq')) order by r.row_data->>'created_at',r.primary_key)
 from atum_private.company_legacy_archive r where company=p_company and agent=p_agent
 and source_table='atum_private.company_ai_runs'),'[]'::jsonb);
end $$;
revoke all on function atum.company_archived_legacy_turns(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_archived_legacy_turns(uuid,uuid,uuid) to service_role;
commit;
