-- Avaliação mensal aplicada em produção em 26/12/2026 UTC.
-- Script de recuperação idempotente; não modifica checklists ou produção.
begin;
create table if not exists public.panel_performance_evaluations (
 month date not null check(extract(day from month)=1),
 registration text not null,
 shift text not null check(shift in ('A','B','C','G')),
 staff_name text not null,
 criteria jsonb not null default '{}'::jsonb,
 strengths text not null default '',
 action_plan text not null default '',
 checklist_points numeric check(checklist_points between 0 and 10),
 feedback_at timestamptz,
 updated_at timestamptz not null default now(),
 evaluator uuid not null,
 primary key(month,registration)
);
alter table public.panel_performance_evaluations enable row level security;
revoke all on public.panel_performance_evaluations from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.panel_performance_own()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$ select coalesce(jsonb_agg(to_jsonb(e)-'evaluator' order by e.month desc),'[]'::jsonb) from public.panel_performance_evaluations e join public.panel_staff s on s.registration=e.registration and s.sector='envase' where auth.uid() is not null and s.user_id=auth.uid() and e.feedback_at is not null; $function$;

CREATE OR REPLACE FUNCTION public.panel_performance_roster(target_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare today date := (now() at time zone 'America/Campo_Grande')::date; begin
 if auth.uid() is null or not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C') or public.panel_monitor_lead('G')) then raise exception 'Acesso restrito à liderança' using errcode='42501'; end if;
 if target_month is null or extract(day from target_month)<>1 or target_month<'2026-12-01'::date or target_month>date_trunc('month',today)::date then raise exception 'Mês inválido' using errcode='22023'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('registration',s.registration,'name',s.full_name,'position',s.position,'shift',s.shift,'userId',s.user_id,'off_days',(select count(*) from generate_series(target_month::timestamp,least(today,(target_month+interval '1 month - 1 day')::date)::timestamp,'1 day') d where public.panel_monitor_schedule_absence(s.registration,d::date) in ('Folga','Folga de ajuste')),'other_days',(select count(*) from generate_series(target_month::timestamp,least(today,(target_month+interval '1 month - 1 day')::date)::timestamp,'1 day') d where public.panel_monitor_schedule_absence(s.registration,d::date) in ('Banco de horas','Férias')),'record',case when e.registration is null then null else to_jsonb(e)-'evaluator' end,'pending',coalesce((select jsonb_agg(to_char(m,'YYYY-MM') order by m) from generate_series(greatest('2026-12-01'::date,coalesce(date_trunc('month',s.admission_date)::date,'2026-12-01'::date))::timestamp,(date_trunc('month',today)-interval '1 month')::timestamp,'1 month') m left join public.panel_performance_evaluations pe on pe.registration=s.registration and pe.month=m::date where pe.feedback_at is null),'[]'::jsonb)) order by s.full_name) from public.panel_staff s left join public.panel_performance_evaluations e on e.registration=s.registration and e.month=target_month and public.panel_monitor_lead(e.shift) where s.sector='envase' and s.shift in ('A','B','C','G') and public.panel_monitor_lead(s.shift) and s.user_id is distinct from auth.uid() and (s.admission_date is null or s.admission_date<(target_month+interval '1 month')::date)),'[]'::jsonb);
end;$function$;

