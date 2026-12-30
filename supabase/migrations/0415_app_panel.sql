-- 0415: negotiated, immutable, version-bound app panel declaration.
create table atum.app_panels (
  app_id uuid not null,
  app_version_id uuid primary key,
  panel jsonb not null,
  created_at timestamptz not null default now(),
  foreign key (app_version_id, app_id) references atum.app_versions(id, app_id) on delete restrict
);
alter table atum.app_panels enable row level security;
revoke all on atum.app_panels from public, anon, authenticated, service_role;

create function atum.register_app_panel(p_app uuid, p_version uuid, p_panel jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare
  v atum.app_versions%rowtype;
  page jsonb;
  ids text[] := '{}';
  existing jsonb;
  locale text;
begin
  -- Serialize with activation and with competing registrations.
  perform 1 from atum.apps where id=p_app for update;
  select * into v from atum.app_versions where id=p_version and app_id=p_app for update;
  if not found or v.status <> 'approved' or v.conformance_status <> 'passed' then
    raise exception 'app_panel_version_unavailable' using errcode='22023';
  end if;
  if p_panel is null or jsonb_typeof(p_panel) <> 'object'
    or p_panel->>'profile' is distinct from 'atum.app-panel/1'
    or exists(select 1 from jsonb_object_keys(p_panel) k where k not in ('profile','default_page','pages'))
    or jsonb_typeof(p_panel->'pages') is distinct from 'array' then
    raise exception 'app_panel_invalid' using errcode='22023';
  end if;
  if jsonb_array_length(p_panel->'pages') not between 1 and 12 then
    raise exception 'app_panel_invalid' using errcode='22023';
  end if;
  for page in select value from jsonb_array_elements(p_panel->'pages') loop
    if jsonb_typeof(page) <> 'object' then raise exception 'app_panel_invalid' using errcode='22023'; end if;
    if exists(select 1 from jsonb_object_keys(page) k where k not in ('route_id','glyph','tag'))
      or jsonb_typeof(page->'route_id') is distinct from 'string'
      or page->>'route_id' !~ '^[a-z][a-z0-9_-]{0,63}$'
      or page->>'route_id' = any(ids)
      or jsonb_typeof(page->'glyph') is distinct from 'string'
      or not (page->>'glyph' = any(array['app-window','archive','arrow-bend-up-left','arrow-circle-down','arrow-clockwise','arrow-counter-clockwise','arrow-down','arrow-left','arrow-right','arrow-square-out','arrow-square-right','arrow-u-up-left','arrow-up','arrow-up-right','arrows-clockwise','arrows-in','arrows-in-line-vertical','arrows-in-simple','arrows-left-right','arrows-out','arrows-out-simple','article','asterisk','at','barbell','bell','bell-slash','binoculars','book','book-open','book-open-text','bookmark-simple','books','bowl-food','box-arrow-up','brackets-curly','brain','briefcase','broadcast','broom','bug','buildings','calendar-blank','calendar-check','camera','cards','caret-down','caret-left','caret-right','caret-up','caret-up-down','chalkboard-teacher','chart-bar','chart-line','chart-line-up','chat-circle','chat-circle-dots','chat-text','chats-circle','check','check-circle','circle','clipboard','clock','clock-counter-clockwise','cloud','cloud-arrow-down','cloud-check','cloud-slash','code','code-block','coins','columns','command','compass','cooking-pot','copy','cpu','credit-card','cube','database','desktop','device-mobile','diamond','dot-outline','dots-six-vertical','dots-three','dots-three-vertical','download-simple','egg','envelope-simple','envelope-simple-open','eye','eye-slash','file','file-audio','file-code','file-csv','file-dashed','file-doc','file-pdf','file-ppt','file-text','file-xls','file-zip','files','film-slate','film-strip','fire','flag','flask','floppy-disk','folder-open','folder-simple','folder-simple-plus','folder-simple-user','folders','game-controller','gear','gear-six','gift','git-branch','git-diff','git-fork','git-pull-request','globe','globe-simple','google-logo','graduation-cap','graph','grid-four','hard-drives','hash','headphones','heart','heartbeat','house','image','info','intersect','key','keyboard','layout','leaf','lightbulb','lightning','link','list','list-checks','list-numbers','lock-simple','magnifying-glass','magnifying-glass-minus','magnifying-glass-plus','map-pin','map-trifold','markdown-logo','megaphone','microphone','microphone-slash','minus','minus-square','money','monitor','moon','note-pencil','notebook','package','paint-brush','palette','paper-plane-right','paperclip','pause','paw-print','pen-nib','pencil-simple','pencil-simple-line','person-simple-run','play','plug','plus','plus-square','presentation','prohibit','pulse','push-pin','push-pin-slash','puzzle-piece','question','quotes','receipt','robot','rocket','rows','seal-check','share-network','shield','shield-check','shopping-bag','shopping-cart','sidebar-simple','sign-in','sign-out','sliders-horizontal','smiley','sparkle','speaker-simple-high','speaker-simple-low','speaker-simple-slash','square','squares-four','stack','star','steering-wheel','stop','storefront','sun','table','tag','target','terminal','terminal-window','text-aa','text-b','text-h','text-italic','text-strikethrough','thumbs-down','thumbs-up','ticket','trash','tray','tray-arrow-down','tree-structure','trend-up','upload-simple','user','user-circle','user-sound','users','warning','warning-circle','wave-sine','wifi-slash','wrench','x','x-circle','yin-yang'])) then
      raise exception 'app_panel_invalid' using errcode='22023';
    end if;
    ids := array_append(ids,page->>'route_id');
    if page ? 'tag' then
      if jsonb_typeof(page->'tag') <> 'object' then raise exception 'app_panel_invalid' using errcode='22023'; end if;
      if not (page->'tag' ?& array['vi','en'])
        or exists(select 1 from jsonb_object_keys(page->'tag') k where k not in ('vi','en')) then
        raise exception 'app_panel_invalid' using errcode='22023';
      end if;
      foreach locale in array array['vi','en'] loop
        if jsonb_typeof(page->'tag'->locale) is distinct from 'string'
          or char_length(page->'tag'->>locale) not between 1 and 10
          or page->'tag'->>locale ~ '[©®‼⁉⃣™ℹ↔-↙↩-↪⌚-⌛⌨⏏⏩-⏳⏸-⏺Ⓜ▪-▫▶◀◻-◾☀-☄☎☑☔-☕☘☝☠☢-☣☦☪☮-☯☸-☺♀♂♈-♓♟-♠♣♥-♦♨♻♾-♿⚒-⚗⚙⚛-⚜⚠-⚡⚧⚪-⚫⚰-⚱⚽-⚾⛄-⛅⛈⛎-⛏⛑⛓-⛔⛩-⛪⛰-⛵⛷-⛺⛽✂✅✈-✍✏✒✔✖✝✡✨✳-✴❄❇❌❎❓-❕❗❣-❤➕-➗➡➰➿⤴-⤵⬅-⬇⬛-⬜⭐⭕〰〽㊗㊙🀄🀬-🀯🂔-🂟🂯-🂰🃀🃏-🃐🃶-🃿🅰-🅱🅾-🅿🆎🆑-🆚🆮-🇿🈁-🈏🈚🈯🈲-🈺🈼-🈿🉉-🉟🉦-🌡🌤-🎓🎖-🎗🎙-🎛🎞-🏰🏳-🏵🏷-🏺🐀-📽📿-🔽🕉-🕎🕐-🕧🕯-🕰🕳-🕺🖇🖊-🖍🖐🖕-🖖🖤-🖥🖨🖱-🖲🖼🗂-🗄🗑-🗓🗜-🗞🗡🗣🗨🗯🗳🗺-🙏🚀-🛅🛋-🛒🛕-🛥🛩🛫-🛰🛳-🛿🟚-🟿🠌-🠏🡈-🡏🡚-🡟🢈-🢏🢮-🢯🢼-🢿🣂-🣏🣙-🣿🤌-🤺🤼-🥅🥇-🧿🩘-🩟🩮-🫿🰀-🿽]' then
          raise exception 'app_panel_invalid' using errcode='22023';
        end if;
      end loop;
    end if;
  end loop;
  if p_panel ? 'default_page' and (jsonb_typeof(p_panel->'default_page') <> 'string'
    or not (p_panel->>'default_page' = any(ids))
    or exists(select 1 from atum_private.app_bots where app_id=p_app and open_route=p_panel->>'default_page')) then
    raise exception 'app_panel_invalid' using errcode='22023';
  end if;
  select panel into existing from atum.app_panels where app_version_id=p_version;
  if found then
    if existing = p_panel then return p_version; end if;
    raise exception 'app_panel_immutable' using errcode='22023';
  end if;
  if v.first_activated_at is not null then
    raise exception 'app_panel_version_already_activated' using errcode='22023';
  end if;
  insert into atum.app_panels(app_id,app_version_id,panel) values(p_app,p_version,p_panel);
  return p_version;
end $$;
create function atum.app_panel_declaration(target_app_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('app_version_id',v.id,'panel',p.panel)
  from atum.apps a join atum.app_versions v on v.id=a.active_version_id and v.app_id=a.id
  join atum.app_panels p on p.app_id=a.id and p.app_version_id=v.id
  where a.id=target_app_id and a.status='active' and v.status='approved' and v.conformance_status='passed'
$$;
revoke all on function atum.register_app_panel(uuid,uuid,jsonb) from public,anon,authenticated;
revoke all on function atum.app_panel_declaration(uuid) from public,anon,authenticated;
grant execute on function atum.register_app_panel(uuid,uuid,jsonb) to service_role;
grant execute on function atum.app_panel_declaration(uuid) to service_role;
