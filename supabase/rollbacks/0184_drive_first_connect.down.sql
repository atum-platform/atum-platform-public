-- Turn first-connect provisioning off without touching any mapping: the ingress loses its
-- second function (a person without a mapping is refused again, 503 provider_unavailable from
-- the ingress until it is redeployed without the call), and the space index goes. Mappings and
-- provisioning events made through it stay, as the shell's route would have made them.
begin;
revoke execute on function atum.drive_ingress_provision_begin(text,text) from atum_drive_ingress, service_role;
drop function atum.drive_ingress_provision_begin(text,text);
drop index atum_private.drive_mappings_personal_space_idx;
commit;
