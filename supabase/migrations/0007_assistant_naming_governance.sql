-- Assistant naming governance (design: docs/troly-mention-identity-design.md B3,
-- Codex findings #12 and #18).
--
-- 1. Naming becomes a three-state machine so concurrent turns cannot double-greet
--    or race the name: unprompted -> prompted -> done. `done` with a NULL name
--    means the user deflected the naming question; the display falls back to
--    "Trợ lý" and renaming stays available.
-- 2. `assistant_name` gets DB-side validation (length, control characters,
--    reserved specialist/platform names) as belt-and-braces under the app checks.
-- 3. The blanket authenticated UPDATE grant on atum.handles is narrowed to the
--    profile columns clients legitimately edit. assistant_name,
--    assistant_naming_state, and (previously silently mutable) handle become
--    server-only writes. RLS row policies are unchanged.

-- Clean existing rows before constraining. Anything that would violate the new
-- constraint reverts to the unnamed state rather than blocking the migration.
update atum.handles set assistant_name = null
  where assistant_name is not null
    and (char_length(trim(assistant_name)) not between 1 and 40
         or assistant_name ~ '[\n\r\t]'
         or lower(trim(assistant_name)) in ('moon', 'ben', 'andy', 'taylor', 'atum', 'admin'));

alter table atum.handles
  add column assistant_naming_state text not null default 'unprompted'
    constraint handles_assistant_naming_state_valid
      check (assistant_naming_state in ('unprompted', 'prompted', 'done'));

update atum.handles set assistant_naming_state = 'done' where assistant_name is not null;

alter table atum.handles
  add constraint handles_assistant_name_valid check (
    assistant_name is null or (
      char_length(trim(assistant_name)) between 1 and 40
      and assistant_name !~ '[\n\r\t]'
      and lower(trim(assistant_name)) not in ('moon', 'ben', 'andy', 'taylor', 'atum', 'admin')
    )
  );

revoke update on atum.handles from authenticated;
grant update (display_name, phone_discoverable) on atum.handles to authenticated;
