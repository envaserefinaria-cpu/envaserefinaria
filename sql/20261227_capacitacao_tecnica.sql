-- Capacitação técnica: independente das notas de checklist, comportamento e treinamento.
-- Os eventos são imutáveis; uma nova avaliação substitui a visualização atual, sem apagar histórico.
begin;
create table public.panel_monitor_capacity_events (
 id uuid primary key,
 registration text not null references public.panel_staff(registration),
 competency_key text not null check(length(competency_key) between 1 and 300),
 competency_label text not null check(length(competency_label) between 1 and 500),
 competency_area text not null check(competency_area in ('limpa','seca','utilidades','geral')),
 event_kind text not null check(event_kind in ('assign','assess','remove')),
 level smallint,
 assessment_day date,
 evidence text check(length(coalesce(evidence,''))<=1000),
 assessor uuid not null,
 assessor_name text not null,
 recorded_at timestamptz not null default clock_timestamp(),
 check (
  (event_kind='assess' and level is not null and level between 1 and 4 and assessment_day is not null and nullif(btrim(evidence),'') is not null)
  or (event_kind in ('assign','remove') and level is null and assessment_day is null)
 )
);
alter table public.panel_monitor_capacity_events enable row level security;
revoke all on public.panel_monitor_capacity_events from public,anon,authenticated;
create index panel_monitor_capacity_latest_idx
 on public.panel_monitor_capacity_events(registration,competency_key,recorded_at desc,id desc);

-- Stable identity for checklist items; independent general topics use their normalized title.
create function public.panel_monitor_capacity_catalog()
returns table(key text,label text,area text) language sql stable security definer set search_path='' as $$
 select 'act:'||a.id, a.label, a.area from public.panel_monitor_activities a
 union all
 select 'topic:'||md5(title_key), min(topic), 'geral'
 from (
  select lower(btrim(t.title)) title_key,btrim(t.title) topic from public.panel_monitor_training_templates t where cardinality(t.activities)=0
  union all
  select lower(btrim(c.title)),btrim(c.title) from public.panel_monitor_courses c
   where not exists(select 1 from public.panel_monitor_course_activities a where a.course_id=c.id)
  union all
  select lower(btrim(p.title)),btrim(p.title) from public.panel_monitor_planned_courses p where cardinality(p.activities)=0 and p.status<>'cancelled'
 ) q where title_key<>''
 group by title_key
$$;
revoke all on function public.panel_monitor_capacity_catalog() from public,anon,authenticated;

create function public.panel_monitor_capacity_data()
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare allowed text[];
begin
 select coalesce(array_agg(s order by s),'{}'::text[]) into allowed from unnest(array['A','B','C']::text[]) s
 where coalesce(public.panel_monitor_lead(s),false);
 if auth.uid() is null or cardinality(allowed)=0 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 return (
  with roster as (
   select s.registration,s.full_name,s.shift,s.position,
    coalesce(l.full_name,r.contact_name,'Sem gestor cadastrado') manager
   from public.panel_staff s
   left join public.panel_roster_slots r on r.sector='envase' and r.slot=s.shift
   left join public.panel_staff l on l.registration=r.registration
   where s.sector='envase' and s.shift=any(allowed)
  ),
  latest as (
   select distinct on (e.registration,e.competency_key) e.*
   from public.panel_monitor_capacity_events e join roster r on r.registration=e.registration
   order by e.registration,e.competency_key,e.recorded_at desc,e.id desc
  ),
  expected as (
   select e.*,
    coalesce(c.status,case when h.completed_at is not null then 'legacy' else 'none' end) training,
    c.title training_title,case when c.status is not null then c.response_at else h.completed_at end training_date
   from latest e
   left join lateral (
    select p.status,c.title,p.response_at
    from public.panel_monitor_course_people p join public.panel_monitor_courses c on c.id=p.course_id
    where p.registration=e.registration and (
     (left(e.competency_key,4)='act:' and exists(select 1 from public.panel_monitor_course_activities a where a.course_id=c.id and a.activity=substr(e.competency_key,5)))
     or (left(e.competency_key,6)='topic:' and 'topic:'||md5(lower(btrim(c.title)))=e.competency_key
         and not exists(select 1 from public.panel_monitor_course_activities a where a.course_id=c.id))
    )
    order by case p.status when 'confirmed' then 0 when 'pending' then 1 else 2 end,p.response_at desc nulls last,c.sent_at desc limit 1
   ) c on true
   left join lateral (
    select max(t.completed_at) completed_at from public.panel_monitor_training t
    where left(e.competency_key,4)='act:' and t.registration=e.registration and t.activity=substr(e.competency_key,5)
   ) h on true
   where e.event_kind<>'remove'
  )
  select jsonb_build_object(
   'shifts',to_jsonb(allowed),
   'people', coalesce((select jsonb_agg(jsonb_build_object('registration',registration,'name',full_name,'shift',shift,'position',position,'manager',manager) order by full_name,registration) from roster),'[]'::jsonb),
   'catalog', coalesce((select jsonb_agg(jsonb_build_object('key',key,'label',label,'area',area) order by area,label,key) from public.panel_monitor_capacity_catalog()),'[]'::jsonb),
   'expected', coalesce((select jsonb_agg(jsonb_build_object(
    'registration',registration,'key',competency_key,'label',competency_label,'area',competency_area,'level',level,'assessmentDay',assessment_day,
    'evidence',evidence,'assessor',assessor_name,'recordedAt',recorded_at,'training',training,'trainingTitle',training_title,'trainingDate',training_date
   ) order by competency_label,registration) from expected),'[]'::jsonb)
  )
 );
