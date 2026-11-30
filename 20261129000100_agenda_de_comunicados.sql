begin;

alter table public.panel_operation_dispatches add column appointment_at timestamp without time zone;
alter table public.panel_notices add column appointment_at timestamp without time zone;
grant select (appointment_at) on public.panel_notices to authenticated;
create index panel_operation_dispatches_agenda on public.panel_operation_dispatches(sector,appointment_at)
 where appointment_at is not null;

create or replace function public.panel_send_operation_notice(target_sector text,audience text,target_shift text,target_users uuid[],message_subject text,message_body text, duration_hours integer,event_at timestamp without time zone)
returns integer language plpgsql security definer set search_path=''
as $$
declare sent integer; dispatch uuid; expiry timestamptz;
begin
 if not exists(select 1 from public.panel_team_members where user_id=auth.uid() and role in ('coordinator','assistant','supervisor')
   and (role='coordinator' or sector=target_sector)) then raise exception 'Gestão do setor necessária' using errcode='42501'; end if;
 if target_sector is null or target_sector not in ('envase','refinaria') or audience is null or audience not in ('people','shift','all')
   or (audience='shift' and (target_shift is null or target_shift not in ('A','B','C','G')))
   or (audience='people' and coalesce(cardinality(target_users),0)=0) then
   raise exception 'Destinatários inválidos' using errcode='22023';
 end if;
 if duration_hours is null or duration_hours not between 1 and 720 then
   raise exception 'Informe uma duração de 1 a 720 horas' using errcode='22023';
 end if;
 if event_at is not null and (not isfinite(event_at) or event_at<'1900-01-01' or event_at>='10000-01-01') then
   raise exception 'Data do compromisso inválida' using errcode='22023';
 end if;
 expiry:=now()+make_interval(hours=>duration_hours);
 insert into public.panel_operation_dispatches(sector,audience,target_shift,subject,body,sender_id,appointment_at)
 values(target_sector,audience,case when audience='shift' then target_shift end,btrim(message_subject),btrim(message_body),auth.uid(),event_at) returning id into dispatch;
 insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body,operation_dispatch_id,operation_recipient_name,operation_recipient_shift,expires_at,appointment_at)
 select r.user_id,auth.uid(),'operation',target_sector,btrim(message_subject),btrim(message_body),dispatch,r.name,r.shift,expiry,event_at
 from public.panel_operation_recipients(target_sector) r
 where audience='all' or (audience='shift' and r.shift=target_shift) or (audience='people' and r.user_id=any(target_users));
 get diagnostics sent=row_count;
 if sent=0 or (audience='people' and sent<>(select count(distinct v.id) from unnest(target_users) v(id))) then
   raise exception 'Destinatário fora da sua hierarquia ou sem conta ativa' using errcode='22023';
 end if;
 return sent;
end;
$$;


create or replace function public.panel_send_operation_notice(
 target_sector text,audience text,target_shift text,target_users uuid[],
 message_subject text,message_body text,duration_hours integer
)
returns integer language sql security invoker set search_path=''
as $$
 select public.panel_send_operation_notice(target_sector,audience,target_shift,target_users,message_subject,message_body,duration_hours,null);
$$;

create function public.panel_operation_agenda(target_sector text,month_start date)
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
 where d.sector=target_sector
   and d.appointment_at>=month_start and d.appointment_at<month_start+interval '1 month'
   and (team->>'role'='coordinator' or d.sender_id=auth.uid())
 order by d.appointment_at,d.id;
end;
$$;

revoke all on function public.panel_send_operation_notice(text,text,text,uuid[],text,text,integer,timestamp without time zone),
 public.panel_operation_agenda(text,date) from public,anon,authenticated;
grant execute on function public.panel_send_operation_notice(text,text,text,uuid[],text,text,integer,timestamp without time zone),
 public.panel_operation_agenda(text,date) to authenticated;

drop function public.panel_team_forwardable(text);
create function public.panel_team_forwardable(target_sector text)
returns table(id uuid,subject text,body text,appointment_at timestamp without time zone)
language sql stable security definer set search_path=''
as $$
 select n.id,n.subject,n.body,n.appointment_at from public.panel_notices n
 where n.recipient_id=auth.uid() and n.sector=target_sector and n.operation_dispatch_id is not null
   and (case when expires_at is not null then expires_at>now() else read_at is null or read_at>now()-interval '24 hours' end)
   and public.panel_team_context(target_sector)->>'role' in ('supervisor','assistant')
 order by n.created_at desc,n.id desc limit 25;
$$;
revoke all on function public.panel_team_forwardable(text) from public,anon,authenticated;
grant execute on function public.panel_team_forwardable(text) to authenticated;

commit;
