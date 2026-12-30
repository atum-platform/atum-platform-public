-- Assistant names: one rule set on every path, and the default assistant can be renamed.
--
-- Until now a name was 1–40 characters without control characters, and five words were
-- refused. Anything else went through: other scripts drawn like Latin letters ("Аtum" with a
-- Cyrillic А), invisible joiners, right-to-left overrides, framed letters ("🅰️tum"), staff
-- names inside longer names ("Founder Atum", "Moon 2"), and two assistants of one person with
-- the same name. The desktop now refuses all of these (atum-app apps/desktop/shared/
-- matrix-assistant-name.ts, rule set v5, commit ad9dae7672). This migration makes the platform
-- refuse exactly the same names, so no client, old or new, can store one.
--
-- 1. THE RULES. Section 1 below is generated from the desktop module by
--    atum-app apps/desktop/scripts/assistant-name-sql.mjs, unedited, so the two cannot drift.
--    A name is NFC, 1–40 code points, one line, made of Latin letters (those that are an ASCII
--    letter plus accents, and đ ß æ ø œ ł ı), Han, kana, Hangul, ASCII digits, spaces, ' - . &
--    and emoji (never a framed letter, keycap or check mark), with at least one letter or
--    digit, and not kana together with Hangul. Reserved: Atum's own names (atum, moon, ben,
--    andy, taylor, admin, founder, support), compared on a skeleton that removes accents and
--    merges look-alikes (rn/m, vv/w, i/l/1, 0/o, 5/s, cl/d, y/i), word by word and at the word
--    breaks a reader sees inside a word ("MoonOfficial", "Lan2Atum"), with flags read as their
--    two letters ("🇦🇹um") and an emoji between two letters as one or two letters ("M👀n").
--    With no visible break, two of Atum's names joined, or one joined to a role word
--    ("MOONOFFICIAL", "benbot"), is refused; two or more other characters before a word's
--    letters are read as one letter each ("ハ丁UM").
--    The CJK spellings of Atum are refused inside any word. Only the default assistant may be
--    called Atum, as its whole name and nothing more ("Hỗ trợ Atum" is refused for it too).
--    Moon, Ben, Andy and Taylor are people's names too (owner, 2026-10-06): one may be a word
--    of a person's longer name ("Andy Nguyễn", "Ben Nguyễn", "Taylor Swift", "Moon Jae-in")
--    when another word has two or more Latin letters and is not one of Atum's names, and no
--    role word (official, bot, team, hỗ trợ, chính thức, quản trị, the specialists' titles…)
--    is a word, a part of one, a run of words or a long one glued on. Never the whole name,
--    never joined with no break, never two of Atum's names alone; atum, admin, founder and
--    support are not people's names and stay refused as any word.
--    Flags are the 259 recommended ones and the 3 recommended tag flags only. The one place
--    the server is looser than the desktop: any join (U+200D) of allowed pictographs, which
--    draws as pictographs, never as a letter.
--
-- 2. NORMALIZING. The desktop stores names in one form: NFC, every space and tab as one
--    space, NFKC on the text between emoji (full-width and other compatibility forms become
--    plain letters, so "Ａｔｕｍ" is Atum), smart quotes and Unicode hyphens as ' and -, trimmed.
--    `assistant_name_normalize` does the same here, so a client that sends another form gets
--    the stored one, and the checks run on what is stored.
--
-- 3. ERRORS. The write paths refuse with `assistant_name_invalid` (22023), `assistant_name_reserved`
--    (22023) or `assistant_name_taken` (23505); the Shell answers 422 with that code.
--    Duplicates compare `assistant_name_key` (accents kept, so "Mai" and "Mãi" can coexist)
--    among the owner's live assistants, and only when the name changes: a person who already
--    has two assistants with one name can still edit either one's persona.
--
-- 4. THE DEFAULT ASSISTANT CAN BE RENAMED (owner decision D1, 2026-10-05). No lock was ever
--    written into SQL (0141 lets the default row change name), so nothing is lifted here; the
--    default row is held to every reserved rule except the whole name "Atum". Its legacy projection,
--    `atum.handles.assistant_name`, already follows a rename of an `owner_user_id` default in
--    the same transaction (0085/0100 `assistants_mirror_to_handle`), and both mention lookups
--    (0083, 0087) read that column. Matrix-owned assistants (`owner_principal`) have no handles
--    row: 0141 isolates them from the legacy tables on purpose, and Matrix mentions carry the
--    Matrix ID, so a rename cannot break one. `handles_assistant_name_valid` now applies the
--    same rule as the default row, so the reverse mirror (`handles_mirror_to_assistant`) cannot
--    write a name the assistants table refuses.
--
-- Production: run the read-only preflight in docs/session-logs/2026-10-05-assistant-name-rules.md
-- first. Both constraints are validated here; if any existing row fails them, this migration
-- stops and changes nothing.

-- ── 1. The rule set (generated; do not edit by hand) ────────────────────────────────────

-- Assistant names, rule set v5 (Unicode 16.0): generated by atum-app
-- apps/desktop/scripts/assistant-name-sql.mjs from apps/desktop/shared/matrix-assistant-name.ts.
-- Locale-independent: no [[:alnum:]], and lower() only after letters are ASCII.

-- Latin letters and ASCII digits: what a skeleton is made of.
create or replace function atum_private.assistant_name_latin() returns text
language sql immutable parallel safe as $f$ select '[0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]'::text $f$;

-- One emoji: pictographs with a selector and skin tone joined by U+200D, a recommended (RGI)
-- flag, one of the three recommended tag flags, or a lone skin tone. Never a framed letter,
-- keycap or check mark. Any join of allowed pictographs passes, where the desktop takes only
-- recommended ones: such a join draws as pictographs, never as a letter.
create or replace function atum_private.assistant_name_emoji() returns text
language sql immutable parallel safe as $f$ select '(?:[\u203C\u2049\u2194-\u2199\u21A9-\u21AA\u231A-\u231B\u2328\u23CF\u23E9-\u23F3\u23F8-\u23FA\u25AA-\u25AB\u25B6\u25C0\u25FB-\u25FE\u2600-\u2604\u260E\u2614-\u2615\u2618\u261D\u2620\u2622-\u2623\u2626\u262A\u262E-\u262F\u2638-\u263A\u2640\u2642\u2648-\u2653\u265F-\u2660\u2663\u2665-\u2666\u2668\u267B\u267E-\u267F\u2692-\u2697\u2699\u269B-\u269C\u26A0-\u26A1\u26A7\u26AA-\u26AB\u26B0-\u26B1\u26BD-\u26BE\u26C4-\u26C5\u26C8\u26CE-\u26CF\u26D1\u26D3-\u26D4\u26E9-\u26EA\u26F0-\u26F5\u26F7-\u26FA\u26FD\u2702\u2708-\u270D\u270F\u2712\u2716\u271D\u2721\u2728\u2733-\u2734\u2744\u2747\u274C\u274E\u2753-\u2755\u2757\u2763-\u2764\u2795-\u2797\u27A1\u27B0\u27BF\u2934-\u2935\u2B05-\u2B07\u2B1B-\u2B1C\u2B50\u2B55\u3030\u303D\u3297\u3299\U0001F004\U0001F0CF\U0001F201-\U0001F202\U0001F21A\U0001F22F\U0001F232-\U0001F23A\U0001F250-\U0001F251\U0001F300-\U0001F321\U0001F324-\U0001F393\U0001F396-\U0001F397\U0001F399-\U0001F39B\U0001F39E-\U0001F3F0\U0001F3F3-\U0001F3F5\U0001F3F7-\U0001F3FA\U0001F400-\U0001F4FD\U0001F4FF-\U0001F518\U0001F51E\U0001F525-\U0001F53D\U0001F549-\U0001F54E\U0001F550-\U0001F567\U0001F56F-\U0001F570\U0001F573-\U0001F57A\U0001F587\U0001F58A-\U0001F58D\U0001F590\U0001F595-\U0001F596\U0001F5A4-\U0001F5A5\U0001F5A8\U0001F5B1-\U0001F5B2\U0001F5BC\U0001F5C2-\U0001F5C4\U0001F5D1-\U0001F5D3\U0001F5DC-\U0001F5DE\U0001F5E1\U0001F5E3\U0001F5E8\U0001F5EF\U0001F5F3\U0001F5FA-\U0001F64F\U0001F680-\U0001F6C5\U0001F6CB-\U0001F6D2\U0001F6D5-\U0001F6D7\U0001F6DC-\U0001F6E5\U0001F6E9\U0001F6EB-\U0001F6EC\U0001F6F0\U0001F6F3-\U0001F6FC\U0001F7E0-\U0001F7EB\U0001F7F0\U0001F90C-\U0001F93A\U0001F93C-\U0001F945\U0001F947-\U0001F9FF\U0001FA70-\U0001FA7C\U0001FA80-\U0001FA89\U0001FA8F-\U0001FAC6\U0001FACE-\U0001FADC\U0001FADF-\U0001FAE9\U0001FAF0-\U0001FAF8][\uFE0E\uFE0F]?[\U0001F3FB-\U0001F3FF]?(?:\u200D[\u203C\u2049\u2194-\u2199\u21A9-\u21AA\u231A-\u231B\u2328\u23CF\u23E9-\u23F3\u23F8-\u23FA\u25AA-\u25AB\u25B6\u25C0\u25FB-\u25FE\u2600-\u2604\u260E\u2614-\u2615\u2618\u261D\u2620\u2622-\u2623\u2626\u262A\u262E-\u262F\u2638-\u263A\u2640\u2642\u2648-\u2653\u265F-\u2660\u2663\u2665-\u2666\u2668\u267B\u267E-\u267F\u2692-\u2697\u2699\u269B-\u269C\u26A0-\u26A1\u26A7\u26AA-\u26AB\u26B0-\u26B1\u26BD-\u26BE\u26C4-\u26C5\u26C8\u26CE-\u26CF\u26D1\u26D3-\u26D4\u26E9-\u26EA\u26F0-\u26F5\u26F7-\u26FA\u26FD\u2702\u2708-\u270D\u270F\u2712\u2716\u271D\u2721\u2728\u2733-\u2734\u2744\u2747\u274C\u274E\u2753-\u2755\u2757\u2763-\u2764\u2795-\u2797\u27A1\u27B0\u27BF\u2934-\u2935\u2B05-\u2B07\u2B1B-\u2B1C\u2B50\u2B55\u3030\u303D\u3297\u3299\U0001F004\U0001F0CF\U0001F201-\U0001F202\U0001F21A\U0001F22F\U0001F232-\U0001F23A\U0001F250-\U0001F251\U0001F300-\U0001F321\U0001F324-\U0001F393\U0001F396-\U0001F397\U0001F399-\U0001F39B\U0001F39E-\U0001F3F0\U0001F3F3-\U0001F3F5\U0001F3F7-\U0001F3FA\U0001F400-\U0001F4FD\U0001F4FF-\U0001F518\U0001F51E\U0001F525-\U0001F53D\U0001F549-\U0001F54E\U0001F550-\U0001F567\U0001F56F-\U0001F570\U0001F573-\U0001F57A\U0001F587\U0001F58A-\U0001F58D\U0001F590\U0001F595-\U0001F596\U0001F5A4-\U0001F5A5\U0001F5A8\U0001F5B1-\U0001F5B2\U0001F5BC\U0001F5C2-\U0001F5C4\U0001F5D1-\U0001F5D3\U0001F5DC-\U0001F5DE\U0001F5E1\U0001F5E3\U0001F5E8\U0001F5EF\U0001F5F3\U0001F5FA-\U0001F64F\U0001F680-\U0001F6C5\U0001F6CB-\U0001F6D2\U0001F6D5-\U0001F6D7\U0001F6DC-\U0001F6E5\U0001F6E9\U0001F6EB-\U0001F6EC\U0001F6F0\U0001F6F3-\U0001F6FC\U0001F7E0-\U0001F7EB\U0001F7F0\U0001F90C-\U0001F93A\U0001F93C-\U0001F945\U0001F947-\U0001F9FF\U0001FA70-\U0001FA7C\U0001FA80-\U0001FA89\U0001FA8F-\U0001FAC6\U0001FACE-\U0001FADC\U0001FADF-\U0001FAE9\U0001FAF0-\U0001FAF8][\uFE0E\uFE0F]?[\U0001F3FB-\U0001F3FF]?)*|\U0001F1E6[\U0001F1E8-\U0001F1EC\U0001F1EE\U0001F1F1-\U0001F1F2\U0001F1F4\U0001F1F6-\U0001F1FA\U0001F1FC-\U0001F1FD\U0001F1FF]|\U0001F1E7[\U0001F1E6-\U0001F1E7\U0001F1E9-\U0001F1EF\U0001F1F1-\U0001F1F4\U0001F1F6-\U0001F1F9\U0001F1FB-\U0001F1FC\U0001F1FE-\U0001F1FF]|\U0001F1E8[\U0001F1E6\U0001F1E8-\U0001F1E9\U0001F1EB-\U0001F1EE\U0001F1F0-\U0001F1F7\U0001F1FA-\U0001F1FF]|\U0001F1E9[\U0001F1EA\U0001F1EC\U0001F1EF-\U0001F1F0\U0001F1F2\U0001F1F4\U0001F1FF]|\U0001F1EA[\U0001F1E6\U0001F1E8\U0001F1EA\U0001F1EC-\U0001F1ED\U0001F1F7-\U0001F1FA]|\U0001F1EB[\U0001F1EE-\U0001F1F0\U0001F1F2\U0001F1F4\U0001F1F7]|\U0001F1EC[\U0001F1E6-\U0001F1E7\U0001F1E9-\U0001F1EE\U0001F1F1-\U0001F1F3\U0001F1F5-\U0001F1FA\U0001F1FC\U0001F1FE]|\U0001F1ED[\U0001F1F0\U0001F1F2-\U0001F1F3\U0001F1F7\U0001F1F9-\U0001F1FA]|\U0001F1EE[\U0001F1E8-\U0001F1EA\U0001F1F1-\U0001F1F4\U0001F1F6-\U0001F1F9]|\U0001F1EF[\U0001F1EA\U0001F1F2\U0001F1F4-\U0001F1F5]|\U0001F1F0[\U0001F1EA\U0001F1EC-\U0001F1EE\U0001F1F2-\U0001F1F3\U0001F1F5\U0001F1F7\U0001F1FC\U0001F1FE-\U0001F1FF]|\U0001F1F1[\U0001F1E6-\U0001F1E8\U0001F1EE\U0001F1F0\U0001F1F7-\U0001F1FB\U0001F1FE]|\U0001F1F2[\U0001F1E6\U0001F1E8-\U0001F1ED\U0001F1F0-\U0001F1FF]|\U0001F1F3[\U0001F1E6\U0001F1E8\U0001F1EA-\U0001F1EC\U0001F1EE\U0001F1F1\U0001F1F4-\U0001F1F5\U0001F1F7\U0001F1FA\U0001F1FF]|\U0001F1F4[\U0001F1F2]|\U0001F1F5[\U0001F1E6\U0001F1EA-\U0001F1ED\U0001F1F0-\U0001F1F3\U0001F1F7-\U0001F1F9\U0001F1FC\U0001F1FE]|\U0001F1F6[\U0001F1E6]|\U0001F1F7[\U0001F1EA\U0001F1F4\U0001F1F8\U0001F1FA\U0001F1FC]|\U0001F1F8[\U0001F1E6-\U0001F1EA\U0001F1EC-\U0001F1F4\U0001F1F7-\U0001F1F9\U0001F1FB\U0001F1FD-\U0001F1FF]|\U0001F1F9[\U0001F1E6\U0001F1E8-\U0001F1E9\U0001F1EB-\U0001F1ED\U0001F1EF-\U0001F1F4\U0001F1F7\U0001F1F9\U0001F1FB-\U0001F1FC\U0001F1FF]|\U0001F1FA[\U0001F1E6\U0001F1EC\U0001F1F2-\U0001F1F3\U0001F1F8\U0001F1FE-\U0001F1FF]|\U0001F1FB[\U0001F1E6\U0001F1E8\U0001F1EA\U0001F1EC\U0001F1EE\U0001F1F3\U0001F1FA]|\U0001F1FC[\U0001F1EB\U0001F1F8]|\U0001F1FD[\U0001F1F0]|\U0001F1FE[\U0001F1EA\U0001F1F9]|\U0001F1FF[\U0001F1E6\U0001F1F2\U0001F1FC]|\U0001F3F4\U000E0067\U000E0062\U000E0065\U000E006E\U000E0067\U000E007F|\U0001F3F4\U000E0067\U000E0062\U000E0073\U000E0063\U000E0074\U000E007F|\U0001F3F4\U000E0067\U000E0062\U000E0077\U000E006C\U000E0073\U000E007F|[\U0001F3FB-\U0001F3FF])'::text $f$;

-- What the desktop stores passes; anything else fails (refused, never repaired).
create or replace function atum_private.assistant_name_shape_ok(p text) returns boolean
language sql immutable strict parallel safe as $f$
  select p = normalize(p, NFC)
    and char_length(p) between 1 and 40
    and p !~ '^ | $|  '
    and p ~ ('^(?:' || atum_private.assistant_name_emoji() || '|[ ''.&,0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9\u3005\u3400-\u4DBF\u4E00-\u9FFF\uFA0E-\uFA0F\uFA11\uFA13-\uFA14\uFA1F\uFA21\uFA23-\uFA24\uFA27-\uFA29\U00020000-\U0002A6DF\U0002A700-\U0002B739\U0002B740-\U0002B81D\U0002B820-\U0002CEA1\U0002CEB0-\U0002EBE0\U0002EBF0-\U0002EE5D\U00030000-\U0003134A\U00031350-\U000323AF\u3041-\u3096\u309D-\u309E\u30A1-\u30FA\u30FC-\u30FE\uAC00-\uD7A3-])+$')
    and p ~ '[0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9\u3005\u3400-\u4DBF\u4E00-\u9FFF\uFA0E-\uFA0F\uFA11\uFA13-\uFA14\uFA1F\uFA21\uFA23-\uFA24\uFA27-\uFA29\U00020000-\U0002A6DF\U0002A700-\U0002B739\U0002B740-\U0002B81D\U0002B820-\U0002CEA1\U0002CEB0-\U0002EBE0\U0002EBF0-\U0002EE5D\U00030000-\U0003134A\U00031350-\U000323AF\u3041-\u3096\u309D-\u309E\u30A1-\u30FA\u30FC-\u30FE\uAC00-\uD7A3]'
    and not (p ~ '[\u3041-\u3096\u309D-\u309E\u30A1-\u30FA\u30FC-\u30FE]' and p ~ '[\uAC00-\uD7A3]')
$f$;

-- assistantNameKey: duplicates and the exact reserved names (accents kept, look merges).
create or replace function atum_private.assistant_name_key(p text) returns text
language sql immutable strict parallel safe as $f$
  select normalize(replace(replace(replace(replace(replace(replace(replace(translate(lower(normalize(regexp_replace(regexp_replace(p, atum_private.assistant_name_emoji(), '', 'g'), '[ ''.&,-]', '', 'g'), NFD)), 'ÆØĐŁŒẞ', 'æøđłœß'), 'rn', 'm'), 'vv', 'w'), 'i', 'l'), '1', 'l'), '0', 'o'), '5', 's'), 'cl', 'd'), NFC)
$f$;

-- A Latin text's skeleton: accents out, the letters that do not decompose spelled out,
-- lowercase, then the sound and look merges in order.
create or replace function atum_private.assistant_name_skeleton(p text) returns text
language sql immutable strict parallel safe as $f$
  select replace(replace(replace(replace(replace(replace(replace(replace(lower(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(regexp_replace(normalize(p, NFD), '[\u0300-\u036F]', '', 'g'), 'Æ', 'ae'), 'Ø', 'o'), 'ß', 'ss'), 'æ', 'ae'), 'ø', 'o'), 'Đ', 'd'), 'đ', 'd'), 'ı', 'i'), 'Ł', 'l'), 'ł', 'l'), 'Œ', 'oe'), 'œ', 'oe'), 'ẞ', 'ss')), 'y', 'i'), 'rn', 'm'), 'vv', 'w'), 'i', 'l'), '1', 'l'), '0', 'o'), '5', 's'), 'cl', 'd')
