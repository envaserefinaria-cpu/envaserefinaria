begin;
do $migration$
declare d text;
begin
 select pg_get_functiondef('public.panel_monitor_send_stage_hour_safe(date,text,text,integer,timestamptz,jsonb,timestamptz)'::regprocedure) into d;
 if strpos(d,$old$  if target_slot<24 or mod(target_slot-24,2)=1 then
   expected:=expected||(select array_agg('h'||target_slot||'|'||x) from unnest(array['pre','tam','rot','cx']) x);
  end if;$old$)=0 or strpos(d,$needle$   or (x.key!~'^(h[0-9]+|t)\|' and$needle$)=0 then raise exception 'A validação atual mudou; conferir antes de aplicar.';end if;
 d:=replace(d,$old$  if target_slot<24 or mod(target_slot-24,2)=1 then
   expected:=expected||(select array_agg('h'||target_slot||'|'||x) from unnest(array['pre','tam','rot','cx']) x);
  end if;$old$,$new$  if target_slot<24 or mod(target_slot-24,2)=1 then
   expected:=expected||(select array_agg('h'||target_slot||'|'||x) from unnest(array['pre','tam','rot','cx']) x);
  elsif target_day>=date '2026-12-22' or (target_day=date '2026-12-21' and target_shift='C' and target_slot between 29 and 35) then
   expected:=expected||(select array_agg('h'||target_slot||'|'||x) from unnest(array['pre','tam']) x);
  end if;$new$);
 d:=replace(d,$needle$   or (x.key!~'^(h[0-9]+|t)\|' and$needle$,$goal$   or (target_stage='h' and target_slot>=24 and (target_day>=date '2026-12-22' or (target_day=date '2026-12-21' and target_shift='C' and target_slot between 29 and 35)) and
      ((x.key='h'||target_slot||'|pre' and x.goal is distinct from 1) or (x.key='h'||target_slot||'|tam' and x.goal is distinct from 3)))
   or (x.key!~'^(h[0-9]+|t)\|' and$goal$);
 execute d;
end $migration$;
commit;
