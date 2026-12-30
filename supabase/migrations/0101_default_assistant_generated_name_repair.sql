-- Repair default assistants named by the naming gate's handle generator.
--
-- `0100` repaired default rows that were never named, and rows whose name was
-- verbatim the owner's own handle. It deliberately left alone any row the
-- naming state machine reported as answered (`assistant_naming_state = 'done'`)
-- while carrying a name — a name is evidence, and a migration must not throw
-- one away.
--
-- Production showed a third shape that is neither. `apps/shell`'s naming gate
-- generates a display handle from a closed word list:
--
--   adjectives: an binh sang xanh vui am hien minh
--   nouns:      sen mai may song tre thong sao nang
--   => `${adjective}-${noun}-${1000..9999}`      e.g. `hien-sao-6974`
--
-- and BOTH of its exits used to persist that generated string as the
-- assistant's name, marked `done`: the Skip button posted the handle, and
-- submitting an empty field fell back to it. So an account that declined to
-- name its assistant ended up with one named `hien-sao-6974`, recorded as a
-- deliberate choice. Nobody chose it.
--
-- The generator's output space is closed and tiny — 8 adjectives x 8 nouns x
-- 9000 numbers — so matching it exactly is a proof, not a heuristic: a person
-- naming their own assistant does not land inside a 576,000-string machine
-- alphabet by accident. Anything outside it is left alone, as `0100` left it.
--
-- The gate is fixed in the same change: skipping, and submitting an empty
-- field, now record the deflection the state machine already had a shape for
-- (`done` with a NULL name), so this repair is not needed again.

create temporary table generated_assistant_name_repair on commit preserve rows as
select a.id as assistant_id, h.user_id, h.assistant_naming_state as prior_state
from atum.assistants a
join atum.handles h on h.user_id = a.owner_user_id
where a.is_default
  and btrim(a.display_name) ~
    '^(an|binh|sang|xanh|vui|am|hien|minh)-(sen|mai|may|song|tre|thong|sao|nang)-[1-9][0-9]{3}$';

update atum.assistants a
  set display_name = 'Atum',
      slug = coalesce(a.slug, atum_private.default_assistant_slug(a.owner_user_id)),
      lifecycle_revision = a.lifecycle_revision + 1,
      updated_at = now()
  from generated_assistant_name_repair r
  where a.id = r.assistant_id and a.display_name is distinct from 'Atum';

-- Same reasoning as 0100: the write above fired `assistant_mirror_to_handle`,
-- which records a name as the owner's ANSWER. The generated name is cleared
-- rather than restored — restoring it would fire the reverse mirror and push
-- the handle back over the name just repaired — and the prior naming state is
-- put back, because being asked and declining is not the same as never being
-- asked.
update atum.handles h
  set assistant_name = null, assistant_naming_state = r.prior_state
  from generated_assistant_name_repair r
  where h.user_id = r.user_id
    and (h.assistant_name is not null or h.assistant_naming_state is distinct from r.prior_state);

drop table generated_assistant_name_repair;