CREATE OR REPLACE FUNCTION public.panel_performance_save(target_month date, target_registration text, ratings jsonb, positive_text text, action_text text, confirm_feedback boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare p public.panel_staff%rowtype; oldrow public.panel_performance_evaluations%rowtype; saved public.panel_performance_evaluations%rowtype; today date := (now() at time zone 'America/Campo_Grande')::date; k text; score text; note text; mon jsonb; e_points numeric; begin
 if auth.uid() is null then raise exception 'Sessão necessária' using errcode='42501';end if;
 select * into p from public.panel_staff where registration=target_registration and sector='envase';
 if p.registration is null or p.user_id=auth.uid() or not coalesce(public.panel_monitor_lead(p.shift),false) then raise exception 'Acesso restrito à liderança do turno' using errcode='42501';end if;
 if target_month is null or extract(day from target_month)<>1 or target_month<'2026-12-01'::date or target_month>date_trunc('month',today)::date or (p.admission_date is not null and p.admission_date>=(target_month+interval '1 month')::date) then raise exception 'Mês inválido' using errcode='22023';end if;
 if jsonb_typeof(ratings) is distinct from 'object' or length(ratings::text)>15000 or length(coalesce(positive_text,''))>2000 or length(coalesce(action_text,''))>2000 or confirm_feedback is null then raise exception 'Dados inválidos' using errcode='22023';end if;
 if exists(select 1 from jsonb_object_keys(ratings) x where x not in ('commitment','team','communication','initiative','professional')) then raise exception 'Critério inválido' using errcode='22023';end if;
 foreach k in array array['commitment','team','communication','initiative','professional'] loop
 score:=ratings->k->>'score';note:=coalesce(ratings->k->>'note','');
 if score is null then if confirm_feedback then raise exception 'Preencha todos os critérios' using errcode='22023';end if;
 elsif score not in ('10','5','0','na') or length(note)>1000 or (score<>'10' and btrim(note)='') then raise exception 'Justificativa ou nota inválida' using errcode='22023';end if; end loop;
 if confirm_feedback and (target_month>=date_trunc('month',today)::date or not exists(select 1 from jsonb_each(ratings) x where x.value->>'score' in ('10','5','0'))) then raise exception 'Confirme o feedback após o encerramento do mês e com critérios observados' using errcode='22023';end if;
 select * into oldrow from public.panel_performance_evaluations where month=target_month and registration=target_registration for update;
 if oldrow.feedback_at is not null or (oldrow.registration is not null and not public.panel_monitor_lead(oldrow.shift)) then raise exception 'Avaliação já concluída ou sem permissão' using errcode='42501';end if;
 mon:=public.panel_monitor_month(target_month);
 if p.position ilike '%operador 2%' then
 select case when count(*)>0 then round(10.0*count(*) filter(where flag='true'::jsonb)/count(*),4) end into e_points from jsonb_array_elements(mon->'checks') c cross join lateral jsonb_each(case when jsonb_typeof(c->'review')='object' then c->'review' else '{}'::jsonb end) a(key,flag) where c->>'inspectorId'=p.user_id::text and c->>'voidedAt' is null and c->>'inspectorAbsence' is null and a.key in ('timing','quality','followup') and jsonb_typeof(flag)='boolean';
 else
 with parts as (select c->>'day' as dy,(a->>'value')::int=1 as ok from jsonb_array_elements(mon->'checks') c cross join lateral (values('limpa',c->'cleanTeam',c->>'cleanId'),('seca',c->'dryTeam',c->>'dryId')) t(area,team,legacy) cross join lateral jsonb_array_elements(case when jsonb_typeof(c->'answers')='array' then c->'answers' else '[]'::jsonb end) a where c->>'voidedAt' is null and not coalesce((c->'absence') ? p.registration,false) and a->>'area'=t.area and ((jsonb_typeof(t.team)='array' and exists(select 1 from jsonb_array_elements(t.team) member where member->>'id'=p.registration) and ((a->>'value')::int=1 or a->>'responsibleId'=p.registration)) or (jsonb_typeof(t.team) is distinct from 'array' and t.legacy=p.registration)) union all select h.day::text,false from public.panel_monitor_hour_review_month(target_month) h where h.owner_id=p.registration and h.decision='apply' and h.absence is null), days as (select dy,bool_and(ok) ok from parts group by dy) select case when count(*)>0 then round(10.0*count(*) filter(where ok)/count(*),4) end into e_points from days;
 end if;
 insert into public.panel_performance_evaluations(month,registration,shift,staff_name,criteria,strengths,action_plan,checklist_points,feedback_at,evaluator) values(target_month,p.registration,p.shift,p.full_name,ratings,coalesce(positive_text,''),coalesce(action_text,''),e_points,case when confirm_feedback then now() end,auth.uid()) on conflict(month,registration) do update set criteria=excluded.criteria,strengths=excluded.strengths,action_plan=excluded.action_plan,checklist_points=excluded.checklist_points,feedback_at=excluded.feedback_at,evaluator=excluded.evaluator,updated_at=now() where public.panel_performance_evaluations.feedback_at is null and public.panel_monitor_lead(public.panel_performance_evaluations.shift) returning * into saved;
 if saved.registration is null then raise exception 'Avaliação já concluída' using errcode='42501';end if;return to_jsonb(saved)-'evaluator'; end;$function$;
revoke all on function public.panel_performance_roster(date),public.panel_performance_save(date,text,jsonb,text,text,boolean),public.panel_performance_own() from public,anon,authenticated;
grant execute on function public.panel_performance_roster(date),public.panel_performance_save(date,text,jsonb,text,text,boolean),public.panel_performance_own() to authenticated;
commit;

