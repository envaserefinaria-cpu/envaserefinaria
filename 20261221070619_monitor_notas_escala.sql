begin;
-- Mirrors the published day cell in Escala e agenda. Drafts are never considered.
create or replace function public.panel_monitor_schedule_absence(staff_id text, op_day date)
returns text language sql stable set search_path='' as $$
 select case q.payload->>'type'
   when 'off' then 'Folga'
   when 'adjustment' then 'Folga de ajuste'
   when 'bank' then 'Banco de horas'
   when 'vacation' then 'Férias'
   when 'shift' then case
     when q.payload->>'shift'='G' and extract(dow from op_day) in (0,6) then 'Folga'
     when q.payload->>'shift'='G' then null
     when q.payload->>'cycle'='5x2'
       and extract(dow from op_day)::text in (q.payload->>'fixedDay',q.payload->>'extraDay') then 'Folga'
     when q.payload->>'cycle'='6x2' and mod(op_day-q.start_day,8)>=6 then 'Folga'
     when q.payload->>'cycle'='4x2' and mod(op_day-q.start_day,6)>=4 then 'Folga'
     when q.payload->>'cycle'='4x1' and mod(op_day-q.start_day,5)>=4 then 'Folga'
     when q.payload->>'cycle'='4x3' and mod(op_day-q.start_day,14) in (4,5,6,7,11,12,13) then 'Folga'
     end
   end
 from (
  select p.payload,case when p.payload->>'start' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then (p.payload->>'start')::date end as start_day
  from public.panel_schedule_public p
  where p.sector='envase' and p.payload->>'employeeId'=staff_id
    and p.payload->>'type' in ('shift','off','adjustment','bank','vacation','medical','training')
    and p.payload->>'start'<=op_day::text and p.payload->>'end'>=op_day::text
  order by (coalesce(p.payload->>'cycle','')='') desc,
    (coalesce(p.payload->>'teamSource','')='true') desc,p.published_at desc nulls last,p.id desc
  limit 1
 ) q;
$$;
revoke all on function public.panel_monitor_schedule_absence(text,date) from public,anon,authenticated;

create or replace function public.panel_monitor_month(target_month date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'))
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if target_month is null or extract(day from target_month)<>1 then raise exception 'Informe o primeiro dia do mês' using errcode='22023'; end if;
 return jsonb_build_object('catalog',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'area',area,'label',label) order by label,id),'[]') from public.panel_monitor_activities),
 'checks',coalesce((
  select jsonb_agg(jsonb_build_object('id',m.id,'day',m.day,'shift',m.shift,'leader',m.leader_name,'inspectorId',m.inspector,'inspector',m.inspector_name,
   'cleanId',m.clean_id,'clean',m.clean_name,'dryId',m.dry_id,'dry',m.dry_name,'receivedAt',m.received_at,'voidedAt',m.voided_at,'voidReason',m.voided_reason,'cleanTeam',m.clean_team,'dryTeam',m.dry_team,
   'absence',(select coalesce(jsonb_object_agg(k.staff_id, status.reason) filter(where status.reason is not null),'{}'::jsonb)
     from (select distinct p->>'id' as staff_id from jsonb_array_elements(
       coalesce(m.clean_team,jsonb_build_array(jsonb_build_object('id',m.clean_id))) ||
       coalesce(m.dry_team,jsonb_build_array(jsonb_build_object('id',m.dry_id)))
     ) p) k
     cross join lateral (select public.panel_monitor_schedule_absence(k.staff_id,m.day) as reason) status),
   'inspectorAbsence',(select public.panel_monitor_schedule_absence(s.registration,m.day)
     from public.panel_staff s where s.user_id=m.inspector and s.sector='envase' and s.shift=m.shift limit 1),
   'review',case when r.check_id is null then null else jsonb_build_object('timing',r.timing,'quality',r.quality,'followup',r.followup,'confirmed',r.confirmed_deviations) end,
   'answers',(select jsonb_agg(jsonb_build_object('activity',a.activity,'label',k.label,'area',k.area,'value',a.answer,'note',a.note,'at',a.inspected_at,'responsibleId',a.responsible_id,
    'responsibleName',(select p->>'name' from jsonb_array_elements(case k.area when 'limpa' then m.clean_team when 'seca' then m.dry_team else null end) p where p->>'id'=a.responsible_id limit 1),
    'double',a.answer=0 and coalesce(a.activity=any(r.confirmed_deviations),false) and exists(select 1 from public.panel_monitor_training t
     where t.registration=case when m.clean_team is not null then a.responsible_id
        else case k.area when 'limpa' then m.clean_id when 'seca' then m.dry_id end end
       and t.activity=a.activity and t.completed_at<=a.inspected_at)) order by a.inspected_at,a.activity)
    from public.panel_monitor_answers a join public.panel_monitor_activities k on k.id=a.activity where a.check_id=m.id)
  ) order by m.day,m.shift)
  from public.panel_monitor_checks m left join public.panel_monitor_review r on r.check_id=m.id
  where m.day>=target_month and m.day<(target_month+interval '1 month')::date and public.panel_monitor_lead(m.shift)
 ),'[]'));
end;
$$;

commit;
