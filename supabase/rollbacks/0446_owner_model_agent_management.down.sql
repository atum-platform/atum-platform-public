-- Operational reversal preserves every proposal, action, revision and audit row.
-- Authorised delivery remains available through its own finish/expiry path.
begin;
update atum_private.agent_management_policy set enabled=false where singleton;
commit;
