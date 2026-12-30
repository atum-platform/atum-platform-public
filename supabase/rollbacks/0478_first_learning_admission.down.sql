-- Remove only the additive S2 admission wrapper; preserve admission history.
begin;
drop function atum.matrix_first_learning(uuid,uuid,text,text);
commit;
