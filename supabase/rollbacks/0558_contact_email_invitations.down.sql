-- Rollback of 0558: drops personal contact invitations. Pause the invite mail cron first.
begin;
drop function if exists atum.contact_invitation_deliver_finish(uuid,uuid,jsonb);
drop function if exists atum.contact_invitation_deliver_begin(uuid,uuid);
drop function if exists atum.contact_invitation_deliver_claim(uuid,integer);
drop function if exists atum.contact_invitation_accept(uuid,text);
drop function if exists atum.contact_invitation_landing(text);
drop function if exists atum.contact_invitation_create(uuid,uuid,bytea,integer,text,bytea,bytea,text);
drop table if exists atum_private.contact_invitation_outbox;
drop table if exists atum_private.contact_invitations;
commit;
