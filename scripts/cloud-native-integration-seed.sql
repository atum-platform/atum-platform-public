-- Native SQL equivalent of apps/shell/test/integration/seed.ts (no auth server).
-- Synthetic identities only; exercise the same handles, contacts and conversation RPC.
insert into auth.users(id,email,raw_user_meta_data)
select gen_random_uuid(),'atum-'||name||'@example.test',
  jsonb_build_object('display_name','Atum '||initcap(name))
from unnest(array['alice','bob','carol','dave','erin']) name;
insert into atum.handles(user_id,handle,display_name)
select id,split_part(email,'@',1),raw_user_meta_data->>'display_name' from auth.users;
insert into atum.contacts(owner_user_id,contact_user_id)
select a.id,b.id from (values ('alice','bob'),('alice','carol'),('alice','dave'),
  ('bob','alice'),('bob','dave'),('bob','erin'),('carol','alice'),('dave','alice'),('erin','bob')) v(a,b)
join auth.users a on a.email='atum-'||v.a||'@example.test'
join auth.users b on b.email='atum-'||v.b||'@example.test';
select atum.ensure_direct_conversation(
  (select id from auth.users where email='atum-alice@example.test'),
  (select id from auth.users where email='atum-bob@example.test'));
