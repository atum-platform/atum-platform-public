-- Exercise the existing worker, controller and storage witness protocol for an
-- accepted deletion with no early-purge approval. 0586 bounds the pair's due
-- date by the deletion deadline minus the verification margin.
\set d2_deletion_schedule 1
\ir 0404_company_private_cos_erasure.test.sql