$f$;

-- foldAssistantName: the whole name's Latin letters and digits through the skeleton.
create or replace function atum_private.fold_name(p text) returns text
language sql immutable strict parallel safe as $f$
  select atum_private.assistant_name_skeleton(regexp_replace(regexp_replace(p, atum_private.assistant_name_emoji(), '', 'g'), '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]', '', 'g'))
$f$;

-- isReservedAssistantName (see the candidates and rules in the rule set). Flags are read as
-- their two capital letters first, as Windows draws them. Moon, Ben, Andy and Taylor may be a
-- word of a person's longer name ("Andy Nguyễn"), never the whole name or next to a role word.
create or replace function atum_private.assistant_name_reserved(p text, is_default boolean) returns boolean
language plpgsql immutable strict parallel safe as $f$
declare
  latin constant text := atum_private.assistant_name_latin();
  other constant text := '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9 ''.&,-]';
  glued constant text := '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9 ''.&,*?-]';
  separators constant text := '[ ''.&,-]+';
  lettered constant text := translate(p, E'\U0001F1E6\U0001F1E7\U0001F1E8\U0001F1E9\U0001F1EA\U0001F1EB\U0001F1EC\U0001F1ED\U0001F1EE\U0001F1EF\U0001F1F0\U0001F1F1\U0001F1F2\U0001F1F3\U0001F1F4\U0001F1F5\U0001F1F6\U0001F1F7\U0001F1F8\U0001F1F9\U0001F1FA\U0001F1FB\U0001F1FC\U0001F1FD\U0001F1FE\U0001F1FF', 'ABCDEFGHIJKLMNOPQRSTUVWXYZ');
  key constant text := atum_private.assistant_name_key(lettered);
  folds constant text[] := array['atum', 'moon', 'andl', 'tallor', 'admln', 'founder', 'support'];
  person_folds constant text[] := array['moon', 'andl', 'tallor'];
  brand_folds constant text[] := array['atum', 'admln', 'founder', 'support'];
  roles constant text[] := array['offldal', 'bot', 'team', 'staff', 'hq', 'al', 'app', 'help', 'care', 'desk', 'real', 'vn', 'cskh', 'hotro', 'chlnhthuc', 'quantrl', 'chulengla', 'spedallst', 'chlemtlnh', 'astrologl', 'tlnhthan', 'mental', 'emotlonal', 'gulde', 'huongnghlep', 'career', 'careers', 'counselor', 'talchlnh', 'flnance', 'flnandal', 'nghlencuu', 'research'];
  affixes constant text[] := array['offldal', 'cskh', 'hotro', 'chlnhthuc', 'quantrl', 'chulengla', 'spedallst', 'chlemtlnh', 'astrologl', 'tlnhthan', 'mental', 'emotlonal', 'huongnghlep', 'career', 'careers', 'counselor', 'talchlnh', 'flnance', 'flnandal', 'nghlencuu', 'research', 'admln', 'founder', 'support'];
  pairs constant text[] := array['atumatum', 'atummoon', 'atumandl', 'atumtallor', 'atumadmln', 'atumfounder', 'atumsupport', 'atumben', 'moonatum', 'moonmoon', 'moonandl', 'moontallor', 'moonadmln', 'moonfounder', 'moonsupport', 'moonben', 'andlatum', 'andlmoon', 'andlandl', 'andltallor', 'andladmln', 'andlfounder', 'andlsupport', 'andlben', 'talloratum', 'tallormoon', 'tallorandl', 'tallortallor', 'talloradmln', 'tallorfounder', 'tallorsupport', 'tallorben', 'admlnatum', 'admlnmoon', 'admlnandl', 'admlntallor', 'admlnadmln', 'admlnfounder', 'admlnsupport', 'admlnben', 'founderatum', 'foundermoon', 'founderandl', 'foundertallor', 'founderadmln', 'founderfounder', 'foundersupport', 'founderben', 'supportatum', 'supportmoon', 'supportandl', 'supporttallor', 'supportadmln', 'supportfounder', 'supportsupport', 'supportben', 'benatum', 'benmoon', 'benandl', 'bentallor', 'benadmln', 'benfounder', 'bensupport', 'benben', 'atumoffldal', 'offldalatum', 'atumbot', 'botatum', 'atumteam', 'teamatum', 'atumstaff', 'staffatum', 'atumhq', 'hqatum', 'atumal', 'alatum', 'atumapp', 'appatum', 'atumhelp', 'helpatum', 'atumcare', 'careatum', 'atumdesk', 'deskatum', 'atumreal', 'realatum', 'atumvn', 'vnatum', 'atumcskh', 'cskhatum', 'atumhotro', 'hotroatum', 'atumchlnhthuc', 'chlnhthucatum', 'atumquantrl', 'quantrlatum', 'atumchulengla', 'chulenglaatum', 'atumspedallst', 'spedallstatum', 'atumchlemtlnh', 'chlemtlnhatum', 'atumastrologl', 'astrologlatum', 'atumtlnhthan', 'tlnhthanatum', 'atummental', 'mentalatum', 'atumemotlonal', 'emotlonalatum', 'atumgulde', 'guldeatum', 'atumhuongnghlep', 'huongnghlepatum', 'atumcareer', 'careeratum', 'atumcareers', 'careersatum', 'atumcounselor', 'counseloratum', 'atumtalchlnh', 'talchlnhatum', 'atumflnance', 'flnanceatum', 'atumflnandal', 'flnandalatum', 'atumnghlencuu', 'nghlencuuatum', 'atumresearch', 'researchatum', 'moonoffldal', 'offldalmoon', 'moonbot', 'botmoon', 'moonteam', 'teammoon', 'moonstaff', 'staffmoon', 'moonhq', 'hqmoon', 'moonal', 'almoon', 'moonapp', 'appmoon', 'moonhelp', 'helpmoon', 'mooncare', 'caremoon', 'moondesk', 'deskmoon', 'moonreal', 'realmoon', 'moonvn', 'vnmoon', 'mooncskh', 'cskhmoon', 'moonhotro', 'hotromoon', 'moonchlnhthuc', 'chlnhthucmoon', 'moonquantrl', 'quantrlmoon', 'moonchulengla', 'chulenglamoon', 'moonspedallst', 'spedallstmoon', 'moonchlemtlnh', 'chlemtlnhmoon', 'moonastrologl', 'astrologlmoon', 'moontlnhthan', 'tlnhthanmoon', 'moonmental', 'mentalmoon', 'moonemotlonal', 'emotlonalmoon', 'moongulde', 'guldemoon', 'moonhuongnghlep', 'huongnghlepmoon', 'mooncareer', 'careermoon', 'mooncareers', 'careersmoon', 'mooncounselor', 'counselormoon', 'moontalchlnh', 'talchlnhmoon', 'moonflnance', 'flnancemoon', 'moonflnandal', 'flnandalmoon', 'moonnghlencuu', 'nghlencuumoon', 'moonresearch', 'researchmoon', 'andloffldal', 'offldalandl', 'andlbot', 'botandl', 'andlteam', 'teamandl', 'andlstaff', 'staffandl', 'andlhq', 'hqandl', 'andlal', 'alandl', 'andlapp', 'appandl', 'andlhelp', 'helpandl', 'andlcare', 'careandl', 'andldesk', 'deskandl', 'andlreal', 'realandl', 'andlvn', 'vnandl', 'andlcskh', 'cskhandl', 'andlhotro', 'hotroandl', 'andlchlnhthuc', 'chlnhthucandl', 'andlquantrl', 'quantrlandl', 'andlchulengla', 'chulenglaandl', 'andlspedallst', 'spedallstandl', 'andlchlemtlnh', 'chlemtlnhandl', 'andlastrologl', 'astrologlandl', 'andltlnhthan', 'tlnhthanandl', 'andlmental', 'mentalandl', 'andlemotlonal', 'emotlonalandl', 'andlgulde', 'guldeandl', 'andlhuongnghlep', 'huongnghlepandl', 'andlcareer', 'careerandl', 'andlcareers', 'careersandl', 'andlcounselor', 'counselorandl', 'andltalchlnh', 'talchlnhandl', 'andlflnance', 'flnanceandl', 'andlflnandal', 'flnandalandl', 'andlnghlencuu', 'nghlencuuandl', 'andlresearch', 'researchandl', 'talloroffldal', 'offldaltallor', 'tallorbot', 'bottallor', 'tallorteam', 'teamtallor', 'tallorstaff', 'stafftallor', 'tallorhq', 'hqtallor', 'talloral', 'altallor', 'tallorapp', 'apptallor', 'tallorhelp', 'helptallor', 'tallorcare', 'caretallor', 'tallordesk', 'desktallor', 'tallorreal', 'realtallor', 'tallorvn', 'vntallor', 'tallorcskh', 'cskhtallor', 'tallorhotro', 'hotrotallor', 'tallorchlnhthuc', 'chlnhthuctallor', 'tallorquantrl', 'quantrltallor', 'tallorchulengla', 'chulenglatallor', 'tallorspedallst', 'spedallsttallor', 'tallorchlemtlnh', 'chlemtlnhtallor', 'tallorastrologl', 'astrologltallor', 'tallortlnhthan', 'tlnhthantallor', 'tallormental', 'mentaltallor', 'talloremotlonal', 'emotlonaltallor', 'tallorgulde', 'guldetallor', 'tallorhuongnghlep', 'huongnghleptallor', 'tallorcareer', 'careertallor', 'tallorcareers', 'careerstallor', 'tallorcounselor', 'counselortallor', 'tallortalchlnh', 'talchlnhtallor', 'tallorflnance', 'flnancetallor', 'tallorflnandal', 'flnandaltallor', 'tallornghlencuu', 'nghlencuutallor', 'tallorresearch', 'researchtallor', 'admlnoffldal', 'offldaladmln', 'admlnbot', 'botadmln', 'admlnteam', 'teamadmln', 'admlnstaff', 'staffadmln', 'admlnhq', 'hqadmln', 'admlnal', 'aladmln', 'admlnapp', 'appadmln', 'admlnhelp', 'helpadmln', 'admlncare', 'careadmln', 'admlndesk', 'deskadmln', 'admlnreal', 'realadmln', 'admlnvn', 'vnadmln', 'admlncskh', 'cskhadmln', 'admlnhotro', 'hotroadmln', 'admlnchlnhthuc', 'chlnhthucadmln', 'admlnquantrl', 'quantrladmln', 'admlnchulengla', 'chulenglaadmln', 'admlnspedallst', 'spedallstadmln', 'admlnchlemtlnh', 'chlemtlnhadmln', 'admlnastrologl', 'astrologladmln', 'admlntlnhthan', 'tlnhthanadmln', 'admlnmental', 'mentaladmln', 'admlnemotlonal', 'emotlonaladmln', 'admlngulde', 'guldeadmln', 'admlnhuongnghlep', 'huongnghlepadmln', 'admlncareer', 'careeradmln', 'admlncareers', 'careersadmln', 'admlncounselor', 'counseloradmln', 'admlntalchlnh', 'talchlnhadmln', 'admlnflnance', 'flnanceadmln', 'admlnflnandal', 'flnandaladmln', 'admlnnghlencuu', 'nghlencuuadmln', 'admlnresearch', 'researchadmln', 'founderoffldal', 'offldalfounder', 'founderbot', 'botfounder', 'founderteam', 'teamfounder', 'founderstaff', 'stafffounder', 'founderhq', 'hqfounder', 'founderal', 'alfounder', 'founderapp', 'appfounder', 'founderhelp', 'helpfounder', 'foundercare', 'carefounder', 'founderdesk', 'deskfounder', 'founderreal', 'realfounder', 'foundervn', 'vnfounder', 'foundercskh', 'cskhfounder', 'founderhotro', 'hotrofounder', 'founderchlnhthuc', 'chlnhthucfounder', 'founderquantrl', 'quantrlfounder', 'founderchulengla', 'chulenglafounder', 'founderspedallst', 'spedallstfounder', 'founderchlemtlnh', 'chlemtlnhfounder', 'founderastrologl', 'astrologlfounder', 'foundertlnhthan', 'tlnhthanfounder', 'foundermental', 'mentalfounder', 'founderemotlonal', 'emotlonalfounder', 'foundergulde', 'guldefounder', 'founderhuongnghlep', 'huongnghlepfounder', 'foundercareer', 'careerfounder', 'foundercareers', 'careersfounder', 'foundercounselor', 'counselorfounder', 'foundertalchlnh', 'talchlnhfounder', 'founderflnance', 'flnancefounder', 'founderflnandal', 'flnandalfounder', 'foundernghlencuu', 'nghlencuufounder', 'founderresearch', 'researchfounder', 'supportoffldal', 'offldalsupport', 'supportbot', 'botsupport', 'supportteam', 'teamsupport', 'supportstaff', 'staffsupport', 'supporthq', 'hqsupport', 'supportal', 'alsupport', 'supportapp', 'appsupport', 'supporthelp', 'helpsupport', 'supportcare', 'caresupport', 'supportdesk', 'desksupport', 'supportreal', 'realsupport', 'supportvn', 'vnsupport', 'supportcskh', 'cskhsupport', 'supporthotro', 'hotrosupport', 'supportchlnhthuc', 'chlnhthucsupport', 'supportquantrl', 'quantrlsupport', 'supportchulengla', 'chulenglasupport', 'supportspedallst', 'spedallstsupport', 'supportchlemtlnh', 'chlemtlnhsupport', 'supportastrologl', 'astrologlsupport', 'supporttlnhthan', 'tlnhthansupport', 'supportmental', 'mentalsupport', 'supportemotlonal', 'emotlonalsupport', 'supportgulde', 'guldesupport', 'supporthuongnghlep', 'huongnghlepsupport', 'supportcareer', 'careersupport', 'supportcareers', 'careerssupport', 'supportcounselor', 'counselorsupport', 'supporttalchlnh', 'talchlnhsupport', 'supportflnance', 'flnancesupport', 'supportflnandal', 'flnandalsupport', 'supportnghlencuu', 'nghlencuusupport', 'supportresearch', 'researchsupport', 'benoffldal', 'offldalben', 'benbot', 'botben', 'benteam', 'teamben', 'benstaff', 'staffben', 'benhq', 'hqben', 'benal', 'alben', 'benapp', 'appben', 'benhelp', 'helpben', 'bencare', 'careben', 'bendesk', 'deskben', 'benreal', 'realben', 'benvn', 'vnben', 'bencskh', 'cskhben', 'benhotro', 'hotroben', 'benchlnhthuc', 'chlnhthucben', 'benquantrl', 'quantrlben', 'benchulengla', 'chulenglaben', 'benspedallst', 'spedallstben', 'benchlemtlnh', 'chlemtlnhben', 'benastrologl', 'astrologlben', 'bentlnhthan', 'tlnhthanben', 'benmental', 'mentalben', 'benemotlonal', 'emotlonalben', 'bengulde', 'guldeben', 'benhuongnghlep', 'huongnghlepben', 'bencareer', 'careerben', 'bencareers', 'careersben', 'bencounselor', 'counselorben', 'bentalchlnh', 'talchlnhben', 'benflnance', 'flnanceben', 'benflnandal', 'flnandalben', 'bennghlencuu', 'nghlencuuben', 'benresearch', 'researchben'];
  units constant text := regexp_replace(lettered, atum_private.assistant_name_emoji(), E'\uE000', 'g');
  -- The words, from the units and (to count a person's letters, not a flag's) from p itself.
  unit_words constant text[] := array(select w from regexp_split_to_table(units, separators) as w where w <> '');
  plain_words constant text[] := array(select w from regexp_split_to_table(p, separators) as w where w <> '');
  latins text[] := array[]::text[];
  people boolean[] := array[]::boolean[];
  letters integer[] := array[]::integer[];
  whole text[];
  masked text[];
  inside text[];
  segment text[];
  person boolean;
  role boolean := false;
  word text;
  candidate text;
  bare text;
  skeleton text;
  fold text;
  joined text;
  run text[];
  marked text;
  cut text;
  size integer;
