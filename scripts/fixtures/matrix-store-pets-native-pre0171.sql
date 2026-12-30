-- A pre-0171 human has a real 0149 preference.  0171 must snapshot this
-- choice as a non-financial launch gift rather than minting an order.
insert into atum.principals(id,kind) values
  ('01710000-0000-4000-8000-000000000101','human'),
  ('01710000-0000-4000-8000-000000000102','agent');
insert into atum.principal_identities(issuer,subject,principal)
  values('https://fixture.pets','grandfather','01710000-0000-4000-8000-000000000101');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values('01710000-0000-4000-8000-000000000101','01710000-0000-4000-8000-000000000102',
    'https://fixture.pets','mas-grandfather','@grandfather:fixture.pets');
select atum.matrix_write_agent_pet('01710000-0000-4000-8000-000000000101',
  (select id from atum.assistants where owner_principal='01710000-0000-4000-8000-000000000101'),1,
  '{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}'::jsonb);
