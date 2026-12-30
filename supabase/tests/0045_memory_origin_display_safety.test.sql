begin;

create extension if not exists pgtap with schema extensions;
select plan(11);

select ok(
  to_regprocedure('atum.safe_memory_origin_display_name(text,text)') is not null,
  'the approval-safe registry-name projection exists'
);
select is(
  (select provolatile::text from pg_proc where oid = 'atum.safe_memory_origin_display_name(text,text)'::regprocedure),
  'i',
  'the projection helper is immutable'
);
select ok(
  not has_function_privilege('authenticated', 'atum.safe_memory_origin_display_name(text,text)', 'EXECUTE'),
  'authenticated callers cannot invoke the internal projection helper'
);
select ok(
  not has_function_privilege('anon', 'atum.safe_memory_origin_display_name(text,text)', 'EXECUTE'),
  'anonymous callers cannot invoke the internal projection helper'
);
select is(
  atum.safe_memory_origin_display_name('Moon 🌙', 'moon'),
  'Moon 🌙',
  'safe Unicode registry names are preserved'
);
select is(
  atum.safe_memory_origin_display_name('Khmer' || chr(6068), 'moon'),
  'Khmer' || chr(6068),
  'non-control Khmer format-like marks are preserved'
);
select is(
  atum.safe_memory_origin_display_name('Mo‍on', 'moon'),
  'Moon',
  'format scalars such as zero-width joiner are removed'
);
select is(
  atum.safe_memory_origin_display_name(E'Moon\n\t', 'moon'),
  'Moon',
  'control scalars are removed'
);
select is(
  atum.safe_memory_origin_display_name('Moon‮exe', 'moon'),
  'Moonexe',
  'bidirectional format overrides cannot enter approval copy'
);
select is(
  atum.safe_memory_origin_display_name('‍   ‍', 'moon'),
  'moon',
  'an empty or whitespace-only sanitized name falls back to the safe registry slug'
);
select ok(
  char_length(atum.safe_memory_origin_display_name(repeat('🌙', 81), 'moon')) = 80
    and pg_get_functiondef('atum.load_specialist_turn_context(uuid,uuid)'::regprocedure)
      like '%atum.safe_memory_origin_display_name(source_app.display_name, source_app.slug)%',
  'names are capped at 80 Unicode scalars and the live loader applies the helper'
);

select * from finish();
rollback;