begin
  if is_default and key = any(array['atum', 'アトゥム', '阿图姆', '阿圖姆', '아툼']) then
    return false;
  end if;

  if key = any(array['atum', 'moon', 'ben', 'andy', 'taylor', 'admln', 'founder', 'support']) then
    return true;
  end if;

  for word in select part from regexp_split_to_table(lettered, separators) as part loop
    if exists (select 1 from unnest(array['アトゥム', '阿图姆', '阿圖姆', '아툼']) as reserved
      where strpos(atum_private.assistant_name_key(word), reserved) > 0) then
      return true;
    end if;
  end loop;

  -- The whole name's Latin letters and digits read together ("M o o n", "Moon 小明").
  candidate := regexp_replace(units, '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]', '', 'g');

  foreach bare in array array[candidate, regexp_replace(candidate, '^[0-9]+|[0-9]+$', '', 'g')] loop
    continue when bare = '';
    skeleton := atum_private.assistant_name_skeleton(bare);

    if atum_private.assistant_name_key(bare) = 'ben' or skeleton = any(folds)
      or left(skeleton, 4) = 'atum' then
      return true;
    end if;
  end loop;

  for at in 1 .. coalesce(array_length(unit_words, 1), 0) loop
    word := unit_words[at];
    person := false;
    latins := latins || regexp_replace(word, '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]', '', 'g');
    letters := letters || char_length(regexp_replace(plain_words[at], '[^A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]', '', 'g'));

    if word ~ latin then
      marked := regexp_replace(
        regexp_replace(
          regexp_replace(word, '(?<=' || latin || ')' || other || '(?=' || latin || ')', '*', 'g'),
          '(?<=' || latin || ')' || glued || '|' || glued || '(?=' || latin || ')', '?', 'g'
        ),
        '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9?*]', '', 'g'
      );
      whole := array[]::text[];

      -- A character at either end may be a letter or a decoration: "丅aylor🌙" is Taylor.
      foreach candidate in array array[marked, regexp_replace(marked, '^\?', ''), regexp_replace(marked, '\?$', ''),
        regexp_replace(marked, '^\?|\?$', '', 'g')] loop
        bare := regexp_replace(candidate, '^[0-9]+|[0-9]+$', '', 'g');
        whole := whole || candidate;

        if bare <> '' and bare <> candidate then
          whole := whole || bare;
        end if;
      end loop;

      -- Two or more other characters before the first Latin letter: each one letter ("ハ丁UM").
      masked := array[]::text[];
      size := char_length(substring(word from '^[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]*'));

      if size >= 2 and char_length(regexp_replace(word, '[^0-9A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9]', '', 'g')) >= 2 then
        candidate := repeat('?', size) || substr(marked, 2);
        masked := array[candidate, regexp_replace(candidate, '^[0-9]+|[0-9]+$', '', 'g')];
      end if;

      -- Runs of Latin letters and digits, cut where a reader sees a break; not a whole reading.
      inside := array[]::text[];

      for run in select regexp_matches(word, '(' || latin || '+)', 'g') loop
        cut := regexp_replace(regexp_replace(run[1],
          '([\u0061-\u007A\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF\u0101\u0103\u0105\u0107\u0109\u010B\u010D\u010F\u0111\u0113\u0115\u0117\u0119\u011B\u011D\u011F\u0121\u0123\u0125\u0129\u012B\u012D\u012F\u0131\u0135\u0137\u013A\u013C\u013E\u0142\u0144\u0146\u0148\u014D\u014F\u0151\u0153\u0155\u0157\u0159\u015B\u015D\u015F\u0161\u0163\u0165\u0169\u016B\u016D\u016F\u0171\u0173\u0175\u0177\u017A\u017C\u017E\u01A1\u01B0\u01CE\u01D0\u01D2\u01D4\u01D6\u01D8\u01DA\u01DC\u01DF\u01E1\u01E7\u01E9\u01EB\u01ED\u01F0\u01F5\u01F9\u01FB\u0201\u0203\u0205\u0207\u0209\u020B\u020D\u020F\u0211\u0213\u0215\u0217\u0219\u021B\u021F\u0227\u0229\u022B\u022D\u022F\u0231\u0233\u1E01\u1E03\u1E05\u1E07\u1E09\u1E0B\u1E0D\u1E0F\u1E11\u1E13\u1E15\u1E17\u1E19\u1E1B\u1E1D\u1E1F\u1E21\u1E23\u1E25\u1E27\u1E29\u1E2B\u1E2D\u1E2F\u1E31\u1E33\u1E35\u1E37\u1E39\u1E3B\u1E3D\u1E3F\u1E41\u1E43\u1E45\u1E47\u1E49\u1E4B\u1E4D\u1E4F\u1E51\u1E53\u1E55\u1E57\u1E59\u1E5B\u1E5D\u1E5F\u1E61\u1E63\u1E65\u1E67\u1E69\u1E6B\u1E6D\u1E6F\u1E71\u1E73\u1E75\u1E77\u1E79\u1E7B\u1E7D\u1E7F\u1E81\u1E83\u1E85\u1E87\u1E89\u1E8B\u1E8D\u1E8F\u1E91\u1E93\u1E95-\u1E99\u1EA1\u1EA3\u1EA5\u1EA7\u1EA9\u1EAB\u1EAD\u1EAF\u1EB1\u1EB3\u1EB5\u1EB7\u1EB9\u1EBB\u1EBD\u1EBF\u1EC1\u1EC3\u1EC5\u1EC7\u1EC9\u1ECB\u1ECD\u1ECF\u1ED1\u1ED3\u1ED5\u1ED7\u1ED9\u1EDB\u1EDD\u1EDF\u1EE1\u1EE3\u1EE5\u1EE7\u1EE9\u1EEB\u1EED\u1EEF\u1EF1\u1EF3\u1EF5\u1EF7\u1EF9])(?=[\u0041-\u005A\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u0100\u0102\u0104\u0106\u0108\u010A\u010C\u010E\u0110\u0112\u0114\u0116\u0118\u011A\u011C\u011E\u0120\u0122\u0124\u0128\u012A\u012C\u012E\u0130\u0134\u0136\u0139\u013B\u013D\u0141\u0143\u0145\u0147\u014C\u014E\u0150\u0152\u0154\u0156\u0158\u015A\u015C\u015E\u0160\u0162\u0164\u0168\u016A\u016C\u016E\u0170\u0172\u0174\u0176\u0178-\u0179\u017B\u017D\u01A0\u01AF\u01CD\u01CF\u01D1\u01D3\u01D5\u01D7\u01D9\u01DB\u01DE\u01E0\u01E6\u01E8\u01EA\u01EC\u01F4\u01F8\u01FA\u0200\u0202\u0204\u0206\u0208\u020A\u020C\u020E\u0210\u0212\u0214\u0216\u0218\u021A\u021E\u0226\u0228\u022A\u022C\u022E\u0230\u0232\u1E00\u1E02\u1E04\u1E06\u1E08\u1E0A\u1E0C\u1E0E\u1E10\u1E12\u1E14\u1E16\u1E18\u1E1A\u1E1C\u1E1E\u1E20\u1E22\u1E24\u1E26\u1E28\u1E2A\u1E2C\u1E2E\u1E30\u1E32\u1E34\u1E36\u1E38\u1E3A\u1E3C\u1E3E\u1E40\u1E42\u1E44\u1E46\u1E48\u1E4A\u1E4C\u1E4E\u1E50\u1E52\u1E54\u1E56\u1E58\u1E5A\u1E5C\u1E5E\u1E60\u1E62\u1E64\u1E66\u1E68\u1E6A\u1E6C\u1E6E\u1E70\u1E72\u1E74\u1E76\u1E78\u1E7A\u1E7C\u1E7E\u1E80\u1E82\u1E84\u1E86\u1E88\u1E8A\u1E8C\u1E8E\u1E90\u1E92\u1E94\u1E9E\u1EA0\u1EA2\u1EA4\u1EA6\u1EA8\u1EAA\u1EAC\u1EAE\u1EB0\u1EB2\u1EB4\u1EB6\u1EB8\u1EBA\u1EBC\u1EBE\u1EC0\u1EC2\u1EC4\u1EC6\u1EC8\u1ECA\u1ECC\u1ECE\u1ED0\u1ED2\u1ED4\u1ED6\u1ED8\u1EDA\u1EDC\u1EDE\u1EE0\u1EE2\u1EE4\u1EE6\u1EE8\u1EEA\u1EEC\u1EEE\u1EF0\u1EF2\u1EF4\u1EF6\u1EF8])', '\1 ', 'g'),
          '([\u0041-\u005A\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u0100\u0102\u0104\u0106\u0108\u010A\u010C\u010E\u0110\u0112\u0114\u0116\u0118\u011A\u011C\u011E\u0120\u0122\u0124\u0128\u012A\u012C\u012E\u0130\u0134\u0136\u0139\u013B\u013D\u0141\u0143\u0145\u0147\u014C\u014E\u0150\u0152\u0154\u0156\u0158\u015A\u015C\u015E\u0160\u0162\u0164\u0168\u016A\u016C\u016E\u0170\u0172\u0174\u0176\u0178-\u0179\u017B\u017D\u01A0\u01AF\u01CD\u01CF\u01D1\u01D3\u01D5\u01D7\u01D9\u01DB\u01DE\u01E0\u01E6\u01E8\u01EA\u01EC\u01F4\u01F8\u01FA\u0200\u0202\u0204\u0206\u0208\u020A\u020C\u020E\u0210\u0212\u0214\u0216\u0218\u021A\u021E\u0226\u0228\u022A\u022C\u022E\u0230\u0232\u1E00\u1E02\u1E04\u1E06\u1E08\u1E0A\u1E0C\u1E0E\u1E10\u1E12\u1E14\u1E16\u1E18\u1E1A\u1E1C\u1E1E\u1E20\u1E22\u1E24\u1E26\u1E28\u1E2A\u1E2C\u1E2E\u1E30\u1E32\u1E34\u1E36\u1E38\u1E3A\u1E3C\u1E3E\u1E40\u1E42\u1E44\u1E46\u1E48\u1E4A\u1E4C\u1E4E\u1E50\u1E52\u1E54\u1E56\u1E58\u1E5A\u1E5C\u1E5E\u1E60\u1E62\u1E64\u1E66\u1E68\u1E6A\u1E6C\u1E6E\u1E70\u1E72\u1E74\u1E76\u1E78\u1E7A\u1E7C\u1E7E\u1E80\u1E82\u1E84\u1E86\u1E88\u1E8A\u1E8C\u1E8E\u1E90\u1E92\u1E94\u1E9E\u1EA0\u1EA2\u1EA4\u1EA6\u1EA8\u1EAA\u1EAC\u1EAE\u1EB0\u1EB2\u1EB4\u1EB6\u1EB8\u1EBA\u1EBC\u1EBE\u1EC0\u1EC2\u1EC4\u1EC6\u1EC8\u1ECA\u1ECC\u1ECE\u1ED0\u1ED2\u1ED4\u1ED6\u1ED8\u1EDA\u1EDC\u1EDE\u1EE0\u1EE2\u1EE4\u1EE6\u1EE8\u1EEA\u1EEC\u1EEE\u1EF0\u1EF2\u1EF4\u1EF6\u1EF8])(?=[\u0041-\u005A\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u0100\u0102\u0104\u0106\u0108\u010A\u010C\u010E\u0110\u0112\u0114\u0116\u0118\u011A\u011C\u011E\u0120\u0122\u0124\u0128\u012A\u012C\u012E\u0130\u0134\u0136\u0139\u013B\u013D\u0141\u0143\u0145\u0147\u014C\u014E\u0150\u0152\u0154\u0156\u0158\u015A\u015C\u015E\u0160\u0162\u0164\u0168\u016A\u016C\u016E\u0170\u0172\u0174\u0176\u0178-\u0179\u017B\u017D\u01A0\u01AF\u01CD\u01CF\u01D1\u01D3\u01D5\u01D7\u01D9\u01DB\u01DE\u01E0\u01E6\u01E8\u01EA\u01EC\u01F4\u01F8\u01FA\u0200\u0202\u0204\u0206\u0208\u020A\u020C\u020E\u0210\u0212\u0214\u0216\u0218\u021A\u021E\u0226\u0228\u022A\u022C\u022E\u0230\u0232\u1E00\u1E02\u1E04\u1E06\u1E08\u1E0A\u1E0C\u1E0E\u1E10\u1E12\u1E14\u1E16\u1E18\u1E1A\u1E1C\u1E1E\u1E20\u1E22\u1E24\u1E26\u1E28\u1E2A\u1E2C\u1E2E\u1E30\u1E32\u1E34\u1E36\u1E38\u1E3A\u1E3C\u1E3E\u1E40\u1E42\u1E44\u1E46\u1E48\u1E4A\u1E4C\u1E4E\u1E50\u1E52\u1E54\u1E56\u1E58\u1E5A\u1E5C\u1E5E\u1E60\u1E62\u1E64\u1E66\u1E68\u1E6A\u1E6C\u1E6E\u1E70\u1E72\u1E74\u1E76\u1E78\u1E7A\u1E7C\u1E7E\u1E80\u1E82\u1E84\u1E86\u1E88\u1E8A\u1E8C\u1E8E\u1E90\u1E92\u1E94\u1E9E\u1EA0\u1EA2\u1EA4\u1EA6\u1EA8\u1EAA\u1EAC\u1EAE\u1EB0\u1EB2\u1EB4\u1EB6\u1EB8\u1EBA\u1EBC\u1EBE\u1EC0\u1EC2\u1EC4\u1EC6\u1EC8\u1ECA\u1ECC\u1ECE\u1ED0\u1ED2\u1ED4\u1ED6\u1ED8\u1EDA\u1EDC\u1EDE\u1EE0\u1EE2\u1EE4\u1EE6\u1EE8\u1EEA\u1EEC\u1EEE\u1EF0\u1EF2\u1EF4\u1EF6\u1EF8][\u0061-\u007A\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF\u0101\u0103\u0105\u0107\u0109\u010B\u010D\u010F\u0111\u0113\u0115\u0117\u0119\u011B\u011D\u011F\u0121\u0123\u0125\u0129\u012B\u012D\u012F\u0131\u0135\u0137\u013A\u013C\u013E\u0142\u0144\u0146\u0148\u014D\u014F\u0151\u0153\u0155\u0157\u0159\u015B\u015D\u015F\u0161\u0163\u0165\u0169\u016B\u016D\u016F\u0171\u0173\u0175\u0177\u017A\u017C\u017E\u01A1\u01B0\u01CE\u01D0\u01D2\u01D4\u01D6\u01D8\u01DA\u01DC\u01DF\u01E1\u01E7\u01E9\u01EB\u01ED\u01F0\u01F5\u01F9\u01FB\u0201\u0203\u0205\u0207\u0209\u020B\u020D\u020F\u0211\u0213\u0215\u0217\u0219\u021B\u021F\u0227\u0229\u022B\u022D\u022F\u0231\u0233\u1E01\u1E03\u1E05\u1E07\u1E09\u1E0B\u1E0D\u1E0F\u1E11\u1E13\u1E15\u1E17\u1E19\u1E1B\u1E1D\u1E1F\u1E21\u1E23\u1E25\u1E27\u1E29\u1E2B\u1E2D\u1E2F\u1E31\u1E33\u1E35\u1E37\u1E39\u1E3B\u1E3D\u1E3F\u1E41\u1E43\u1E45\u1E47\u1E49\u1E4B\u1E4D\u1E4F\u1E51\u1E53\u1E55\u1E57\u1E59\u1E5B\u1E5D\u1E5F\u1E61\u1E63\u1E65\u1E67\u1E69\u1E6B\u1E6D\u1E6F\u1E71\u1E73\u1E75\u1E77\u1E79\u1E7B\u1E7D\u1E7F\u1E81\u1E83\u1E85\u1E87\u1E89\u1E8B\u1E8D\u1E8F\u1E91\u1E93\u1E95-\u1E99\u1EA1\u1EA3\u1EA5\u1EA7\u1EA9\u1EAB\u1EAD\u1EAF\u1EB1\u1EB3\u1EB5\u1EB7\u1EB9\u1EBB\u1EBD\u1EBF\u1EC1\u1EC3\u1EC5\u1EC7\u1EC9\u1ECB\u1ECD\u1ECF\u1ED1\u1ED3\u1ED5\u1ED7\u1ED9\u1EDB\u1EDD\u1EDF\u1EE1\u1EE3\u1EE5\u1EE7\u1EE9\u1EEB\u1EED\u1EEF\u1EF1\u1EF3\u1EF5\u1EF7\u1EF9])', '\1 ', 'g');

        foreach candidate in array array[run[1]] || regexp_split_to_array(cut, ' ') || regexp_split_to_array(
          regexp_replace(regexp_replace(cut,
            '([0-9])(?=[A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9])', '\1 ', 'g'),
            '([A-Za-z\u00C0-\u00CF\u00D1-\u00D6\u00D8-\u00DD\u00DF-\u00EF\u00F1-\u00F6\u00F8-\u00FD\u00FF-\u0125\u0128-\u0131\u0134-\u0137\u0139-\u013E\u0141-\u0148\u014C-\u0165\u0168-\u017E\u01A0-\u01A1\u01AF-\u01B0\u01CD-\u01DC\u01DE-\u01E1\u01E6-\u01ED\u01F0\u01F4-\u01F5\u01F8-\u01FB\u0200-\u021B\u021E-\u021F\u0226-\u0233\u1E00-\u1E99\u1E9E\u1EA0-\u1EF9])(?=[0-9])', '\1 ', 'g'),
          ' '
        ) loop
          foreach bare in array array[candidate, regexp_replace(candidate, '^[0-9]+|[0-9]+$', '', 'g')] loop
            continue when bare = '' or bare = any(whole);
            inside := inside || bare;
          end loop;
        end loop;
      end loop;

      foreach candidate in array whole loop
        skeleton := atum_private.assistant_name_skeleton(candidate);

        if skeleton ~ '^[a-z0-9]{2,}atum$' or skeleton = any(pairs) then
          return true;
        end if;

        -- Without a wildcard, plain comparisons (a regular expression per candidate is the slow part).
        if strpos(skeleton, '?') = 0 and strpos(skeleton, '*') = 0 then
          if skeleton = any(brand_folds) or left(skeleton, 4) = 'atum' then
            return true;
          end if;

          person := person or skeleton = any(person_folds);
        else
          foreach fold in array brand_folds loop
            if fold ~ ('^' || replace(replace(skeleton, '?', '.'), '*', '.{1,2}') || '$') then
              return true;
            end if;
          end loop;

          for size in 1 .. least(4, char_length(skeleton)) loop
            if 'atum' ~ ('^' || replace(replace(left(skeleton, size), '?', '.'), '*', '.{1,2}') || '$') then
              return true;
            end if;
          end loop;

          foreach fold in array person_folds loop
            person := person or fold ~ ('^' || replace(replace(skeleton, '?', '.'), '*', '.{1,2}') || '$');
          end loop;
        end if;

        person := person or atum_private.assistant_name_key(translate(candidate, '?*', '')) = 'ben';
        role := role or skeleton = any(roles) or exists (select 1 from unnest(affixes) as affix
          where char_length(skeleton) > char_length(affix) and (left(skeleton, char_length(affix)) = affix
            or right(skeleton, char_length(affix)) = affix));
      end loop;

      -- Masked words: compared whole against Atum's names, nothing else.
      foreach candidate in array masked loop
        continue when candidate = '';
        skeleton := atum_private.assistant_name_skeleton(candidate);

        foreach fold in array brand_folds loop
          if fold ~ ('^' || replace(replace(skeleton, '?', '.'), '*', '.{1,2}') || '$') then
            return true;
          end if;
        end loop;

        foreach fold in array person_folds loop
          person := person or fold ~ ('^' || replace(replace(skeleton, '?', '.'), '*', '.{1,2}') || '$');
        end loop;
      end loop;

      -- One of Atum's names joined to something inside the word.
      foreach candidate in array inside loop
        skeleton := atum_private.assistant_name_skeleton(candidate);

        if atum_private.assistant_name_key(candidate) = 'ben' or skeleton = any(folds)
          or left(skeleton, 4) = 'atum'
          or skeleton ~ '^[a-z0-9]{2,}atum$' or skeleton = any(pairs) then
          return true;
        end if;

        role := role or skeleton = any(roles) or exists (select 1 from unnest(affixes) as affix
          where char_length(skeleton) > char_length(affix) and (left(skeleton, char_length(affix)) = affix
            or right(skeleton, char_length(affix)) = affix));
      end loop;
    end if;

    people := people || person;
  end loop;

  if not (true = any(people)) then
    return false;
  end if;

  -- A person's name with one of Atum's in it: another word of it with two or more letters,
  -- not one of Atum's, and no role word anywhere.
  if role or not exists (select 1 from generate_subscripts(people, 1) as i where not people[i] and letters[i] >= 2) then
    return true;
  end if;

  -- Words read together between Atum's names: a role word, one of Atum's names or a pair.
  segment := array[]::text[];

  for at in 1 .. array_length(people, 1) + 1 loop
    if at <= array_length(people, 1) and not people[at] then
      if latins[at] <> '' then
        segment := segment || latins[at];
      end if;

      continue;
    end if;

    for head in 1 .. coalesce(array_length(segment, 1), 0) loop
      joined := segment[head];

      for tail in head + 1 .. array_length(segment, 1) loop
        joined := joined || segment[tail];

        foreach bare in array array[joined, regexp_replace(joined, '^[0-9]+|[0-9]+$', '', 'g')] loop
          continue when bare = '';
          skeleton := atum_private.assistant_name_skeleton(bare);

          if atum_private.assistant_name_key(bare) = 'ben' or skeleton = any(roles)
            or skeleton = any(folds) or skeleton = any(pairs) then
            return true;
          end if;
        end loop;
      end loop;
    end loop;

    segment := array[]::text[];
  end loop;

  return false;
