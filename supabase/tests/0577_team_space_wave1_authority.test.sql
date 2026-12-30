begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'no error';
exception when others then
  return sqlstate||'/'||sqlerrm;
end $$;

select atum.matrix_resolve_principal('https://w1-authority.test','owner')->>'principal' as owner,
  atum.matrix_resolve_principal('https://w1-authority.test','admin')->>'principal' as admin,
  atum.matrix_resolve_principal('https://w1-authority.test','creator')->>'principal' as creator,
  atum.matrix_resolve_principal('https://w1-authority.test','phone')->>'principal' as phone,
  atum.matrix_resolve_principal('https://w1-authority.test','outsider')->>'principal' as outsider
\gset
insert into atum_private.company_creation_allowlist(principal,note)
values (:'owner','wave 1'),(:'outsider','wave 1');
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('wone_admin','assigned',:'admin',1,1),
  ('wone_creator','assigned',:'creator',1,1),
  ('wone_phone','assigned',:'phone',1,1);

select atum.company_workspace_command_v11(:'owner','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Wave One'))#>>'{company,id}' as company,
  atum.company_workspace_command_v11(:'outsider','create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Tenant'))#>>'{company,id}' as other
\gset

create function pg_temp.invite(p_inviter uuid,p_company uuid,p_handle text,p_role text) returns uuid
language sql as $$
  select (atum.company_admin_command(p_inviter,'invitation-create',p_company,null,
    jsonb_build_object('requestId',gen_random_uuid(),'memberHandle',p_handle,'role',p_role))#>>'{invitation,id}')::uuid
$$;
select pg_temp.invite(:'owner',:'company','wone_admin','admin') as admin_inv,
  pg_temp.invite(:'owner',:'company','wone_creator','member') as creator_inv,
  pg_temp.invite(:'owner',:'company','wone_phone','member') as phone_inv,
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept') as accept_body
\gset
select atum.company_admin_command(:'admin','invitation-accept',:'company',:'admin_inv',:'accept_body');
select atum.company_admin_command(:'creator','invitation-accept',:'company',:'creator_inv',
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select gen_random_uuid() as phone_accept_id \gset
select atum.company_admin_command(:'phone','invitation-accept',:'company',:'phone_inv',
  jsonb_build_object('requestId',:'phone_accept_id','action','accept'));
select is(atum.company_admin_command(:'phone','invitation-accept',:'company',:'phone_inv',
  jsonb_build_object('requestId',:'phone_accept_id','action','accept'))->>'replayed','true',
  'same request ID can retry company invitation acceptance');
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',:'phone','invitation-accept',
  :'company',:'phone_inv',jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))),
  'PT409/invitation_terminal','a second acceptance ID does not admit twice');

-- Enroll more humans through the same company invitation authority.
with people as (
  select i,atum.matrix_resolve_principal('https://w1-authority.test','extra'||i)->>'principal' as principal
  from generate_series(1,5) i
)
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  select 'wone_extra'||i,'assigned',principal::uuid,1,1 from people;
select atum.company_admin_command(a.principal,'invitation-accept',:'company',
  pg_temp.invite(:'owner',:'company',a.handle,'member'),jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))
  from atum_private.aliases a where a.handle like 'wone_extra%';

select atum_private.company_member_ref(:'company',:'creator') as creator_ref,
  atum_private.company_member_ref(:'company',:'phone') as phone_ref,
  atum_private.company_member_ref(:'company',:'admin') as admin_ref
\gset
select atum.company_admin_command(:'owner','role-change',:'company',null,jsonb_build_object(
  'requestId',gen_random_uuid(),'memberRef',atum_private.company_member_ref(:'company',a.principal),
  'role','admin','expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=:'company')))
  from atum_private.aliases a where a.handle='wone_extra1';
select is((select count(*) from atum_private.company_memberships m
  join atum_private.company_workspaces w on w.principal=m.company
  where m.company=:'company' and m.state='active' and m.role='admin' and m.member<>w.owner),
  2::bigint,'a company supports multiple admins in addition to the owner');
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,null,%L)',:'admin','transfer-owner',
  :'company',jsonb_build_object('requestId',gen_random_uuid(),'targetMemberRef',:'creator_ref',
    'expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=:'company')))),
  'P0001/matrix_denied','an admin cannot transfer ownership');
update ledger.settings set checkout_open=true where singleton;
select jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'packId','protons-100k') as checkout_request \gset
-- The existing order has the same purchaser/payee fields as a pre-0577 admin
-- order. Transferring ownership makes its purchaser a non-owner admin.
select atum.company_proton_topup_create(:'owner',:'company',:'checkout_request','https://checkout.w1.test') as legacy_checkout \gset
select :'legacy_checkout'::jsonb#>>'{order,orderId}' as checkout_id,
  :'legacy_checkout'::jsonb#>>'{adapter,orderCode}' as checkout_code,
  (select principal from atum_private.aliases where handle='wone_extra1') as second_admin \gset
