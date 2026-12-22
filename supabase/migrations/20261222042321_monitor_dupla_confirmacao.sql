begin;
-- Separate immutable course/participant history. Existing scoring records remain untouched.
create table public.panel_monitor_courses (
 id uuid primary key,
 title text not null check(length(btrim(title)) between 1 and 150),
 shift text not null check(shift in ('A','B','C')),
 held_at timestamptz not null,
 leader_id uuid not null,
 leader_name text not null,
 sent_at timestamptz not null default clock_timestamp()
);
create table public.panel_monitor_course_activities (
 course_id uuid not null references public.panel_monitor_courses(id),
 activity text not null references public.panel_monitor_activities(id),
 primary key(course_id,activity)
);
create table public.panel_monitor_course_people (
 course_id uuid not null references public.panel_monitor_courses(id),
 registration text not null references public.panel_staff(registration),
 person_name text not null,
 status text not null default 'pending' check(status in ('pending','confirmed','contested')),
 response_at timestamptz,
 response_by uuid,
 response_note text,
 notified_at timestamptz,
 notified_to uuid,
 primary key(course_id,registration),
 check ((status='pending' and response_at is null and response_by is null) or
        (status<>'pending' and response_at is not null and response_by is not null)),
 check(response_note is null or length(response_note)<=1000)
);
alter table public.panel_monitor_courses enable row level security;
alter table public.panel_monitor_course_activities enable row level security;
alter table public.panel_monitor_course_people enable row level security;
revoke all on public.panel_monitor_courses,public.panel_monitor_course_activities,public.panel_monitor_course_people from public,anon,authenticated;
create index panel_monitor_course_person_registration on public.panel_monitor_course_people(registration,status);
-- Require a unique approved, explicitly linked portal identity; never infer identity from names.
create function public.panel_monitor_course_account(staff text)
returns uuid language sql stable security definer set search_path='' as $$
 select case when count(distinct m.user_id)=1 then min(m.user_id::text)::uuid end
 from public.panel_team_members m where m.registration=staff and (m.sector='envase' or m.role='coordinator');
$$;

-- Only scoped, previously created participation may send a private notice.
create function public.panel_monitor_course_notice(target uuid,staff text)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.panel_monitor_courses%rowtype; p public.panel_monitor_course_people%rowtype; recipient uuid;
begin
 select * into c from public.panel_monitor_courses where id=target;
 if auth.uid() is null or c.id is null or not coalesce(public.panel_monitor_lead(c.shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 select * into p from public.panel_monitor_course_people where course_id=target and registration=staff for update;
 if p.course_id is null or p.status<>'pending' then return false; end if;
 recipient:=public.panel_monitor_course_account(staff);
 if recipient is null then return false; end if;
 if p.notified_to=recipient and p.notified_at>now()-interval '10 minutes' then return true; end if;
 insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
 values(recipient,auth.uid(),'message',null,'Confirmação de treinamento',
  'Você tem um treinamento aguardando confirmação: '||c.title||'. Abra Minha conta → Treinamentos para conferir as atividades e responder.');
 update public.panel_monitor_course_people set notified_at=clock_timestamp(),notified_to=recipient
 where course_id=target and registration=staff;
 return true;
end;
$$;

create function public.panel_monitor_course_create(request_id uuid,target_shift text,course_title text,done_at timestamptz,activities text[],staff_ids text[])
returns uuid language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); creator text; c public.panel_monitor_courses%rowtype; staff text;
begin
 if actor is null or target_shift is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if request_id is null or length(coalesce(btrim(course_title),'')) not between 1 and 150 or done_at is null
  or not isfinite(done_at) or done_at>now()
  or coalesce(cardinality(activities),0) not between 1 and 200 or coalesce(cardinality(staff_ids),0) not between 1 and 100
  or (select count(*) from public.panel_monitor_activities where id=any(activities) and area in ('limpa','seca'))<>cardinality(activities)
  or (select count(*) from public.panel_staff where registration=any(staff_ids) and sector='envase' and shift=target_shift)<>cardinality(staff_ids)
  or exists(select 1 from unnest(staff_ids) x where public.panel_monitor_course_account(x)=actor)
 then raise exception 'Confira o nome, a data, as atividades e os participantes' using errcode='22023'; end if;
 select min(name) into creator from public.panel_team_members where user_id=actor;
 if creator is null then raise exception 'Conta aprovada necessária' using errcode='42501'; end if;
 insert into public.panel_monitor_courses(id,title,shift,held_at,leader_id,leader_name)
 values(request_id,btrim(course_title),target_shift,done_at,actor,creator) on conflict(id) do nothing;
 if not found then
  select * into c from public.panel_monitor_courses where id=request_id;
  if c.leader_id<>actor or c.shift<>target_shift or c.title<>btrim(course_title) or c.held_at<>done_at
    or (select array_agg(a.activity order by a.activity) from public.panel_monitor_course_activities a where course_id=request_id)
       is distinct from (select array_agg(x order by x) from unnest(activities) x)
    or (select array_agg(p.registration order by p.registration) from public.panel_monitor_course_people p where course_id=request_id)
       is distinct from (select array_agg(x order by x) from unnest(staff_ids) x)
  then raise exception 'Solicitação já utilizada' using errcode='22023'; end if;
  return request_id;
 end if;
 insert into public.panel_monitor_course_activities(course_id,activity) select request_id,x from unnest(activities) x;
 insert into public.panel_monitor_course_people(course_id,registration,person_name)
 select request_id,s.registration,s.full_name from public.panel_staff s where s.registration=any(staff_ids);
 foreach staff in array staff_ids loop
  perform public.panel_monitor_course_notice(request_id,staff);
 end loop;
 return request_id;
end;
$$;

create function public.panel_monitor_course_list(target_shift text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'heldAt',c.held_at,'sentAt',c.sent_at,'leader',c.leader_name,
  'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_course_activities ca join public.panel_monitor_activities a on a.id=ca.activity where ca.course_id=c.id),
  'people',(select jsonb_agg(jsonb_build_object('registration',p.registration,'name',p.person_name,'status',p.status,'responseAt',p.response_at,'note',p.response_note,
   'linked',public.panel_monitor_course_account(p.registration) is not null,'notifiedAt',p.notified_at) order by p.person_name)
   from public.panel_monitor_course_people p where p.course_id=c.id)) order by c.sent_at desc)
  from public.panel_monitor_courses c where c.shift=target_shift),'[]'::jsonb);
