begin;
create extension if not exists pgtap with schema extensions;
select plan(6);

select has_function('atum','company_board_view',array['uuid','uuid'],
  'live clients have one cheap company-board metadata read');
select ok(has_function_privilege('service_role','atum.company_board_view(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_board_view(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum.company_board_view(uuid,uuid)','EXECUTE'),
  'only the service role can invoke the board metadata authority');

select set_config('l.owner',atum.matrix_resolve_principal('https://board-live-0348.invalid','OWNER')->>'principal',true);
select set_config('l.stranger',atum.matrix_resolve_principal('https://board-live-0348.invalid','STRANGER')->>'principal',true);
select set_config('l.company',(atum.company_workspace_command(current_setting('l.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Live Board'))#>>'{company,id}'),true);

select is(atum.company_board_view(current_setting('l.owner')::uuid,current_setting('l.company')::uuid)
  -'revision',jsonb_build_object('schemaVersion',1,'companyId',current_setting('l.company')::uuid,
    'boardId',(select id from atum_private.company_boards where company=current_setting('l.company')::uuid),
    'columns',jsonb_build_array('suggested','to_do','in_progress','blocked','done')),
  'metadata reuses the frozen board.response shape without card bytes');
select is((atum.company_board_view(current_setting('l.owner')::uuid,current_setting('l.company')::uuid)
  ->>'revision')::text,
  case when to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null then '1' else '4' end,
  'a new company exposes its initial board revision including installed welcome cards');

select set_config('l.tmp',atum.company_board_command(current_setting('l.owner')::uuid,current_setting('l.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','create',
    'cardId',gen_random_uuid(),'title','Live update'))::text,true);
select is((atum.company_board_view(current_setting('l.owner')::uuid,current_setting('l.company')::uuid)
  ->>'revision')::text,
  case when to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null then '2' else '5' end,
  'the cheap read observes the revision advanced by a real board command');

select throws_ok(format('select atum.company_board_view(%L,%L)',current_setting('l.stranger'),
  current_setting('l.company')),'P0001','matrix_denied',
  'a non-member cannot use the revision check as a company existence oracle');

select * from finish();
rollback;