select atum.company_proton_topup_claim_creation(:'checkout_id');
select atum.company_proton_topup_record_payment(:'checkout_code','company_w1_checkout',95000,
  'pending','https://pay.payos.vn/web/company_w1_checkout');
select atum.company_admin_command(:'owner','transfer-owner',:'company',null,jsonb_build_object(
  'requestId',gen_random_uuid(),'targetMemberRef',:'admin_ref','expectedAuthorityGeneration',
  (select generation from atum_private.company_workspaces where principal=:'company')));
select is((select owner::text from atum_private.company_workspaces where principal=:'company'),:'admin',
  'explicit transfer moves the single owner');
select is(atum_private.company_role_v13(:'owner',:'company'),'admin','former owner remains an admin');
select is(pg_temp.err(format('select atum.company_proton_topup_create(%L,%L,%L,%L)',:'owner',:'company',
  jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'packId','protons-100k'),'https://checkout.w1.test')),
  'P0001/matrix_denied','former owner cannot create another checkout');
select ok(atum.company_proton_topup_owner_authorize(:'admin',:'company'),
  'new owner becomes the sole checkout purchaser');
select is(atum.company_wallet_v2(:'owner',:'company')->'canTopUp','false'::jsonb,
  'an admin with a pending checkout still cannot top up');
select is(atum.company_proton_topup_order(:'owner',:'company',:'checkout_id')#>>'{adapter,state}',
  'pending','the admin purchaser can poll their own pending checkout');
select is(pg_temp.err(format('select atum.company_proton_topup_order(%L,%L,%L)',:'second_admin',:'company',:'checkout_id')),
  'P0001/matrix_denied','another admin cannot poll the pending checkout');
select atum.company_proton_topup_record_payment(:'checkout_code','company_w1_checkout',95000,
  'expired','https://pay.payos.vn/web/company_w1_checkout');
select is(pg_temp.err(format('select atum.company_proton_topup_order(%L,%L,%L)',:'owner',:'company',:'checkout_id')),
  'P0001/matrix_denied','the admin purchaser loses order read access after settlement');
select is(atum.company_proton_topup_order(:'admin',:'company',:'checkout_id')#>>'{adapter,state}',
  'expired','the current owner can still read the settled checkout');

select atum.company_channel_command_v14(:'creator',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','create','displayName','Sprint','visibility','public'))->>'channelId' as channel
\gset
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,null)',:'outsider','browse',:'company')),
  'P0001/matrix_denied','the other tenant never sees company channel discovery');
select ok(atum.company_channel_read_v14(:'phone','browse',:'company',null)::text like '%'||:'channel'||'%',
  'company member discovers a public channel');
select atum.company_channel_command_v14(:'admin',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','join',
    'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')));