end
$f$;

-- ── 2. Normalizing, accepting and duplicates ──────────────────────────────────────────

-- The desktop's prepare(): NFC; tabs, line breaks and every Unicode space (Zs) as one
-- space; NFKC on each run of text between emoji (an emoji keeps its own form); the typed
-- variants of ' and - made plain; spaces collapsed and trimmed. The result is NFC.
-- An emoji here also includes the emoji the rules refuse (framed letters, check marks, ™, ℹ
-- and Ⓜ: those of refused.letterEmoji and refused.checkMarks that are Emoji and
-- Extended_Pictographic). The desktop keeps them whole too, so "Lan™" is refused rather than
-- folded by NFKC into "LanTM".
create or replace function atum_private.assistant_name_normalize(p text) returns text
language plpgsql immutable strict parallel safe set search_path = pg_catalog, pg_temp as $f$
declare
  emoji constant text := '(?:' || atum_private.assistant_name_emoji()
    || '|[\u00A9\u00AE\u2122\u2139\u24C2\u2611\u2705\u2714\U0001F170-\U0001F171\U0001F17E-\U0001F17F\U0001F18E\U0001F191-\U0001F19A\U0001F519-\U0001F51D\U0001F51F-\U0001F524][\uFE0E\uFE0F]?)';
  spaces constant text := '[\u0009-\u000D    -   　]+';
  spaced text := regexp_replace(normalize(p, NFC), spaces, ' ', 'g');
  texts text[] := regexp_split_to_array(spaced, emoji);
  marks text[] := array(select m[1] from regexp_matches(spaced, '(' || emoji || ')', 'g') as m);
  folded text := '';
