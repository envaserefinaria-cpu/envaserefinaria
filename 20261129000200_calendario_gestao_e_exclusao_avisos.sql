begin;

alter table public.panel_operation_dispatches add column archived_at timestamptz;

create function public.panel_archive_operation_notice(target_sector text, dispatch_id uuid)
returns boolean language plpgsql security definer set search_path=''
as $$
declare team_role text:=public.panel_team_context(target_sector)->>'role';
begin
 if coalesce(team_role,'operator') not in ('coordinator','supervisor','assistant') then
  raise exception 'Gestão do setor necessária' using errcode='42501';
 end if;
 update public.panel_operation_dispatches d set archived_at=now()
 where d.id=dispatch_id and d.sector=target_sector and d.archived_at is null
  and d.created_at < now()-interval '168 hours'
  and (team_role='coordinator' or d.sender_id=auth.uid());
 if not found then return false; end if;
 update public.panel_notices n set expires_at=now()
 where n.operation_dispatch_id=dispatch_id and (n.expires_at is null or n.expires_at>now());
 return true;
end;
$$;

create function public.panel_management_calendar(target_sector text, month_start date)
returns table(id uuid,kind text,subject text,body text,starts_on date,ends_on date,event_time text)
language plpgsql stable security definer set search_path=''
as $$
declare
 team_role text:=public.panel_team_context(target_sector)->>'role';
 next_month date;
begin
 if coalesce(team_role,'operator') not in ('coordinator','supervisor','assistant') then
  raise exception 'Gestão do setor necessária' using errcode='42501';
 end if;
 if month_start is null or not isfinite(month_start) or extract(day from month_start)<>1 then
  raise exception 'Mês inválido' using errcode='22023';
 end if;
 next_month:=(month_start+interval '1 month')::date;
 return query
 with items as (
  select d.id,'notice'::text kind,d.subject,d.body,x.local_at::date starts_on,x.local_at::date ends_on,to_char(x.local_at,'HH24:MI') event_time
  from public.panel_operation_dispatches d
  cross join lateral (select coalesce(d.appointment_at,d.created_at at time zone 'America/Sao_Paulo') local_at) x
  where d.sector=target_sector and d.archived_at is null and (team_role='coordinator' or d.sender_id=auth.uid())
  union all
  select p.id,'meeting',p.subject,p.body,x.local_at::date,x.local_at::date,to_char(x.local_at,'HH24:MI')
  from public.panel_leadership_posts p
  cross join lateral (select p.meeting_at at time zone 'America/Sao_Paulo' local_at) x
  where p.sector=target_sector and p.kind='meeting'
  union all
  select s.id,'schedule',s.payload->>'title',coalesce(s.payload->>'details',''),
   case when pg_input_is_valid(s.payload->>'start','date') then (s.payload->>'start')::date end,
   case when pg_input_is_valid(s.payload->>'end','date') then (s.payload->>'end')::date end,
   nullif(s.payload->>'time','')
  from public.panel_schedule_public s
  where s.sector=target_sector and s.payload->>'type'='event'
 )
 select i.id,i.kind,i.subject,i.body,i.starts_on,i.ends_on,i.event_time from items i
 where i.starts_on<next_month and i.ends_on>=month_start
 order by i.starts_on,i.event_time nulls last,i.subject,i.id;
end;
$$;

create or replace function public.panel_operation_history(target_sector text,before_created_at timestamptz default null,before_id uuid default null)
returns table(id uuid,subject text,body text,audience text,target_shift text,created_at timestamptz,recipients jsonb)
language plpgsql stable security definer set search_path=''
as $$
declare team jsonb:=public.panel_team_context(target_sector);
begin
 if coalesce(team->>'role','operator') not in ('coordinator','assistant','supervisor') then
   raise exception 'Gestão necessária' using errcode='42501';
 end if;
 return query with page as (
   select d.* from public.panel_operation_dispatches d where d.sector=target_sector and d.archived_at is null
     and (team->>'role'='coordinator' or d.sender_id=auth.uid())
     and (before_created_at is null or (d.created_at,d.id)<(before_created_at,before_id))
   order by d.created_at desc,d.id desc limit 11
 )
 select p.id,p.subject,p.body,p.audience,p.target_shift,p.created_at,
   coalesce(jsonb_agg(jsonb_build_object('name',coalesce(n.operation_recipient_name,'Colaborador'),
     'shift',n.operation_recipient_shift,'read_at',n.read_at) order by n.operation_recipient_name,n.id)
     filter (where n.id is not null),'[]'::jsonb)
 from page p left join public.panel_notices n on n.operation_dispatch_id=p.id
 group by p.id,p.subject,p.body,p.audience,p.target_shift,p.created_at order by p.created_at desc,p.id desc;
end;
$$;

create or replace function public.panel_operation_agenda(target_sector text,month_start date)
returns table(id uuid,subject text,body text,appointment_at timestamp without time zone)
language plpgsql stable security definer set search_path=''
as $$
declare team jsonb:=public.panel_team_context(target_sector);
begin
 if coalesce(team->>'role','operator') not in ('coordinator','assistant','supervisor') then
   raise exception 'Gestão necessária' using errcode='42501';
 end if;
 if month_start is null or not isfinite(month_start) or extract(day from month_start)<>1 then
   raise exception 'Mês inválido' using errcode='22023';
 end if;
 return query select d.id,d.subject,d.body,d.appointment_at
 from public.panel_operation_dispatches d
 where d.sector=target_sector and d.archived_at is null
   and d.appointment_at>=month_start and d.appointment_at<month_start+interval '1 month'
   and (team->>'role'='coordinator' or d.sender_id=auth.uid())
 order by d.appointment_at,d.id;
end;
$$;

revoke all on function public.panel_archive_operation_notice(text,uuid),
 public.panel_management_calendar(text,date) from public,anon,authenticated;
grant execute on function public.panel_archive_operation_notice(text,uuid),
 public.panel_management_calendar(text,date) to authenticated;

commit;