select jsonb_build_object('requestId',gen_random_uuid(),'operation','join',
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')) as join_body
\gset
select atum.company_channel_command_v14(:'phone',:'company',:'channel',:'join_body') as phone_join \gset
select is(atum.company_channel_command_v14(:'phone',:'company',:'channel',:'join_body')->>'replayed','true',
  'the same active incarnation can retry public join');

-- Fixture simulates witnessed external Drive and Matrix provisioning. Reserve,
-- ingress settlement, publish, preview and read grants use the actual functions.
update atum_private.company_channels set state='active' where id=:'channel';
insert into atum_private.company_drive_spaces(company,state,desired_generation,reconciled_generation,space_id,
  root_resource,quota_bytes,reconciled_members)
values (:'company','active',1,1,'w1-space', '{"storage":"opencloud","space":"w1-space","opaque":"root"}',
  1048576,array[:'creator'::uuid,:'phone'::uuid]);
select atum.company_drive_file_reserve_v12(:'creator',jsonb_build_object(
  'requestId',gen_random_uuid(),'companyId',:'company',
  'audience',jsonb_build_object('kind','channel','channel_id',:'channel','visibility','public'),
  'viewerAdmissionEpoch',(select admission_epoch from atum_private.company_memberships where company=:'company' and member=:'creator'),
  'audienceGeneration',(select generation from atum_private.company_channels where id=:'channel'),
  'name','preview.txt','contentType','text/plain','size',12,'sha256',repeat('d',64))) as reservation
\gset
select :'reservation'::jsonb#>>'{file,file_id}' as file_id,
  jsonb_build_object('file',:'reservation'::jsonb->'file',
    'audienceGeneration',(:'reservation'::jsonb->>'audienceGeneration')::bigint,
    'viewerAdmissionEpoch',(select admission_epoch from atum_private.company_memberships where company=:'company' and member=:'creator'),
    'requestId',gen_random_uuid()) as publish_body
\gset
select is(atum.company_drive_file_ingress_check_v12(
  (:'reservation'::jsonb->>'uploadSessionId')::uuid,:'file_id')->>'fileId',:'file_id','ingress claims this upload');
select ok(atum.company_drive_file_ingress_settle_v12(
  (:'reservation'::jsonb->>'uploadSessionId')::uuid,:'file_id','uploaded',
  '{"storage":"opencloud","space":"w1-space","opaque":"file"}','w1-file',12,'text/plain',repeat('d',64)),
  'ingress settles the exact channel attachment');
select is(atum.company_drive_file_publish_v12(:'creator',:'publish_body')->>'status','ready','the attachment is published');
select :'publish_body'::jsonb||jsonb_build_object(
  'requestId',gen_random_uuid(),'viewerAdmissionEpoch',
  (select admission_epoch from atum_private.company_memberships where company=:'company' and member=:'phone')) as phone_grant_request
\gset
select atum.company_drive_file_download_grant_v12(:'phone',:'phone_grant_request')->>'downloadGrantId' as phone_grant,
  :'phone_grant_request'::jsonb||jsonb_build_object('requestId',gen_random_uuid(),'transformVersion',1) as phone_preview
\gset
select is(atum.company_drive_file_download_check_v12(:'phone_grant',:'file_id')#>>'{resource,opaque}','file',
  'admitted phone can use its existing read grant');
select is(atum.company_drive_file_preview_v12(:'phone',:'phone_preview')->>'_error','preview_unavailable',
  'admitted phone can start a pending preview');
select id as preview_id,scope_digest as preview_scope from atum_private.company_drive_file_previews_v12
  where file=:'file_id' and actor=:'phone'
\gset
select ok(atum.company_drive_file_preview_settle_v12(:'preview_id',:'preview_scope','image/png',12),
  'the preview worker settles the phone scope');
select is(atum.company_drive_file_preview_v12(:'phone',:'phone_preview')->>'previewId',:'preview_id',
  'admitted phone can read its settled preview');

create function pg_temp.visibility(p_channel uuid,p_value text) returns jsonb language sql as $$
  select jsonb_build_object('requestId',gen_random_uuid(),'visibility',p_value,'expectedChannelGeneration',generation)
  from atum_private.company_channels where id=p_channel
$$;
select pg_temp.visibility(:'channel','private') as make_private \gset
select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'phone',:'company',:'channel',:'make_private')),'P0001/matrix_denied','ordinary member cannot make a public channel private');
select is(atum.company_channel_set_visibility(:'creator',:'company',:'channel',:'make_private')->>'visibility',
  'private','channel admin makes the channel private');
select is(atum.company_channel_set_visibility(:'creator',:'company',:'channel',:'make_private')->>'replayed',
  'true','privacy retry returns the committed receipt');
select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'creator',:'company',:'channel',(:'make_private'::jsonb||'{"visibility":"public"}'::jsonb))),
  'P0001/matrix_denied','channel admin cannot publish a private channel');
select is(atum.company_channel_read_v14(:'phone','read',:'company',:'channel')#>>'{channel,visibility}',
  'private','conversion preserves active membership and channel identity');
select ok(atum.company_channel_read_v14(:'phone','browse',:'company',null)::text not like '%'||:'channel'||'%',
  'private channel disappears from public discovery');