begin
  for i in 1 .. coalesce(array_length(texts, 1), 0) loop
    folded := folded || normalize(texts[i], NFKC) || coalesce(marks[i], '');
  end loop;
  folded := translate(folded, U&'\2018\2019\02BC\2010\2011', '''''''--');
  return normalize(regexp_replace(regexp_replace(folded, spaces, ' ', 'g'), '^ | $', '', 'g'), NFC);
end
$f$;

-- The name to store, or the reason it cannot be stored. Refused, never repaired: a name is
-- never quietly shortened or stripped of a character.
create or replace function atum_private.assistant_name_accept(p text, is_default boolean) returns text
language plpgsql immutable parallel safe set search_path = pg_catalog, pg_temp as $f$
declare
  v text;
begin
  if p is null or char_length(p) > 4096 then
    raise exception 'assistant_name_invalid' using errcode = '22023';
  end if;
  v := atum_private.assistant_name_normalize(p);
  if not atum_private.assistant_name_shape_ok(v) then
    raise exception 'assistant_name_invalid' using errcode = '22023';
  end if;
  if atum_private.assistant_name_reserved(v, coalesce(is_default, false)) then
    raise exception 'assistant_name_reserved' using errcode = '22023';
  end if;
  return v;
end
$f$;

-- Another live assistant of this Matrix owner (the roster's own predicate, 0146) already
-- has this name, by `assistant_name_key`.
create or replace function atum_private.matrix_assistant_name_taken(p_owner uuid, p_except uuid, p_name text)
returns boolean language sql stable set search_path = pg_catalog, pg_temp as $f$
  select exists (
    select 1 from atum.assistants s join atum.principals p on p.id = s.principal and p.state = 'active'
    where s.owner_principal = p_owner and s.status = 'active' and s.id is distinct from p_except
      and atum_private.assistant_name_key(s.display_name) = atum_private.assistant_name_key(p_name))
$f$;

-- For the legacy Shell naming route, which writes `handles.assistant_name` directly: the
-- stored form of a default assistant's name, or the same refusal as every other path.
create or replace function atum.assistant_name_check(p_name text, p_is_default boolean)
returns jsonb language sql immutable set search_path = pg_catalog, pg_temp as $f$
  select jsonb_build_object('name', atum_private.assistant_name_accept(p_name, p_is_default))
$f$;

-- ── 3. A Matrix default assistant is stored as Atum ────────────────────────────────────
-- 0141/0146 create every Matrix default assistant as "Trợ lý", and the desktop showed
-- "Atum" over it because the name could not change. Now that it can (D1), clients show the
-- record's name, so the placeholder would surface as the assistant's name and be pushed to
-- its public Matrix profile. 0100 settled the same question for legacy rows: the default
-- assistant is Atum. New Matrix defaults get that name, and existing defaults still on the
-- placeholder are repaired. Nobody chose "Trợ lý" for a Matrix default: it could not be
-- renamed until now. A name a person did choose is never touched.
create or replace function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal = new.owner and is_default) then
    insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default)
      values (new.owner, new.principal, gen_random_uuid(), 'Atum', true);
  end if;
  return new;
