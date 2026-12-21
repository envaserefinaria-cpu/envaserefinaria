begin;
create table public.panel_monitor_hour_exceptions (
 day date not null, shift text not null check(shift in ('A','B','C')),
 slot integer not null check(slot between 0 and 23), reason text not null check(length(btrim(reason)) between 4 and 200),
 created_at timestamptz not null default now(),
 primary key(day,shift,slot)
);
alter table public.panel_monitor_hour_exceptions enable row level security;
revoke all on public.panel_monitor_hour_exceptions from public,anon,authenticated;

create function public.panel_monitor_shift_progress(target_day date,target_shift text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare cut timestamptz; states jsonb; receipts jsonb; final jsonb; exceptions jsonb;
begin
 if target_day is null or target_shift is null or target_shift not in ('A','B','C')
  or not(public.panel_monitor_inspector(target_shift) or public.panel_monitor_lead(target_shift))
 then raise exception 'Acesso ao checklist deste turno necessário' using errcode='42501'; end if;
 select max(r.occurred_at) into cut from public.panel_monitor_resets r where r.day=target_day and r.shift=target_shift;
 select coalesce(jsonb_object_agg(s.slot::text,s.epoch),'{}'::jsonb) into states
 from (select h.slot,max(h.occurred_at) as epoch from public.panel_monitor_hour_resets h
       where h.day=target_day and h.shift=target_shift and h.day_epoch is not distinct from cut group by h.slot) s;
 select coalesce(jsonb_agg(jsonb_build_object('stage',s.stage,'slot',s.slot,'id',s.id,'at',s.sent_at,'by',s.inspector_name,'rows',s.rows)
   order by s.stage,s.slot),'[]'::jsonb) into receipts from (
  select distinct on (r.stage,r.slot) r.stage,r.slot,r.id,r.sent_at,r.inspector_name,r.rows
  from public.panel_monitor_stage_reports r
  where r.day=target_day and r.shift=target_shift and r.reset_epoch is not distinct from cut
  and r.hour_epoch is not distinct from case when r.stage='h' then (states->>r.slot::text)::timestamptz else null end
  order by r.stage,r.slot,r.id desc
 ) s;
 select jsonb_build_object('id',m.id,'at',m.received_at) into final
 from public.panel_monitor_checks m where m.day=target_day and m.shift=target_shift and m.voided_at is null limit 1;
 select coalesce(jsonb_object_agg(e.slot::text,e.reason),'{}'::jsonb) into exceptions
 from public.panel_monitor_hour_exceptions e where e.day=target_day and e.shift=target_shift;
 return jsonb_build_object('dayEpoch',cut,'hourEpochs',states,'stages',receipts,'final',final,'exceptions',exceptions);
end;
$$;
revoke all on function public.panel_monitor_shift_progress(date,text) from public,anon,authenticated;
grant execute on function public.panel_monitor_shift_progress(date,text) to authenticated;

create or replace function public.panel_monitor_send_stage_hour_safe(target_day date,target_shift text,target_stage text,target_slot integer,reset_epoch timestamptz,items jsonb,target_hour_epoch timestamptz)
returns jsonb language plpgsql security definer set search_path='' as $$
declare expected text[]; latest public.panel_monitor_stage_reports%rowtype; eid bigint; ts timestamptz; cut timestamptz; hcut timestamptz;
 start_hour integer; start_at timestamptz; inspector_label text; leader_label text;
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then
  raise exception 'Operador 2 autorizado deste turno necessário' using errcode='42501';
 end if;
 if target_day is null or target_stage is null or target_stage not in ('e','h','s') or target_slot is null
  or jsonb_typeof(items) is distinct from 'array' or pg_column_size(items)>200000 then
  raise exception 'Relatório incompleto ou inválido' using errcode='22023';
 end if;
 start_hour:=case target_shift when 'A' then 6 when 'B' then 14 else 22 end;
 start_at:=(target_day+make_time(start_hour,0,0)) at time zone 'America/Campo_Grande';
 if ((target_stage='h') and (target_slot not between 0 and 23 or mod(target_slot+24-start_hour,24)>=8))
   or (target_stage<>'h' and target_slot<>-1) then
  raise exception 'Horário inválido para o turno' using errcode='22023';
 end if;
 if target_stage='h' then
  select array_agg('h'||target_slot||'|'||x) into expected from unnest(array['pre','tam','rot','cx']) x;
  expected:=expected||(select array_agg('rotina|'||target_slot||'|'||x) from unnest(array['insumo','rasuras','manchas','descartes','organizacao','garrafas','limpeza']) x);
 else
  select array_agg(id) into expected from public.panel_monitor_activities where left(id,2)=target_stage||'|';
  if target_stage='s' then expected:=expected||array['t|colaR','t|colaV','t|str']; end if;
 end if;
 if jsonb_array_length(items)<>cardinality(expected) or (select count(distinct x->>'key') from jsonb_array_elements(items) x)<>cardinality(expected)
  or exists(select 1 from jsonb_to_recordset(items) x(key text,label text,status text,note text,at timestamptz,"value" numeric,goal numeric)
   where x.key is null or not(x.key=any(expected)) or coalesce(length(x.label),0) not between 1 and 500
   or x.at is null or x.at < start_at-interval '12 hours' or x.at > start_at+interval '24 hours' or x.at>now()+interval '5 minutes'
   or length(coalesce(x.note,''))>1000 or x.status is null
   or (x.key~'^(h[0-9]+|t)\|' and (x."value" is null or x."value" not between 0 and 9007199254740991 or x."value"<>trunc(x."value") or x.goal is null or x.goal not between 1 and 10000
      or x.status<>case when x."value"<x.goal then 'Abaixo da meta' else 'Meta atingida' end))
   or (x.key!~'^(h[0-9]+|t)\|' and (x."value" is not null or x.goal is not null or x.status not in ('OK','Não OK')))
   or (x.status in ('Não OK','Abaixo da meta') and nullif(btrim(x.note),'') is null)) then
  raise exception 'Complete todos os itens e as justificativas da etapa' using errcode='22023';
 end if;
 perform pg_advisory_xact_lock(950502,hashtext(target_day::text||':'||target_shift));
 select max(occurred_at) into cut from public.panel_monitor_resets where day=target_day and shift=target_shift;
 if target_stage='h' then
  select max(occurred_at) into hcut from public.panel_monitor_hour_resets
  where day=target_day and shift=target_shift and slot=target_slot and day_epoch is not distinct from cut;
 end if;
 if hcut is distinct from target_hour_epoch or (hcut is not null and exists(select 1 from jsonb_to_recordset(items) x(at timestamptz) where x.at<=hcut)) then
  raise exception 'Horário anulado. Preencha novamente somente este horário' using errcode='22023';
 end if;
 if cut is distinct from reset_epoch or (cut is not null and exists(select 1 from jsonb_to_recordset(items) x(at timestamptz) where x.at<=cut)) then
  raise exception 'Turno resetado. Reabra o checklist e confira as respostas novas' using errcode='22023';
 end if;
 if target_stage='h' and exists(select 1 from public.panel_monitor_hour_exceptions e where e.day=target_day and e.shift=target_shift and e.slot=target_slot) then
  return jsonb_build_object('status','not_applicable');
 end if;
 select r.* into latest from public.panel_monitor_stage_reports r
 where r.day=target_day and r.shift=target_shift and r.stage=target_stage and r.slot=target_slot
 and r.reset_epoch is not distinct from cut and r.hour_epoch is not distinct from hcut order by r.id desc limit 1;
 if latest.id is not null then
  if latest.inspector=auth.uid() and latest.rows=items then
   return jsonb_build_object('id',latest.id,'at',latest.sent_at,'by',latest.inspector_name);
  end if;
  return jsonb_build_object('status','already_sent','by',latest.inspector_name);
 end if;
 if hcut is null and exists(select 1 from public.panel_monitor_checks m where m.day=target_day and m.shift=target_shift and m.voided_at is null) then
  return jsonb_build_object('status','turn_closed');
 end if;
 select name into inspector_label from public.panel_team_members where user_id=auth.uid() limit 1;
 select coalesce(s.full_name,r.contact_name) into leader_label from public.panel_roster_slots r
 left join public.panel_staff s on s.registration=r.registration where r.sector='envase' and r.slot=target_shift;
 ts:=clock_timestamp();
 insert into public.panel_monitor_stage_reports(day,shift,stage,slot,inspector,inspector_name,leader_name,sent_at,reset_epoch,hour_epoch,rows)
 values(target_day,target_shift,target_stage,target_slot,auth.uid(),inspector_label,leader_label,ts,cut,hcut,items) returning id into eid;
 return jsonb_build_object('id',eid,'at',ts,'by',inspector_label);
end;
$$;


commit;