select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'outsider',:'other',:'channel',:'make_private')),'P0001/channel_unavailable','cross-company conversion is opaque');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','join','expectedChannelGeneration',
  (select generation from atum_private.company_channels where id=:'channel')))),
  'P0001/channel_unavailable','an unadmitted company admin cannot self-join private');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','join','expectedChannelGeneration',1))),
  'P0001/channel_unavailable','stale generation cannot reveal an unoffered private channel');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','accept','expectedChannelGeneration',1,'expectedAdmissionGeneration',1))),
  'P0001/channel_unavailable','guessing accept cannot reveal an unoffered private channel');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  jsonb_build_object('requestId','A1B2C3D4-0000-4000-8000-000000000001','operation','join','expectedChannelGeneration',1))),
  'P0001/channel_unavailable','an uppercase request UUID still enters the private-channel authority check');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  jsonb_build_object('requestId','{A1B2C3D4-0000-4000-8000-000000000002}','operation','accept',
    'expectedChannelGeneration',1,'expectedAdmissionGeneration',1))),
  'P0001/channel_unavailable','a braced request UUID still enters the private-channel authority check');
select jsonb_build_object('requestId',gen_random_uuid(),'operation','decline','invitationId',gen_random_uuid(),
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')) as unoffered_decline \gset
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',
  :'unoffered_decline'::jsonb||'{"expectedChannelGeneration":1}'::jsonb)),
  'P0001/channel_unavailable','an uninvited decliner receives a closed response with a stale generation');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',:'unoffered_decline')),
  pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',gen_random_uuid(),:'unoffered_decline')),
  'an uninvited decliner with the current generation receives the missing-channel response');

select atum.company_channel_command_v14(:'creator',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite',
    'memberRef',atum_private.company_member_ref(:'company',:'second_admin'),
    'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel'))) as channel_offer \gset
select jsonb_build_object('requestId',gen_random_uuid(),'operation','decline',
  'invitationId',:'channel_offer'::jsonb#>>'{invitation,id}',
  'expectedChannelGeneration',(:'channel_offer'::jsonb->>'channelGeneration')::bigint) as offered_decline \gset
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'owner',:'company',:'channel',:'offered_decline')),
  'P0001/channel_unavailable','only the invitee can decline an outstanding private invitation');
select is(atum.company_channel_command_v14(:'second_admin',:'company',:'channel',:'offered_decline')#>>'{invitation,state}',
  'declined','the recipient can decline their pending private invitation');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',
  :'second_admin',:'company',:'channel',:'offered_decline')),
  'P0001/channel_unavailable','a terminal private decline receipt is unavailable once the offer ends');

select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'admin',:'company',:'channel',(:'make_private'::jsonb||jsonb_build_object('visibility','public','requestId',gen_random_uuid())))),
  'PT409/admission_generation_conflict','conversion is fenced against stale channel changes');

select atum.company_channel_command_v14(:'creator',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','invite',
    'memberRef',atum_private.company_member_ref(:'company',:'owner'),
    'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')));
select jsonb_build_object('requestId',gen_random_uuid(),'operation','accept',
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel'),
  'expectedAdmissionGeneration',(select generation from atum_private.company_channel_admissions
    where channel=:'channel' and member=:'owner')) as private_accept
\gset
select is(atum.company_channel_command_v14(:'owner',:'company',:'channel',:'private_accept')#>>'{admission,state}',
  'active','explicit private invitation acceptance admits the member');
select atum.company_channel_command_v14(:'owner',:'company',:'channel',
  jsonb_build_object('requestId',gen_random_uuid(),'operation','leave',
    'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel'),
    'expectedAdmissionGeneration',(select generation from atum_private.company_channel_admissions
      where channel=:'channel' and member=:'owner')));
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',
  :'owner',:'company',:'channel',:'private_accept')),
  'P0001/channel_unavailable','a private invite receipt cannot restore a revoked incarnation');

