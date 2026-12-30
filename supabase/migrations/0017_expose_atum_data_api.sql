-- The shell's service-role client addresses the Atum-owned schema explicitly
-- through PostgREST. Hosted projects do not inherit supabase/config.toml when
-- SQL migrations are applied directly, so make the required API exposure part
-- of the database rollout itself.
--
-- This is an intentional PostgREST role override. To return schema management
-- to the Supabase dashboard, run:
--   alter role authenticator reset pgrst.db_schemas;
--   notify pgrst, 'reload config';
--   notify pgrst, 'reload schema';

alter role authenticator set pgrst.db_schemas = 'public, graphql_public, atum';
notify pgrst, 'reload config';
notify pgrst, 'reload schema';