end;
$$;

create function public.panel_monitor_capacity_write(
 request_id uuid,target_staff text,target_key text,save_action text,
 level_value integer default null,assessment_day date default null,evidence_text text default null
)
returns uuid language plpgsql security definer set search_path='' as $$
declare
 actor uuid:=auth.uid(); actor_name text; s public.panel_staff%rowtype; existing public.panel_monitor_capacity_events%rowtype;
 skill_label text; skill_area text; current_row public.panel_monitor_capacity_events%rowtype;
begin
 select * into s from public.panel_staff p where p.registration=target_staff and p.sector='envase' and p.shift in ('A','B','C');
 if actor is null or s.registration is null or not coalesce(public.panel_monitor_lead(s.shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 if request_id is null or length(coalesce(target_key,'')) not between 1 and 300 or save_action is null or save_action not in ('assign','assess','remove')
  or length(coalesce(evidence_text,''))>1000
  or (save_action='assess' and (level_value is null or level_value not between 1 and 4 or assessment_day is null or not isfinite(assessment_day)
      or assessment_day>(clock_timestamp() at time zone 'America/Campo_Grande')::date or nullif(btrim(evidence_text),'') is null))
  or (save_action<>'assess' and (level_value is not null or assessment_day is not null)) then
  raise exception 'Confira a competência, o nível, a evidência e a data' using errcode='22023';
 end if;
 select min(m.name) into actor_name from public.panel_team_members m where m.user_id=actor;
 if actor_name is null then raise exception 'Conta aprovada necessária' using errcode='42501'; end if;
 perform pg_advisory_xact_lock(hashtextextended(target_staff||chr(31)||target_key,0));
 select * into existing from public.panel_monitor_capacity_events e where e.id=request_id;
 if existing.id is not null then
  if existing.assessor<>actor or existing.registration<>target_staff or existing.competency_key<>target_key or existing.event_kind<>save_action
   or existing.level is distinct from level_value or existing.assessment_day is distinct from assessment_day or existing.evidence is distinct from nullif(btrim(evidence_text),'')
  then raise exception 'Solicitação já utilizada' using errcode='22023'; end if;
  return request_id;
 end if;
 select * into current_row from public.panel_monitor_capacity_events e where e.registration=target_staff and e.competency_key=target_key
 order by e.recorded_at desc,e.id desc limit 1;
 select c.label,c.area into skill_label,skill_area from public.panel_monitor_capacity_catalog() c where c.key=target_key;
 if skill_label is null and current_row.id is not null then
  skill_label:=current_row.competency_label; skill_area:=current_row.competency_area;
 end if;
 if skill_label is null then raise exception 'Competência inválida' using errcode='22023'; end if;
 if save_action='remove' and (current_row.id is null or current_row.event_kind='remove') then
  raise exception 'Competência não está na matriz' using errcode='22023';
 end if;
 if save_action='assign' and current_row.id is not null and current_row.event_kind<>'remove' then
  raise exception 'Competência já está na matriz' using errcode='22023';
 end if;
 insert into public.panel_monitor_capacity_events(id,registration,competency_key,competency_label,competency_area,event_kind,level,assessment_day,evidence,assessor,assessor_name)
 values(request_id,target_staff,target_key,skill_label,skill_area,save_action,level_value,assessment_day,nullif(btrim(evidence_text),''),actor,actor_name);
 return request_id;
end;
$$;

create function public.panel_monitor_capacity_history(target_staff text,target_key text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare staff_shift text;
begin
 select s.shift into staff_shift from public.panel_staff s where s.registration=target_staff and s.sector='envase' and s.shift in ('A','B','C');
 if auth.uid() is null or staff_shift is null or not coalesce(public.panel_monitor_lead(staff_shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 return coalesce((select jsonb_agg(jsonb_build_object('kind',e.event_kind,'level',e.level,'assessmentDay',e.assessment_day,
  'evidence',e.evidence,'assessor',e.assessor_name,'recordedAt',e.recorded_at) order by e.recorded_at desc,e.id desc)
  from public.panel_monitor_capacity_events e where e.registration=target_staff and e.competency_key=target_key),'[]'::jsonb);
end;
$$;
revoke all on function public.panel_monitor_capacity_data(),public.panel_monitor_capacity_write(uuid,text,text,text,integer,date,text),public.panel_monitor_capacity_history(text,text) from public,anon,authenticated;
grant execute on function public.panel_monitor_capacity_data(),public.panel_monitor_capacity_write(uuid,text,text,text,integer,date,text),public.panel_monitor_capacity_history(text,text) to authenticated;
notify pgrst,'reload schema';
commit;
