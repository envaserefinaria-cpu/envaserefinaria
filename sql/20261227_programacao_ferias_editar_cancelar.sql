begin;
create table if not exists public.panel_vacation_changes (
 id uuid primary key default gen_random_uuid(), period_id uuid not null,
 registration text not null, sector text not null, shift text not null,
 action text not null check(action in ('edited','cancelled')),
 changed_by uuid not null, changed_at timestamptz not null default now(),
 reason text not null check(length(reason) between 1 and 300),
 before_period jsonb not null, before_draft jsonb, before_public jsonb,
 new_start date, new_end date
);
alter table public.panel_vacation_changes enable row level security;
revoke all on public.panel_vacation_changes from public,anon,authenticated;
-- Preserve the established save operation behind a private helper. Ordinary saves cannot change or remove a published vacation.
alter function public.panel_vacation_save(uuid,text,date,date,date,date,date) rename to panel_vacation_save_private;
revoke all on function public.panel_vacation_save_private(uuid,text,date,date,date,date,date) from public,anon,authenticated;
create function public.panel_vacation_save(period_id uuid,target_registration text,admission date,accrual date,limit_day date,
 start_day date default null,end_day date default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare employee public.panel_staff%rowtype; v public.panel_vacation_periods%rowtype;
begin
 select * into strict employee from public.panel_staff where registration=target_registration and sector is not null for update;
 if auth.uid() is null or not coalesce(public.panel_team_can_plan(employee.sector,employee.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if period_id is not null then
  select * into strict v from public.panel_vacation_periods where id=period_id and registration=target_registration for update;
  if v.vacation_start is not null or v.schedule_id is not null then
   if (admission,accrual,limit_day,start_day,end_day) is distinct from (v.admission_date,v.accrual_start,v.deadline,v.vacation_start,v.vacation_end) then
    raise exception 'Use Editar programação ou Cancelar programação. Férias iniciadas e realizadas não podem ser alteradas.' using errcode='22023';
   end if;
   return v.id;
  end if;
 end if;
 return public.panel_vacation_save_private(period_id,target_registration,admission,accrual,limit_day,start_day,end_day);
end $$;
revoke all on function public.panel_vacation_save(uuid,text,date,date,date,date,date) from public,anon;
grant execute on function public.panel_vacation_save(uuid,text,date,date,date,date,date) to authenticated;
create function public.panel_vacation_change(target_period uuid,target_sector text,change_action text,expected_start date,expected_end date,
 new_start date,new_end date,change_reason text)
returns uuid language plpgsql security definer set search_path='' as $$
declare employee public.panel_staff%rowtype; v public.panel_vacation_periods%rowtype; old_draft jsonb; old_public jsonb; reg text;
 today date:=(clock_timestamp() at time zone 'America/Campo_Grande')::date;
 why text:=btrim(coalesce(change_reason,''));
begin
 if auth.uid() is null then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 select registration into reg from public.panel_vacation_periods where id=target_period;
 select * into employee from public.panel_staff where registration=reg and sector=target_sector for update;
 if not found or not coalesce(public.panel_team_can_plan(employee.sector,employee.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 select * into strict v from public.panel_vacation_periods where id=target_period and registration=employee.registration for update;
 if (v.vacation_start,v.vacation_end) is distinct from (expected_start,expected_end) then
  raise exception 'A programação foi atualizada. Atualize a lista antes de continuar.' using errcode='22023';
 end if;
 if v.vacation_start is null or v.vacation_start<=today then raise exception 'Somente férias futuras, ainda não iniciadas, podem ser alteradas ou canceladas.' using errcode='22023'; end if;
 if length(why) not between 1 and 300 or change_action not in ('edited','cancelled') or change_action is null then
  raise exception 'Informe a alteração e o motivo (até 300 caracteres).' using errcode='22023'; end if;
 if change_action='edited' then
  if new_start is null or new_end is null or new_start<=today or new_start<v.accrual_start+interval '12 months' or new_end<new_start or new_end>v.deadline then
   raise exception 'Escolha datas futuras dentro do período aquisitivo e da data limite.' using errcode='22023';
  end if;
  if (new_start,new_end)=(v.vacation_start,v.vacation_end) then return v.id; end if;
 elsif new_start is not null or new_end is not null then raise exception 'Cancelamento não aceita novas datas.' using errcode='22023'; end if;
 perform pg_advisory_xact_lock(hashtextextended(employee.registration,0));
 if v.schedule_id is not null then
  select to_jsonb(d) into old_draft from public.panel_schedule_drafts d where d.id=v.schedule_id for update;
  select to_jsonb(p) into old_public from public.panel_schedule_public p where p.id=v.schedule_id for update;
  if old_public is null or exists(select 1 from (values(old_public),(old_draft)) as z(j) where j is not null and (
   j->>'sector' is distinct from employee.sector or j->'payload'->>'employeeId' is distinct from employee.registration or
   j->'payload'->>'type' is distinct from 'vacation' or j->'payload'->'teamSource' is distinct from 'true'::jsonb or
   j->'payload'->>'start' is distinct from v.vacation_start::text or j->'payload'->>'end' is distinct from v.vacation_end::text)) then
   raise exception 'Vínculo da escala inconsistente. Não foi feita nenhuma alteração.' using errcode='22023';
  end if;
 end if;
 insert into public.panel_vacation_changes(period_id,registration,sector,shift,action,changed_by,reason,before_period,before_draft,before_public,new_start,new_end)
 values(v.id,v.registration,employee.sector,employee.shift,change_action,auth.uid(),why,to_jsonb(v),old_draft,old_public,new_start,new_end);
 if change_action='edited' then
  perform public.panel_vacation_save_private(v.id,v.registration,v.admission_date,v.accrual_start,v.deadline,new_start,new_end);
 else
  update public.panel_vacation_periods set vacation_start=null,vacation_end=null,schedule_id=null,
   requested_at=null,request_date=null,request_note=null,warning_at=null,urgent_at=null where id=v.id;
  if v.schedule_id is not null then
   delete from public.panel_schedule_public where id=v.schedule_id;
   delete from public.panel_schedule_drafts where id=v.schedule_id;
  end if;
  if employee.user_id is not null then
   insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
   values(employee.user_id,auth.uid(),'operation',employee.sector,'Programação de férias cancelada',
   'Período de '||to_char(v.vacation_start,'DD/MM/YYYY')||' a '||to_char(v.vacation_end,'DD/MM/YYYY')||' cancelado. Motivo: '||why||'. Consulte a escala atualizada.');
  end if;
 end if;
 return v.id;
end $$;
revoke all on function public.panel_vacation_change(uuid,text,text,date,date,date,date,text) from public,anon;
grant execute on function public.panel_vacation_change(uuid,text,text,date,date,date,date,text) to authenticated;
create function public.panel_vacation_change_list(target_sector text)
returns table(period_id uuid,action text,changed_at timestamptz,reason text,old_start date,old_end date,new_start date,new_end date)
language sql stable security definer set search_path='' as $$
 select a.period_id,a.action,a.changed_at,a.reason,(a.before_period->>'vacation_start')::date,(a.before_period->>'vacation_end')::date,a.new_start,a.new_end
 from public.panel_vacation_changes a join public.panel_staff s on s.registration=a.registration
 where auth.uid() is not null and a.sector=target_sector and s.sector=target_sector
 and coalesce(public.panel_team_can_plan(a.sector,a.shift),false) and coalesce(public.panel_team_can_plan(s.sector,s.shift),false)
 order by a.changed_at desc,a.id desc;
$$;
revoke all on function public.panel_vacation_change_list(text) from public,anon;
grant execute on function public.panel_vacation_change_list(text) to authenticated;
commit;