select atum.company_channel_command_v14(:'creator',:'company',:'channel',jsonb_build_object(
  'requestId',gen_random_uuid(),'operation','remove','memberRef',:'phone_ref',
  'expectedAdmissionGeneration',(:'phone_join'::jsonb#>>'{admission,admissionGeneration}')::bigint,
  'expectedChannelGeneration',(select generation from atum_private.company_channels where id=:'channel')));
select is(pg_temp.err(format('select atum.company_channel_read_v14(%L,%L,%L,%L)',:'phone','members',:'company',:'channel')),
  'P0001/channel_unavailable','stale phone loses private channel roster immediately');
select is(pg_temp.err(format('select atum.company_channel_command_v14(%L,%L,%L,%L)',:'phone',:'company',:'channel',:'join_body')),
  'P0001/channel_unavailable','old join receipt cannot imply active authority after removal');
select ok(not atum_private.company_channel_audience(:'phone',:'company',:'channel'),
  'current channel audience excludes the removed phone');
select is(pg_temp.err(format('select atum.company_drive_file_download_check_v12(%L,%L)',:'phone_grant',:'file_id')),
  '42501/audience_revoked','the old download grant cannot fetch bytes after reconnect');
select is(pg_temp.err(format('select atum.company_drive_file_preview_v12(%L,%L)',:'phone',:'phone_preview')),
  '42501/audience_revoked','the old settled preview cannot replay after reconnect');
select is(atum.company_drive_file_status_v12(:'creator',(:'publish_body'::jsonb-'requestId'))->>'status',
  'ready','old immutable attachment reference still resolves for a retained member');

select is(pg_temp.err(format('select atum_private.company_file_target_assert_v12(%L,%L,%L,%s,1,false)',
  :'phone',:'company',jsonb_build_object('kind','channel','channel_id',:'channel','visibility','public'),
  (select admission_epoch from atum_private.company_memberships where member=:'phone' and company=:'company'))),
  '42501/audience_revoked','removed phone cannot read files with an old visibility reference');
select lives_ok(format('select atum_private.company_file_target_assert_v12(%L,%L,%L,%s,1,false)',
  :'creator',:'company',jsonb_build_object('kind','channel','channel_id',:'channel','visibility','public'),
  (select admission_epoch from atum_private.company_memberships where member=:'creator' and company=:'company')),
  'retained member may read historical file references after conversion');
select is(pg_temp.err(format('select atum_private.company_file_target_assert_v12(%L,%L,%L,%s,1,true)',
  :'creator',:'company',jsonb_build_object('kind','channel','channel_id',:'channel','visibility','public'),
  (select admission_epoch from atum_private.company_memberships where member=:'creator' and company=:'company'))),
  'PT409/target_mismatch','a new write with stale visibility is fenced');

select is(atum.company_channel_set_visibility(:'admin',:'company',:'channel',pg_temp.visibility(:'channel','public'))->>'visibility',
  'public','company admin can publish a private channel');
select ok(atum.company_channel_read_v14(:'phone','browse',:'company',null)::text like '%'||:'channel'||'%',
  'publication returns the channel to company browsing without restoring admission');
select ok(not atum_private.company_channel_audience(:'phone',:'company',:'channel'),'publication does not readmit a removed user');
select id as general from atum_private.company_channels where company=:'company' and system_key='default' \gset
select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'admin',:'company',:'general',pg_temp.visibility(:'general','private'))),
  'PT409/default_channel_protected','#general remains public');
select id as random_channel from atum_private.company_channels where company=:'company' and onboarding_role='random' \gset
select is(pg_temp.err(format('select atum.company_channel_set_visibility(%L,%L,%L,%L)',
  :'admin',:'company',:'random_channel',pg_temp.visibility(:'random_channel','private'))),
  'PT409/default_channel_protected','the auto-joined onboarding random channel stays public');

select jsonb_agg(member_ref order by member_ref) as refs_nine,
  jsonb_agg(member_ref order by member_ref) filter (where member<>:'phone'::uuid) as refs_eight
  from atum_private.company_member_refs where company=:'company' \gset
select is(jsonb_array_length(:'refs_nine'::jsonb),9,'fixture has nine active humans');
select is(pg_temp.err(format('select atum.company_conversation_command_v15(%L,%L,%L,null,%L)',
  :'creator','open',:'company',jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'refs_nine'::jsonb))),
  'PT409/participant_limit','new nine-person group is rejected by the server');
select is((select count(*) from atum_private.company_conversations where company=:'company'),0::bigint,
  'cap failure rolls back the conversation and participant rows');
select is(jsonb_array_length(atum.company_conversation_command_v15(:'creator','open',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'refs_eight'::jsonb))#>'{conversation,participants}'),8,
  'new eight-person group is allowed');

-- Simulate a nine-member room created before migration 0577.
alter table atum_private.company_conversation_participants disable trigger company_conversation_check_new_size;
select atum.company_conversation_command_v15(:'creator','open',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'refs_nine'::jsonb))#>>'{conversation,id}' as legacy_group
\gset
alter table atum_private.company_conversation_participants enable trigger company_conversation_check_new_size;
select is(atum.company_conversation_command_v15(:'creator','open',:'company',null,
  jsonb_build_object('requestId',gen_random_uuid(),'participantMemberRefs',:'refs_nine'::jsonb))#>>'{conversation,id}',:'legacy_group',
  'an existing nine-person group can still be opened');

select * from finish();
rollback;
