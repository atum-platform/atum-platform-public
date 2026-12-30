\set ON_ERROR_STOP on
-- Canonical catalog snapshot for the four 0030 objects affected by d521693.
-- Compare rows, never raw dump bytes or column ordinal positions.
-- STAGING_UPGRADE_AFFECTED_FUNCTIONS=claim_device_execution,claim_device_execution_transport_internal,record_device_heartbeat,resolve_device_installation

begin;
set transaction read only;
set local statement_timeout = '30s';
-- Keep regclass deparsing independent of the connecting role's search_path. A
-- restored Supabase admin role may include auth while the hosted pooler role
-- does not; the referenced relation is the same OID in both cases.
set local search_path = pg_catalog, public;

-- STAGING_UPGRADE_OUTPUT
select
  'column'::text as object_kind,
  attribute.attname::text as object_name,
  concat_ws('|',
    pg_catalog.format_type(attribute.atttypid, attribute.atttypmod),
    attribute.attnotnull::text,
    coalesce(pg_get_expr(default_value.adbin, default_value.adrelid), ''),
    attribute.attidentity,
    attribute.attgenerated
  ) as object_definition
from pg_attribute attribute
left join pg_attrdef default_value
  on default_value.adrelid = attribute.attrelid
 and default_value.adnum = attribute.attnum
where attribute.attrelid = 'atum.device_installations'::regclass
  and attribute.attnum > 0
  and not attribute.attisdropped

union all

select
  'constraint'::text,
  constraint_entry.conname::text,
  concat_ws('|', constraint_entry.contype::text, constraint_entry.convalidated::text,
    case
      -- pg_dump expands BETWEEN to a grouped >=/<= expression. PostgreSQL
      -- flattens that redundant Boolean grouping when the logical dump is
      -- restored, even though the constraint is unchanged. Canonicalize only
      -- the two exact equivalent renderings; every other definition remains
      -- byte-visible to the fixture comparison.
      when constraint_entry.conname = 'device_installations_client_version_check'
       and pg_get_constraintdef(constraint_entry.oid, false) in (
         'CHECK ((((char_length(client_version) >= 1) AND (char_length(client_version) <= 100)) AND (client_version !~ ''[[:space:]]''::text)))',
         'CHECK (((char_length(client_version) >= 1) AND (char_length(client_version) <= 100) AND (client_version !~ ''[[:space:]]''::text)))'
       )
      then 'CHECK (((char_length(client_version) >= 1) AND (char_length(client_version) <= 100) AND (client_version !~ ''[[:space:]]''::text)))'
      else pg_get_constraintdef(constraint_entry.oid, false)
    end)
from pg_constraint constraint_entry
where constraint_entry.conrelid = 'atum.device_installations'::regclass

union all

select
  'function'::text,
  concat(procedure_entry.proname, '(', pg_get_function_identity_arguments(procedure_entry.oid), ')'),
  md5(pg_get_functiondef(procedure_entry.oid))
from pg_proc procedure_entry
join pg_namespace namespace_entry on namespace_entry.oid = procedure_entry.pronamespace
where namespace_entry.nspname = 'atum'
  and procedure_entry.proname in (
    'claim_device_execution',
    'claim_device_execution_transport_internal',
    'record_device_heartbeat',
    'resolve_device_installation'
  )
order by object_kind, object_name;

commit;
