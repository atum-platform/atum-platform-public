select set_config('c419.suspended_subject','suspended'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('c419.suspended',atum.matrix_resolve_principal(current_setting('c323.issuer'),current_setting('c419.suspended_subject'))->>'principal',true);
select atum.matrix_human_user_record(current_setting('c419.suspended')::uuid,current_setting('c323.issuer'),
  current_setting('c419.suspended_subject'),'@suspended-human:'||current_setting('c412.domain'));
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c323.company')::uuid,current_setting('c419.suspended')::uuid,'member','active',current_setting('c323.owner')::uuid,clock_timestamp(),1);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c419.suspended')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c419.suspended')::uuid,1,1,'active');
update atum.principals set state='suspended' where id=current_setting('c419.suspended')::uuid;
update atum_private.company_channels set visibility='private' where id=current_setting('c323.channel')::uuid;
select set_config('c419.handle','owner-'||substr(replace(gen_random_uuid()::text,'-',''),1,16),true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
values(current_setting('c419.handle'),'assigned',current_setting('c323.owner')::uuid,1,
  (select max(version) from atum_private.alias_policy_versions));