end;
$$;

-- Recipient can read their own course record even after the notice expires.
create function public.panel_monitor_course_mine()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'title',c.title,'heldAt',c.held_at,'leader',c.leader_name,'sentAt',c.sent_at,
  'status',p.status,'responseAt',p.response_at,'note',p.response_note,'registration',p.registration,
  'activities',(select jsonb_agg(a.label order by a.label) from public.panel_monitor_course_activities ca join public.panel_monitor_activities a on a.id=ca.activity where ca.course_id=c.id))
  order by (p.status='pending') desc,c.sent_at desc),'[]'::jsonb)
 from public.panel_monitor_course_people p join public.panel_monitor_courses c on c.id=p.course_id
 where auth.uid() is not null and public.panel_monitor_course_account(p.registration)=auth.uid();
$$;

create function public.panel_monitor_course_reply(target uuid,staff text,answer text,reason text default null)
returns text language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); c public.panel_monitor_courses%rowtype; p public.panel_monitor_course_people%rowtype; stamp timestamptz:=clock_timestamp();
begin
 if actor is null or public.panel_monitor_course_account(staff) is distinct from actor then
  raise exception 'Somente o próprio colaborador pode confirmar' using errcode='42501'; end if;
 select * into c from public.panel_monitor_courses where id=target;
 select * into p from public.panel_monitor_course_people where course_id=target and registration=staff for update;
 if p.course_id is null or c.id is null or c.leader_id=actor then
  raise exception 'Confirmação individual indisponível' using errcode='42501'; end if;
 if answer is null or answer not in ('confirmed','contested') or length(coalesce(reason,''))>1000
  or (answer='contested' and nullif(btrim(reason),'') is null) then
  raise exception 'Resposta inválida' using errcode='22023'; end if;
 if p.status=answer then return p.status; end if;
 if p.status<>'pending' then raise exception 'Resposta já registrada' using errcode='22023'; end if;
 update public.panel_monitor_course_people set status=answer,response_at=stamp,response_by=actor,response_note=nullif(btrim(reason),'')
 where course_id=target and registration=staff;
 -- Scoring uses validation timestamp, never the earlier class date. Old records stay intact.
 if answer='confirmed' then
  insert into public.panel_monitor_training(registration,activity,completed_at,enrolled_by)
  select staff,a.activity,stamp,c.leader_id from public.panel_monitor_course_activities a where a.course_id=target
  on conflict(registration,activity,completed_at) do nothing;
 end if;
 return answer;
end;
$$;

revoke all on function public.panel_monitor_course_account(text),public.panel_monitor_course_notice(uuid,text),
 public.panel_monitor_course_create(uuid,text,text,timestamptz,text[],text[]),public.panel_monitor_course_list(text),
 public.panel_monitor_course_mine(),public.panel_monitor_course_reply(uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.panel_monitor_course_notice(uuid,text),
 public.panel_monitor_course_create(uuid,text,text,timestamptz,text[],text[]),public.panel_monitor_course_list(text),
 public.panel_monitor_course_mine(),public.panel_monitor_course_reply(uuid,text,text,text) to authenticated;
-- The previous direct-writing endpoints must not bypass the new double-check.
revoke execute on function public.panel_monitor_train(text,text,timestamptz),public.panel_monitor_train_group(text,text[],text,timestamptz) from public,anon,authenticated;
commit;