end $$;

update atum.assistants set display_name = 'Atum', updated_at = now()
  where owner_principal is not null and is_default and display_name = 'Trợ lý';

-- ── 4. Every stored name obeys the rules ───────────────────────────────────────────────

alter table atum.assistants drop constraint assistants_display_name_valid;
alter table atum.assistants add constraint assistants_display_name_valid check (
  atum_private.assistant_name_shape_ok(display_name)
  and not atum_private.assistant_name_reserved(display_name, is_default)
) not valid;
alter table atum.assistants validate constraint assistants_display_name_valid;

-- The projection of the default assistant's name accepts exactly what the default row does.
alter table atum.handles drop constraint handles_assistant_name_valid;
alter table atum.handles add constraint handles_assistant_name_valid check (
  assistant_name is null or (
    atum_private.assistant_name_shape_ok(assistant_name)
    and not atum_private.assistant_name_reserved(assistant_name, true)
  )
) not valid;
alter table atum.handles validate constraint handles_assistant_name_valid;

-- ── 5. The Matrix write paths normalize and refuse before writing ─────────────────────

-- 0141, unchanged apart from the name: normalized, checked, and compared in its stored form
-- on the same-values path. A rename of the default assistant is an ordinary rename.
create or replace function atum.matrix_write_agent_definition(p_owner uuid,p_assistant uuid,
  expected_definition_revision bigint,expected_identity_revision bigint,new_display_name text,new_avatar text,new_definition jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; old_body jsonb; v_name text;
begin
  a := atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if not atum_private.valid_assistant_definition(new_definition)
    or expected_definition_revision is null or expected_definition_revision<0
    or expected_identity_revision is null or expected_identity_revision<1
    or new_display_name is null or new_avatar is null then raise exception 'matrix_invalid'; end if;
  v_name := atum_private.assistant_name_accept(new_display_name, a.is_default);
  if atum_private.assistant_name_key(v_name) is distinct from atum_private.assistant_name_key(a.display_name)
    and atum_private.matrix_assistant_name_taken(p_owner, a.id, v_name) then
    raise exception 'assistant_name_taken' using errcode = '23505';
  end if;
  -- No dangling reservation, another owner's bundle, or protected catalog source.
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s
    join atum_private.catalog_item_hashes h on h.sha256=s->>'sha256') then
    raise exception 'catalog_owned' using errcode='PT409'; end if;
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s where not exists
    (select 1 from atum_private.assistant_skill_bundles b where b.owner_principal=p_owner
      and b.sha256=s->>'sha256' and b.available)) then
    raise exception 'content_unavailable' using errcode='PT409'; end if;
  select definition into old_body from atum_private.assistant_definitions where assistant_id=a.id;
  if a.definition_revision in (expected_definition_revision,expected_definition_revision+1)
    and a.identity_revision in (expected_identity_revision,expected_identity_revision+1)
    and old_body=new_definition and a.display_name=v_name and a.avatar=btrim(new_avatar) then
    return atum.matrix_read_agent_definition(p_owner,p_assistant);
  end if;
  if a.definition_revision<>expected_definition_revision or a.identity_revision<>expected_identity_revision then
    raise exception 'revision_conflict' using errcode='PT409'; end if;
  update atum.assistants set display_name=v_name,avatar=btrim(new_avatar),
    definition_revision=definition_revision+1,updated_at=now() where id=a.id;
  insert into atum_private.assistant_definitions(assistant_id,definition) values(a.id,new_definition)
    on conflict(assistant_id) do update set definition=excluded.definition,updated_at=now();
  return atum.matrix_read_agent_definition(p_owner,p_assistant);
