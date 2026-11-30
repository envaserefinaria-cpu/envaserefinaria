begin;

create table public.panel_web_push_devices (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references public.panel_profiles(user_id) on delete cascade,
 endpoint text not null unique,
 p256dh text not null,
 auth_key text not null
);

create table public.panel_web_push_jobs (
 id bigint generated always as identity primary key,
 device_id uuid not null references public.panel_web_push_devices(id) on delete cascade,
 notice_id uuid not null references public.panel_notices(id) on delete cascade,
 notice_time timestamptz not null default now(),
 available_at timestamptz not null default now(),
 attempts integer not null default 0,
 unique (device_id,notice_id)
);

create index panel_web_push_devices_user on public.panel_web_push_devices(user_id);
create index panel_web_push_jobs_pending on public.panel_web_push_jobs(available_at,id);
alter table public.panel_web_push_devices enable row level security;
alter table public.panel_web_push_jobs enable row level security;
revoke all on public.panel_web_push_devices,public.panel_web_push_jobs from public,anon,authenticated;

create function public.panel_web_push_register(push_endpoint text,push_p256dh text,push_auth text)
returns void language plpgsql security definer set search_path=''
as $$
declare actor uuid:=auth.uid();
begin
 if not exists(select 1 from public.panel_profiles p where p.user_id=actor and p.approved) then
  raise exception 'Conta aprovada necessária' using errcode='42501';
 end if;
 if push_endpoint is null or length(push_endpoint)>2048
  or push_endpoint !~ '^https://(fcm[.]googleapis[.]com|updates[.]push[.]services[.]mozilla[.]com|[a-zA-Z0-9-]+[.]push[.]apple[.]com)/[^[:space:]]+$'
  or push_p256dh is null or push_p256dh !~ '^[A-Za-z0-9_-]{87}$'
  or push_auth is null or push_auth !~ '^[A-Za-z0-9_-]{22}$' then
  raise exception 'Inscrição de notificações inválida' using errcode='22023';
 end if;
 insert into public.panel_web_push_devices as current_device(user_id,endpoint,p256dh,auth_key)
 values(actor,push_endpoint,push_p256dh,push_auth)
 on conflict (endpoint) do update set user_id=actor,p256dh=excluded.p256dh,auth_key=excluded.auth_key
 where current_device.user_id=actor
   or (current_device.p256dh=excluded.p256dh and current_device.auth_key=excluded.auth_key);
 if not found then raise exception 'Inscrição de notificações incompatível' using errcode='42501'; end if;
end;
$$;

create function public.panel_web_push_status(push_endpoint text)
returns boolean language sql stable security definer set search_path=''
as $$
 select exists(select 1 from public.panel_web_push_devices d where d.user_id=auth.uid() and d.endpoint=push_endpoint);
$$;

create function public.panel_web_push_remove(push_endpoint text)
returns void language sql security definer set search_path=''
as $$
 delete from public.panel_web_push_devices d where d.user_id=auth.uid() and d.endpoint=push_endpoint;
$$;

create function public.panel_web_push_enqueue()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
 insert into public.panel_web_push_jobs(device_id,notice_id)
 select d.id,new.id from public.panel_web_push_devices d where d.user_id=new.recipient_id
 on conflict do nothing;
 return new;
end;
$$;

create trigger panel_web_push_on_notice after insert on public.panel_notices
for each row execute function public.panel_web_push_enqueue();

create function public.panel_web_push_claim()
returns table(job_id bigint,device_id uuid,notice_id uuid,endpoint text,p256dh text,auth_key text,attempt integer)
language plpgsql security definer set search_path=''
as $$
begin
 delete from public.panel_web_push_jobs j using public.panel_notices n,public.panel_web_push_devices d
 where n.id=j.notice_id and d.id=j.device_id and (
  j.notice_time<now()-interval '1 hour' or (j.attempts>=4 and j.available_at<=now())
  or n.read_at is not null or n.expires_at<=now() or d.user_id<>n.recipient_id
  or not exists(select 1 from public.panel_profiles p where p.user_id=n.recipient_id and p.approved
    and (n.kind not in ('schedule','operation') or p.role='management' or p.sector=n.sector))
 );
 return query with pending as (
  select j.id from public.panel_web_push_jobs j where j.available_at<=now()
  order by j.available_at,j.id limit 25 for update skip locked
 ), claimed as (
  update public.panel_web_push_jobs j set available_at=now()+interval '3 minutes',attempts=j.attempts+1
  from pending where j.id=pending.id returning j.id,j.device_id,j.notice_id,j.attempts
 )
 select c.id,c.device_id,c.notice_id,d.endpoint,d.p256dh,d.auth_key,c.attempts
 from claimed c join public.panel_web_push_devices d on d.id=c.device_id;
end;
$$;

create function public.panel_web_push_finish(target_job bigint,target_attempt integer,outcome text)
returns void language plpgsql security definer set search_path=''
as $$
begin
 if outcome='gone' then
  delete from public.panel_web_push_devices d using public.panel_web_push_jobs j
  where d.id=j.device_id and j.id=target_job and j.attempts=target_attempt;
 elsif outcome='done' then
  delete from public.panel_web_push_jobs j where j.id=target_job and j.attempts=target_attempt;
 elsif outcome='retry' then
  update public.panel_web_push_jobs j set available_at=now()+make_interval(mins=>2*j.attempts)
  where j.id=target_job and j.attempts=target_attempt;
 else
  raise exception 'Resultado inválido' using errcode='22023';
 end if;
end;
$$;

revoke all on function public.panel_web_push_register(text,text,text),public.panel_web_push_status(text),
 public.panel_web_push_remove(text),public.panel_web_push_enqueue(),public.panel_web_push_claim(),
 public.panel_web_push_finish(bigint,integer,text) from public,anon,authenticated;
grant execute on function public.panel_web_push_register(text,text,text),public.panel_web_push_status(text),
 public.panel_web_push_remove(text) to authenticated;
grant execute on function public.panel_web_push_claim(),public.panel_web_push_finish(bigint,integer,text) to service_role;

commit;
