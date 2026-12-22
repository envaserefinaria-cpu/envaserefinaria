begin;
create table public.panel_monitor_training_templates(
 id uuid primary key default gen_random_uuid(),
 title text not null check(length(btrim(title)) between 1 and 150),
 activities text[] not null check(cardinality(activities) between 1 and 200),
 created_by uuid not null,
 created_at timestamptz not null default clock_timestamp(),
 unique(title,activities)
);
create table public.panel_monitor_planned_courses(
 id uuid primary key,
 title text not null check(length(btrim(title)) between 1 and 150),
 activities text[] not null check(cardinality(activities) between 1 and 200),
 shift text not null check(shift in ('A','B','C')),
 planned_at timestamptz not null,
 leader_id uuid not null,
 leader_name text not null,
 created_at timestamptz not null default clock_timestamp(),
 status text not null default 'scheduled' check(status in ('scheduled','closed','cancelled')),
 completed_at timestamptz,
 completed_by uuid,
 actual_course_id uuid unique references public.panel_monitor_courses(id)
);
create table public.panel_monitor_planned_people(
 plan_id uuid not null references public.panel_monitor_planned_courses(id),
 registration text not null references public.panel_staff(registration),
 person_name text not null,
 status text not null default 'scheduled' check(status in ('scheduled','present','absent')),
 notified_at timestamptz,
 notified_to uuid,
 seen_at timestamptz,
 seen_by uuid,
 primary key(plan_id,registration)
);
alter table public.panel_monitor_course_people add column notice_seen_at timestamptz,add column notice_seen_by uuid;
create table public.panel_monitor_training_notice_links(
 notice_id uuid primary key,
 course_id uuid references public.panel_monitor_courses(id),
 plan_id uuid references public.panel_monitor_planned_courses(id),
 registration text not null references public.panel_staff(registration),
 recipient uuid not null,
 check((course_id is null)<>(plan_id is null))
);
alter table public.panel_monitor_training_templates enable row level security;
alter table public.panel_monitor_planned_courses enable row level security;
alter table public.panel_monitor_planned_people enable row level security;
alter table public.panel_monitor_training_notice_links enable row level security;
revoke all on public.panel_monitor_training_templates,public.panel_monitor_planned_courses,public.panel_monitor_planned_people,public.panel_monitor_training_notice_links from public,anon,authenticated;
create index panel_monitor_planned_people_registration on public.panel_monitor_planned_people(registration);
create index panel_monitor_planned_courses_shift_date on public.panel_monitor_planned_courses(shift,planned_at);
create index panel_monitor_training_notice_course on public.panel_monitor_training_notice_links(course_id,registration);
create index panel_monitor_training_notice_plan on public.panel_monitor_training_notice_links(plan_id,registration);

-- Existing notices can be associated only when their recipient, title/body and send time uniquely match.
with candidates as (
 select p.course_id,p.registration,n.id notice_id,n.recipient_id,n.read_at,
 count(*) over(partition by p.course_id,p.registration) n_per_person,
 count(*) over(partition by n.id) n_per_notice
 from public.panel_monitor_course_people p
 join public.panel_monitor_courses c on c.id=p.course_id
 join public.panel_notices n on n.recipient_id=p.notified_to and n.kind='message'
  and n.subject='Confirmação de treinamento'
  and n.body='Você tem um treinamento aguardando confirmação: '||c.title||'. Abra Minha conta → Treinamentos para conferir as atividades e responder.'
  and p.notified_at is not null and abs(extract(epoch from n.created_at-p.notified_at))<=120
)
insert into public.panel_monitor_training_notice_links(notice_id,course_id,registration,recipient)
select notice_id,course_id,registration,recipient_id from candidates where n_per_person=1 and n_per_notice=1
on conflict do nothing;
update public.panel_monitor_course_people p set notice_seen_at=n.read_at,notice_seen_by=x.recipient
from public.panel_monitor_training_notice_links x join public.panel_notices n on n.id=x.notice_id
where p.course_id=x.course_id and p.registration=x.registration and n.read_at is not null
  and p.notice_seen_at is null;
update public.panel_monitor_course_people set notice_seen_at=coalesce(notice_seen_at,response_at),notice_seen_by=coalesce(notice_seen_by,response_by)
where response_at is not null;

