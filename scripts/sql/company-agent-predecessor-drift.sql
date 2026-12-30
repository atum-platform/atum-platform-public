-- The connection closes and rolls back after the following migration rejects drift.
begin;
select replace(pg_get_functiondef(p.oid),p.prosrc,p.prosrc||E'\n-- unexpected predecessor drift\n')
from pg_proc p where p.oid=to_regprocedure(:'target')
\gexec
