-- Let the existing CoS controller discover and close a verified early purge.
-- The original legal hold stays recorded on the pair and purge receipt.
begin;

alter table atum_private.account_deletion_cos_approvals add unique(pair,request);
alter table atum_private.company_private_cos_purge_receipts
 add column account_deletion_request uuid,
 add foreign key(membership_incarnation,account_deletion_request)
   references atum_private.account_deletion_cos_approvals(pair,request);

do $controller$
declare body text; marker text; old_check name; gated_only boolean;
begin
 gated_only:=to_regprocedure('atum_private.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb)') is null;
 select conname into strict old_check from pg_constraint
  where conrelid='atum_private.company_private_cos_purge_receipts'::regclass and contype='c'
    and pg_get_constraintdef(oid)='CHECK ((purged_at >= purge_at))';
 execute format('alter table atum_private.company_private_cos_purge_receipts drop constraint %I',old_check);
 alter table atum_private.company_private_cos_purge_receipts add constraint company_private_cos_purge_due_or_approved
   check(purged_at>=purge_at or account_deletion_request is not null);

 body:=pg_get_functiondef('atum.company_private_cos_work(uuid,text,uuid)'::regprocedure);
 marker:='p.purge_at<=clock_timestamp() and j.controller=p_controller';
 if position(marker in body)=0 then raise exception '0569 CoS work predecessor drift';end if;
 execute replace(body,marker,format(
  '(%satum_private.account_deletion_cos_request(p.membership_incarnation,p.member) is not null) and j.controller=p_controller',
  case when gated_only then '' else 'p.purge_at<=clock_timestamp() or ' end));

 -- Both histories expose 0404's verified purge wrapper. This is the private
 -- 0395 core reached only after the wrapper verifies the erasure intent.
 body:=pg_get_functiondef('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)'::regprocedure);
 marker:='or p.state<>''retired'' or p.purge_at>clock_timestamp()';
 if position(marker in body)=0 then raise exception '0569 CoS purge predecessor drift';end if;
 body:=replace(body,marker,$due$
 or p.state<>'retired' or (p.purge_at>clock_timestamp() and
    atum_private.account_deletion_cos_request(p.membership_incarnation,p.member) is null)$due$);
 marker:='erase_epoch,retired_at,purge_at,purged_at,controller)';
 if position(marker in body)=0 then raise exception '0569 CoS receipt columns drift';end if;
 body:=replace(body,marker,'erase_epoch,retired_at,purge_at,purged_at,controller,account_deletion_request)');
 marker:='clock_timestamp(),p_controller);';
 if length(body)-length(replace(body,marker,''))<>length(marker) then
   raise exception '0569 CoS receipt values drift';
 end if;
 execute replace(body,marker,$receipt$
 clock_timestamp(),p_controller,
 case when p.purge_at>clock_timestamp()
   then atum_private.account_deletion_cos_request(p.membership_incarnation,p.member) end);$receipt$);
end $controller$;

commit;
