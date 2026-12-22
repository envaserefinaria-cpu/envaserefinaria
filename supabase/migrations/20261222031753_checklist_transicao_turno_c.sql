begin;
select pg_advisory_xact_lock(950502,hashtext('2026-12-21:C'));
do $$ begin
 if exists(select 1 from public.panel_monitor_stage_reports where day=date '2026-12-21' and shift='C' and stage='h' and slot between 0 and 5)
 or exists(select 1 from public.panel_monitor_hour_resets where day=date '2026-12-21' and shift='C' and slot between 0 and 5)
 or exists(select 1 from public.panel_monitor_hour_exceptions where day=date '2026-12-21' and shift='C' and slot between 0 and 5)
 or exists(select 1 from public.panel_monitor_checks where day=date '2026-12-21' and shift='C') then
  raise exception 'Já existem registros no período da transição; não alterar os horários.';
 end if;
end $$;
create or replace function public.panel_monitor_slot_in_shift(target_day date,target_shift text,target_slot integer)
returns boolean language sql immutable set search_path='' as $$
 select coalesce(target_shift in ('A','B','C') and target_day is not null and
  case when target_day=date '2026-12-21' and target_shift='C' then target_slot in (22,23) or target_slot between 24 and 35
  when target_day>=date '2026-12-22' then target_slot between 24 and 71
  and mod((target_slot-24)/2+24-(case target_shift when 'A' then 6 when 'B' then 14 else 22 end),24)<8
  else public.panel_monitor_hour_in_shift(target_shift,target_slot) end,false);
$$;
revoke all on function public.panel_monitor_slot_in_shift(date,text,integer) from public,anon,authenticated;
create or replace function public.panel_monitor_require_half_receipts()
returns trigger language plpgsql set search_path='' as $$
declare progress jsonb; absent_slot integer;
begin
 if new.day<date '2026-12-22' and not (new.day=date '2026-12-21' and new.shift='C') then return new; end if;
 progress:=public.panel_monitor_shift_progress(new.day,new.shift);
 if not exists (select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='e')
 or not exists (select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='s') then
  raise exception 'Envie Entrada e Saída antes do fechamento' using errcode='22023';
 end if;
 select h into absent_slot from generate_series(0,71) h
 where public.panel_monitor_slot_in_shift(new.day,new.shift,h)
 and not (progress->'exceptions' ? h::text)
 and not exists(select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='h' and (s->>'slot')::integer=h) limit 1;
 if absent_slot is not null then raise exception 'Envie todas as fiscalizações de meia hora antes de finalizar' using errcode='22023'; end if;
 return new;
end;
$$;
revoke all on function public.panel_monitor_require_half_receipts() from public,anon,authenticated;
commit;
