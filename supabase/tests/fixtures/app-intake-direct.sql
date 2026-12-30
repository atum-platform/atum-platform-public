-- Synthetic registration and link helpers for disposable intake tests.
insert into atum.principals(id, kind, state) values
  ('59800000-0000-4000-8000-000000000001', 'human', 'active'),
  ('59800000-0000-4000-8000-000000000002', 'human', 'active'),
  ('59800000-0000-4000-8000-000000000003', 'app', 'active'),
  ('59800000-0000-4000-8000-000000000004', 'app', 'active');
insert into atum.principal_identities(issuer, subject, principal)
  select 'https://mas.example.test', id::text, id from atum.principals
  where id::text like '59800000-%' and kind = 'human';

create temp table intake_apps (slug text, app uuid, version uuid, bot uuid, credential uuid, digit text);
insert into intake_apps values
  ('intake-moon-test', '59800000-0000-4000-8000-000000000010', '59800000-0000-4000-8000-000000000011',
   '59800000-0000-4000-8000-000000000003', '59800000-0000-4000-8000-000000000012', 'a'),
  ('intake-alt-test', '59800000-0000-4000-8000-000000000020', '59800000-0000-4000-8000-000000000021',
   '59800000-0000-4000-8000-000000000004', '59800000-0000-4000-8000-000000000022', 'b');
grant select on intake_apps to service_role;
insert into atum.apps(id, slug, display_name, verification_tier)
  select app, slug, slug, 'verified' from intake_apps;
insert into atum.app_versions(
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version, manifest_digest, config_digest,
  status, conformance_status, conformance_evidence_digest)
  select version, app, '1.0', 'remote', 'https://' || slug || '.example', 2, repeat(digit, 64),
    repeat('c', 64), 'approved', 'passed', repeat('d', 64) from intake_apps;
update atum.apps a set status = 'active', active_version_id = f.version, launch_policy = 'linked_only',
  connection_required = true from intake_apps f where a.id = f.app;
insert into atum.app_claim_return_uris(app_id, app_version_id, return_uri)
  select app, version, 'https://' || slug || '.example/linked' from intake_apps;
insert into atum.app_service_credentials(id, app_id, direction, secret_hash, scopes)
  select credential, app, 'app_to_platform', repeat(digit, 63) || '1', array['launch.redeem'] from intake_apps;
insert into atum.app_service_credentials(id, app_id, direction, secret_hash, scopes)
  values ('59800000-0000-4000-8000-000000000013','59800000-0000-4000-8000-000000000010',
    'app_to_platform',repeat('a',63) || '3',array['messages.write']);

insert into atum_private.app_bots(app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
  avatar_path, avatar_sha256, direct_profile, group_profile, groups_enabled, guest_enabled,
  disclosure_version, open_route, purchase_route, state, lease_holder, lease_expires_at)
  select app, slug, bot, 'https://mas.example.test', slug, '@' || slug || ':atumplatform.com', replace(slug, '-', '_') || '_bot', slug,
    '/specialists/moon.png', repeat('a', 64), 'atum.turn-memory/1', 'atum.turn-room/1', false, false,
    1, 'chat', 'chat', 'active', gen_random_uuid(), clock_timestamp() + interval '10 minutes' from intake_apps;
insert into atum_private.app_bot_devices(app_id, generation, device_id, ed25519, curve25519, published_at)
  select app, 1, 'ATUM_APP_BOT_' || upper(replace(slug, '-', '_')) || '_1',
    repeat('A', 43), repeat('B', 43), clock_timestamp() from intake_apps;

create function pg_temp.register_link(f intake_apps, ticket_digit text) returns uuid language plpgsql as $$
declare
  owner_id uuid := '59800000-0000-4000-8000-000000000001';
  initiation uuid;
  claim_id uuid;
begin
  perform atum.configure_app_launch_eligibility(f.app, true, 'synthetic intake fixture', false);
  initiation := (atum.matrix_issue_app_link_initiation_v2(owner_id, f.app, 'desktop',
    repeat(ticket_digit, 63) || '1', repeat(ticket_digit, 63) || '2',
    'http://127.0.0.1:54321/atum/app-link/' || repeat('P', 43), 120, 1800)->>'initiation_id')::uuid;
  perform atum.bind_app_link_initiation_v2(repeat(ticket_digit, 63) || '1', repeat(ticket_digit, 63) || '2');
  claim_id := (atum.create_bound_app_claim(f.app, f.version, repeat('M', 43), f.slug || '-claim-' || ticket_digit,
    600, 'https://' || f.slug || '.example/linked', repeat(ticket_digit, 63) || '3', repeat(ticket_digit, 63) || '4',
    repeat(ticket_digit, 63) || '2')->>'claim_id')::uuid;
  perform atum.matrix_attach_app_claim(repeat(ticket_digit, 63) || '3', repeat(ticket_digit, 63) || '5');
  perform atum.matrix_confirm_app_link(owner_id, f.app, initiation, repeat(ticket_digit, 63) || '5');
  return claim_id;
end;
$$;

create function pg_temp.setup(provider text) returns jsonb language sql as $$
  select atum.app_bot_intake_setup('59800000-0000-4000-8000-000000000001',
    f.app, f.version, repeat(f.digit,64)) from intake_apps f where f.slug = provider;
$$;
create function pg_temp.issue(provider text, locale text default 'vi') returns jsonb language sql as $$
  select atum.app_bot_intake_issue('59800000-0000-4000-8000-000000000001',
    f.app, f.version, repeat(f.digit,64), 'https://' || f.slug || '.example',
    (pg_temp.setup(provider)->>'initiation_id')::uuid, locale) from intake_apps f where f.slug = provider;
$$;
create function pg_temp.provider(provider text, authority jsonb, attest boolean default false, credential_override uuid default null)
returns jsonb language sql as $$
  select atum.app_bot_intake_provider(f.app, coalesce(credential_override, f.credential),
    f.version, repeat(f.digit, 64), 'https://' || f.slug || '.example',
    encode(extensions.digest(authority->>'token','sha256'),'hex'), attest)
  from intake_apps f where f.slug = provider;
$$;
create function pg_temp.redeem(provider text, attestation jsonb, owner_id uuid default '59800000-0000-4000-8000-000000000001')
returns jsonb language sql as $$
  select atum.app_bot_intake_redeem(owner_id, f.app, f.version, repeat(f.digit, 64), 'https://' || f.slug || '.example',
    (attestation#>>'{binding,initiation_id}')::uuid, (attestation#>>'{binding,link_epoch}')::integer,
    (attestation#>>'{binding,session_id}')::uuid, encode(extensions.digest(attestation->>'receipt','sha256'),'hex'))
  from intake_apps f where f.slug = provider;
$$;
