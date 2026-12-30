-- Committed (autocommit) fixture for the harness's Team Space lock-order proof: one company with
-- its owner and a second member, and one active legacy channel. Run with `psql -At` on a disposable
-- clone; the last line is `owner|company|channel`. Two sessions then need to see the same rows, so
-- nothing here may sit in a transaction.
select set_config('lo.issuer','https://lock-order.test/'||gen_random_uuid(),false);
select set_config('lo.owner',atum.matrix_resolve_principal(current_setting('lo.issuer'),'owner')->>'principal',false);
select set_config('lo.member',atum.matrix_resolve_principal(current_setting('lo.issuer'),'member')->>'principal',false);
select set_config('lo.company',(atum.company_workspace_command(current_setting('lo.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Lock order'))#>>'{company,id}'),false);
select atum.company_workspace_command(current_setting('lo.owner')::uuid,'invite',current_setting('lo.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('lo.member'),'role','member')) is not null;
select set_config('lo.invitation',atum.company_workspace_command(current_setting('lo.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',false);
select atum.company_workspace_command(current_setting('lo.member')::uuid,'accept',current_setting('lo.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('lo.invitation'))) is not null;
select set_config('lo.channel',(atum.company_channel_command(current_setting('lo.owner')::uuid,'create',
  current_setting('lo.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Lock order room'))#>>'{channel,id}'),false);
update atum_private.company_channels set state='active' where id=current_setting('lo.channel')::uuid;
select current_setting('lo.owner')||'|'||current_setting('lo.company')||'|'||current_setting('lo.channel');