create function public.panel_monitor_training_notice_read()
returns trigger language plpgsql security definer set search_path='' as $$
declare l public.panel_monitor_training_notice_links%rowtype;
begin
 if new.read_at is null or old.read_at is not null or new.recipient_id is null or auth.uid() is distinct from new.recipient_id then return new; end if;
 select * into l from public.panel_monitor_training_notice_links where notice_id=new.id and recipient=new.recipient_id;
 if l.course_id is not null then
  update public.panel_monitor_course_people set notice_seen_at=coalesce(notice_seen_at,new.read_at),notice_seen_by=coalesce(notice_seen_by,new.recipient_id)
  where course_id=l.course_id and registration=l.registration;
 elsif l.plan_id is not null then
  update public.panel_monitor_planned_people set seen_at=coalesce(seen_at,new.read_at),seen_by=coalesce(seen_by,new.recipient_id)
  where plan_id=l.plan_id and registration=l.registration;
 end if;
 return new;
end;
$$;
create trigger panel_monitor_training_notice_read after update of read_at on public.panel_notices for each row execute function public.panel_monitor_training_notice_read();

create function public.panel_monitor_course_seen_on_reply()
returns trigger language plpgsql set search_path='' as $$
begin
 if new.response_at is not null then
  new.notice_seen_at:=coalesce(old.notice_seen_at,new.response_at);new.notice_seen_by:=coalesce(old.notice_seen_by,new.response_by);
 end if;
 return new;
end;
$$;
create trigger panel_monitor_course_seen_on_reply before update of response_at on public.panel_monitor_course_people for each row execute function public.panel_monitor_course_seen_on_reply();

create or replace function public.panel_monitor_course_notice(target uuid,staff text)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.panel_monitor_courses%rowtype; p public.panel_monitor_course_people%rowtype; recipient uuid; notice uuid;
begin
 select * into c from public.panel_monitor_courses where id=target;
 if auth.uid() is null or c.id is null or not coalesce(public.panel_monitor_lead(c.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 select * into p from public.panel_monitor_course_people where course_id=target and registration=staff for update;
 if p.course_id is null or p.status<>'pending' then return false; end if;
 recipient:=public.panel_monitor_course_account(staff);
 if recipient is null then return false; end if;
 if p.notified_to=recipient and p.notified_at>now()-interval '10 minutes' then return true; end if;
 insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
 values(recipient,auth.uid(),'message',null,'Confirmação de treinamento',
 'Você tem um treinamento aguardando confirmação: '||c.title||'. Abra Minha conta → Treinamentos para conferir as atividades e responder.') returning id into notice;
 insert into public.panel_monitor_training_notice_links(notice_id,course_id,registration,recipient) values(notice,target,staff,recipient);
 update public.panel_monitor_course_people set notified_at=clock_timestamp(),notified_to=recipient where course_id=target and registration=staff;
 return true;
end;
$$;

create function public.panel_monitor_training_catalog()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce(public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'),false) then
  raise exception 'Gestão necessária' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('title',title,'activityIds',activities) order by lower(title),title,activities)
 from (select distinct title,activities from (
  select title,activities from public.panel_monitor_training_templates
  union all select c.title,array_agg(a.activity order by a.activity) from public.panel_monitor_courses c join public.panel_monitor_course_activities a on a.course_id=c.id group by c.id,c.title
  union all select title,activities from public.panel_monitor_planned_courses
 ) q) t),'[]'::jsonb);
end;
$$;