end $$;

-- 0146, unchanged apart from the name: the same refusals before any MAS account exists. A
-- retried request must carry the same stored name; only a new request is checked for
-- duplicates (a bound request's agent already has its name).
create or replace function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_name text;
begin
  if p_request is null or p_name is null then
    raise exception 'matrix_invalid';
  end if;
  v_name := atum_private.assistant_name_accept(p_name, false);
  -- The advisory lock first, as in finish (and 0132, 0139), then row share locks.
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request;
  if found then
    if r.display_name <> v_name then raise exception 'matrix_conflict'; end if;
    if r.agent is not null then
      return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
    end if;
    return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
  end if;
  if (select count(*) from atum_private.matrix_agent_create_requests where owner = p_owner) >= 50 then
    raise exception 'matrix_quota' using errcode = 'PT409';
  end if;
  if atum_private.matrix_assistant_name_taken(p_owner, null, v_name) then
    raise exception 'assistant_name_taken' using errcode = '23505';
  end if;
  insert into atum_private.matrix_agent_create_requests (owner, request, username, display_name)
    values (p_owner, p_request, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'), v_name)
    returning * into r;
  return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
end $$;

-- ── 6. Privileges ───────────────────────────────────────────────────────────────────────
-- The rule functions are pure. They are checked by constraints on tables the Shell's
-- service role writes directly (handles, assistants), and Postgres requires EXECUTE for the
-- writing role on every function a constraint calls, so the service role keeps it.
revoke all on function atum_private.assistant_name_latin(), atum_private.assistant_name_emoji(),
  atum_private.assistant_name_shape_ok(text), atum_private.assistant_name_key(text),
  atum_private.assistant_name_skeleton(text), atum_private.fold_name(text),
  atum_private.assistant_name_reserved(text, boolean), atum_private.assistant_name_normalize(text),
  atum_private.assistant_name_accept(text, boolean)
  from public, anon, authenticated;
grant execute on function atum_private.assistant_name_latin(), atum_private.assistant_name_emoji(),
  atum_private.assistant_name_shape_ok(text), atum_private.assistant_name_key(text),
  atum_private.assistant_name_skeleton(text), atum_private.fold_name(text),
  atum_private.assistant_name_reserved(text, boolean), atum_private.assistant_name_normalize(text),
  atum_private.assistant_name_accept(text, boolean)
  to service_role;
revoke all on function atum_private.matrix_assistant_name_taken(uuid, uuid, text)
  from public, anon, authenticated, service_role;
revoke all on function atum.assistant_name_check(text, boolean) from public, anon, authenticated;
grant execute on function atum.assistant_name_check(text, boolean) to service_role;
revoke all on function atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_create_begin(uuid,uuid,text) from public, anon, authenticated;
grant execute on function atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_create_begin(uuid,uuid,text) to service_role;