create function public.panel_monitor_training_template_save(training_title text,target_activities text[])
returns boolean language plpgsql security definer set search_path='' as $$
declare canonical text[];
begin
 if auth.uid() is null or not coalesce(public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'),false) then
  raise exception 'Gestão necessária' using errcode='42501'; end if;
 if length(coalesce(btrim(training_title),'')) not between 1 and 150 or coalesce(cardinality(target_activities),0) not between 1 and 200
  or (select count(*) from public.panel_monitor_activities where id=any(target_activities) and area in ('limpa','seca'))<>cardinality(target_activities)
 then raise exception 'Nome ou atividades inválidos' using errcode='22023'; end if;
 select array_agg(x order by x) into canonical from unnest(target_activities) x;
 insert into public.panel_monitor_training_templates(title,activities,created_by) values(btrim(training_title),canonical,auth.uid())
 on conflict(title,activities) do nothing;
 return true;
end;
$$;

create function public.panel_monitor_plan_notice(target uuid,staff text)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.panel_monitor_planned_courses%rowtype;p public.panel_monitor_planned_people%rowtype;recipient uuid;notice uuid;
begin
 select * into c from public.panel_monitor_planned_courses where id=target;
 if auth.uid() is null or c.id is null or not coalesce(public.panel_monitor_lead(c.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if c.status<>'scheduled' then return false; end if;
 select * into p from public.panel_monitor_planned_people where plan_id=target and registration=staff for update;
 if p.plan_id is null then return false; end if;
 recipient:=public.panel_monitor_course_account(staff);
 if recipient is null then return false; end if;
 if p.notified_to=recipient and p.notified_at>now()-interval '10 minutes' then return true; end if;
 insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
 values(recipient,auth.uid(),'message',null,'Treinamento programado',
  c.title||' · '||to_char(c.planned_at at time zone 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados) · Turno '||c.shift||'. Abra Minha conta → Treinamentos e confirme o recebimento. Isso não confirma sua presença.') returning id into notice;
 insert into public.panel_monitor_training_notice_links(notice_id,plan_id,registration,recipient) values(notice,target,staff,recipient);
 update public.panel_monitor_planned_people set notified_at=clock_timestamp(),notified_to=recipient where plan_id=target and registration=staff;
 return true;
end;
$$;

create function public.panel_monitor_plan_create(request_id uuid,target_shift text,course_title text,planned_at timestamptz,activities text[],staff_ids text[])
returns uuid language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid();creator text;staff text;canon text[];existing public.panel_monitor_planned_courses%rowtype;
begin
 if actor is null or target_shift is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501';end if;
 if request_id is null or length(coalesce(btrim(course_title),'')) not between 1 and 150 or planned_at is null or not isfinite(planned_at)
  or coalesce(cardinality(activities),0) not between 1 and 200 or coalesce(cardinality(staff_ids),0) not between 1 and 100
  or (select count(*) from public.panel_monitor_activities where id=any(activities) and area in ('limpa','seca'))<>cardinality(activities)
  or (select count(*) from public.panel_staff where registration=any(staff_ids) and sector='envase' and shift=target_shift)<>cardinality(staff_ids)
  or exists(select 1 from unnest(staff_ids) x where public.panel_monitor_course_account(x)=actor)
 then raise exception 'Confira nome, atividades, turno e colaboradores' using errcode='22023';end if;
 select array_agg(x order by x) into canon from unnest(activities) x;
 select * into existing from public.panel_monitor_planned_courses where id=request_id;
 if existing.id is not null then
   if existing.leader_id<>actor or existing.shift<>target_shift or existing.title<>btrim(course_title) or existing.planned_at<>planned_at or existing.activities<>canon
    or (select array_agg(p.registration order by p.registration) from public.panel_monitor_planned_people p where p.plan_id=request_id)
     is distinct from (select array_agg(x order by x) from unnest(staff_ids) x)
   then raise exception 'Solicitação já utilizada' using errcode='22023';end if;
   return request_id;
 end if;
 if planned_at<now() then raise exception 'Programe uma data e hora futuras' using errcode='22023';end if;
 select min(name) into creator from public.panel_team_members where user_id=actor;
 if creator is null then raise exception 'Conta aprovada necessária' using errcode='42501';end if;
 insert into public.panel_monitor_planned_courses(id,title,activities,shift,planned_at,leader_id,leader_name)
 values(request_id,btrim(course_title),canon,target_shift,planned_at,actor,creator);
 insert into public.panel_monitor_planned_people(plan_id,registration,person_name)
 select request_id,s.registration,s.full_name from public.panel_staff s where s.registration=any(staff_ids);
 foreach staff in array staff_ids loop perform public.panel_monitor_plan_notice(request_id,staff);end loop;
 return request_id;
end;
$$;

create function public.panel_monitor_plan_complete(target uuid,actual_at timestamptz,present_ids text[])
returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.panel_monitor_planned_courses%rowtype;actual uuid;canonical text[]; existing text[];
begin
 select * into c from public.panel_monitor_planned_courses where id=target for update;
 if auth.uid() is null or c.id is null or not coalesce(public.panel_monitor_lead(c.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501';end if;
 canonical:=coalesce((select array_agg(x order by x) from unnest(coalesce(present_ids,'{}')) x),'{}');
 if c.status='closed' then
  select coalesce(array_agg(registration order by registration),'{}') into existing from public.panel_monitor_planned_people where plan_id=target and status='present';
  if existing is distinct from canonical then raise exception 'Presença já finalizada' using errcode='22023';end if;
  return jsonb_build_object('id',c.id,'courseId',c.actual_course_id,'status','closed');
 end if;
 if c.status<>'scheduled' or now()<c.planned_at or actual_at is null or not isfinite(actual_at) or actual_at>now()
  or actual_at<c.planned_at-interval '12 hours'
  or (select count(*) from public.panel_monitor_planned_people where plan_id=target and registration=any(canonical))<>cardinality(canonical)
 then raise exception 'Aguarde o horário programado e confira a presença' using errcode='22023';end if;
 if cardinality(canonical)>0 then
  actual:=public.panel_monitor_course_create(gen_random_uuid(),c.shift,c.title,actual_at,c.activities,canonical);
 end if;
 update public.panel_monitor_planned_people set status=case when registration=any(canonical) then 'present' else 'absent' end where plan_id=target;
 update public.panel_monitor_planned_courses set status='closed',completed_at=clock_timestamp(),completed_by=auth.uid(),actual_course_id=actual where id=target;
 return jsonb_build_object('id',target,'courseId',actual,'status','closed');
end;
$$;

create function public.panel_monitor_plan_cancel(target uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.panel_monitor_planned_courses%rowtype; p record; recipient uuid;
begin
 select * into c from public.panel_monitor_planned_courses where id=target for update;
 if auth.uid() is null or c.id is null or not coalesce(public.panel_monitor_lead(c.shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501';end if;
 if c.status='cancelled' then return true; end if;
 if c.status<>'scheduled' then return false;end if;
 update public.panel_monitor_planned_courses set status='cancelled',completed_at=clock_timestamp(),completed_by=auth.uid() where id=target;
 for p in select registration from public.panel_monitor_planned_people where plan_id=target loop
 recipient:=public.panel_monitor_course_account(p.registration);
 if recipient is not null then
  insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body) values(recipient,auth.uid(),'message',null,'Treinamento cancelado',c.title||' · '||to_char(c.planned_at at time zone 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados). A programação foi cancelada pela Gestão.');
 end if;
 end loop;
 return true;
end;
$$;

create function public.panel_monitor_training_ack(target uuid,staff text,kind text)
returns timestamptz language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid();stamp timestamptz;
begin
 if actor is null or public.panel_monitor_course_account(staff) is distinct from actor then raise exception 'Somente o próprio colaborador pode confirmar o recebimento' using errcode='42501';end if;
 if kind='course' then
  update public.panel_monitor_course_people set notice_seen_at=coalesce(notice_seen_at,clock_timestamp()),notice_seen_by=coalesce(notice_seen_by,actor)
  where course_id=target and registration=staff returning notice_seen_at into stamp;
 elsif kind='plan' then
  update public.panel_monitor_planned_people set seen_at=coalesce(seen_at,clock_timestamp()),seen_by=coalesce(seen_by,actor)
  where plan_id=target and registration=staff returning seen_at into stamp;
 end if;
 if stamp is null then raise exception 'Aviso indisponível' using errcode='22023';end if;
 return stamp;
end;
$$;

create function public.panel_monitor_plan_list(target_shift text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or target_shift is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'shift',c.shift,'plannedAt',c.planned_at,'leader',c.leader_name,'status',c.status,'actualCourseId',c.actual_course_id,'activityIds',c.activities,
 'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_activities a where a.id=any(c.activities)),
 'people',(select jsonb_agg(jsonb_build_object('registration',p.registration,'name',p.person_name,'status',p.status,'seenAt',p.seen_at,'notifiedAt',p.notified_at,
 'linked',public.panel_monitor_course_account(p.registration) is not null,
 'pushEnabled',exists(select 1 from public.panel_web_push_devices d where d.user_id=public.panel_monitor_course_account(p.registration)),
 'absence',public.panel_monitor_schedule_absence(p.registration,(c.planned_at at time zone 'America/Campo_Grande')::date)) order by p.person_name) from public.panel_monitor_planned_people p where p.plan_id=c.id)) order by (c.status='scheduled') desc,c.planned_at desc)
 from public.panel_monitor_planned_courses c where c.shift=target_shift),'[]'::jsonb);
end;
$$;

create function public.panel_monitor_plan_mine()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'plannedAt',c.planned_at,'shift',c.shift,'leader',c.leader_name,'status',c.status,'personStatus',p.status,'registration',p.registration,'seenAt',p.seen_at,
 'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_activities a where a.id=any(c.activities)))
 order by (c.status='scheduled') desc,c.planned_at desc),'[]'::jsonb)
 from public.panel_monitor_planned_people p join public.panel_monitor_planned_courses c on c.id=p.plan_id where auth.uid() is not null and public.panel_monitor_course_account(p.registration)=auth.uid()
$$;

create or replace function public.panel_monitor_course_list(target_shift text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or target_shift is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then raise exception 'Gestão do turno necessária' using errcode='42501';end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'heldAt',c.held_at,'sentAt',c.sent_at,'leader',c.leader_name,
 'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_course_activities ca join public.panel_monitor_activities a on a.id=ca.activity where ca.course_id=c.id),
 'activityIds',(select array_agg(a.activity order by a.activity) from public.panel_monitor_course_activities a where a.course_id=c.id),
 'people',(select jsonb_agg(jsonb_build_object('registration',p.registration,'name',p.person_name,'status',p.status,'responseAt',p.response_at,'note',p.response_note,
  'seenAt',p.notice_seen_at,'linked',public.panel_monitor_course_account(p.registration) is not null,'notifiedAt',p.notified_at,
  'pushEnabled',exists(select 1 from public.panel_web_push_devices d where d.user_id=public.panel_monitor_course_account(p.registration))) order by p.person_name)
 from public.panel_monitor_course_people p where p.course_id=c.id)) order by c.sent_at desc)
 from public.panel_monitor_courses c where c.shift=target_shift),'[]'::jsonb);
end;
$$;

create or replace function public.panel_monitor_course_mine()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'heldAt',c.held_at,'leader',c.leader_name,'sentAt',c.sent_at,
  'status',p.status,'responseAt',p.response_at,'note',p.response_note,'registration',p.registration,'seenAt',p.notice_seen_at,
  'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_course_activities ca join public.panel_monitor_activities a on a.id=ca.activity where ca.course_id=c.id))
 order by (p.status='pending') desc,c.sent_at desc),'[]'::jsonb)
 from public.panel_monitor_course_people p join public.panel_monitor_courses c on c.id=p.course_id where auth.uid() is not null and public.panel_monitor_course_account(p.registration)=auth.uid();
$$;

revoke all on function public.panel_monitor_training_notice_read(),public.panel_monitor_course_seen_on_reply(),public.panel_monitor_training_catalog(),
 public.panel_monitor_training_template_save(text,text[]),public.panel_monitor_plan_notice(uuid,text),public.panel_monitor_plan_create(uuid,text,text,timestamptz,text[],text[]),
 public.panel_monitor_plan_complete(uuid,timestamptz,text[]),public.panel_monitor_plan_cancel(uuid),public.panel_monitor_training_ack(uuid,text,text),public.panel_monitor_plan_list(text),public.panel_monitor_plan_mine()
 from public,anon,authenticated;
grant execute on function public.panel_monitor_training_catalog(),public.panel_monitor_training_template_save(text,text[]),
 public.panel_monitor_plan_notice(uuid,text),public.panel_monitor_plan_create(uuid,text,text,timestamptz,text[],text[]),
 public.panel_monitor_plan_complete(uuid,timestamptz,text[]),public.panel_monitor_plan_cancel(uuid),public.panel_monitor_training_ack(uuid,text,text),public.panel_monitor_plan_list(text),public.panel_monitor_plan_mine()
 to authenticated;
notify pgrst,'reload schema';
commit;
