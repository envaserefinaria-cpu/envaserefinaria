-- Priority and mandatory operation notice acknowledgement. Existing legacy rows retain their lifetime.
begin;
alter table public.panel_operation_dispatches add column if not exists operation_priority text check(operation_priority in ('comum','media','alta'));
alter table public.panel_notices add column if not exists operation_priority text check(operation_priority in ('comum','media','alta'));
alter table public.panel_notices add column if not exists operation_revision bigint not null default 0;
grant select(operation_priority,operation_revision) on public.panel_notices to authenticated;

-- A non-NULL infinity value goes through the established expiry-aware RLS path;
-- the old 24h-after-read rule applies only to legacy notices with NULL expiry.
create or replace function public.panel_operation_priority_expiry(priority_level text, sent_at timestamptz)
returns timestamptz language sql immutable strict set search_path=''
as $$ select case priority_level when 'comum' then sent_at+interval '72 hours' when 'media' then sent_at+interval '336 hours' when 'alta' then 'infinity'::timestamptz end $$;
revoke all on function public.panel_operation_priority_expiry(text,timestamptz) from public,anon,authenticated;

create or replace function public.panel_send_operation_notice_priority(target_sector text,audience text,target_shift text,target_users uuid[],message_subject text,message_body text,priority_level text,event_at timestamp without time zone default null)
returns integer language plpgsql security definer set search_path=''
as $$
declare sent integer; dispatch uuid; sent_at timestamptz:=now(); expiry timestamptz;
begin
 if auth.uid() is null or not exists(select 1 from public.panel_team_members where user_id=auth.uid() and role in ('coordinator','assistant','supervisor')
   and (role='coordinator' or sector=target_sector)) then raise exception 'Gestão do setor necessária' using errcode='42501'; end if;
 if target_sector is null or target_sector not in ('envase','refinaria') or audience is null or audience not in ('people','shift','all')
   or (audience='shift' and (target_shift is null or target_shift not in ('A','B','C','G')))
   or (audience='people' and coalesce(cardinality(target_users),0)=0) then
   raise exception 'Destinatários inválidos' using errcode='22023';
 end if;
 if priority_level is null or priority_level not in ('comum','media','alta') or message_subject is null or char_length(btrim(message_subject)) not between 1 and 100
   or message_body is null or char_length(btrim(message_body)) not between 1 and 2000 then
   raise exception 'Informe prioridade, assunto e mensagem válidos' using errcode='22023';
 end if;
 if event_at is not null and (not isfinite(event_at) or event_at<'1900-01-01' or event_at>='10000-01-01') then
   raise exception 'Data do compromisso inválida' using errcode='22023';
 end if;
 expiry:=public.panel_operation_priority_expiry(priority_level,sent_at);
 insert into public.panel_operation_dispatches(sector,audience,target_shift,subject,body,sender_id,appointment_at,created_at,operation_priority)
 values(target_sector,audience,case when audience='shift' then target_shift end,btrim(message_subject),btrim(message_body),auth.uid(),event_at,sent_at,priority_level) returning id into dispatch;
 insert into public.panel_notices(recipient_id,sender_id,kind,sector,subject,body,operation_dispatch_id,operation_recipient_name,operation_recipient_shift,expires_at,appointment_at,created_at,operation_priority)
 select r.user_id,auth.uid(),'operation',target_sector,btrim(message_subject),btrim(message_body),dispatch,r.name,r.shift,expiry,event_at,sent_at,priority_level
 from public.panel_operation_recipients(target_sector) r
 where audience='all' or (audience='shift' and r.shift=target_shift) or (audience='people' and r.user_id=any(target_users));
 get diagnostics sent=row_count;
 if sent=0 or (audience='people' and sent<>(select count(distinct v.id) from unnest(target_users) v(id))) then
   raise exception 'Destinatário fora da sua hierarquia ou sem conta ativa' using errcode='22023';
 end if;
 return sent;
end;
$$;
revoke all on function public.panel_send_operation_notice_priority(text,text,text,uuid[],text,text,text,timestamp without time zone) from public,anon,authenticated;
grant execute on function public.panel_send_operation_notice_priority(text,text,text,uuid[],text,text,text,timestamp without time zone) to authenticated;

create or replace function public.panel_operation_notice_edit_state(target_sector text, dispatch_id uuid)
returns jsonb language plpgsql stable security definer set search_path=''
as $$
declare
  team_role text;
  d public.panel_operation_dispatches%rowtype;
  active_n integer;
  expired_n integer;
begin
  if auth.uid() is null or target_sector is null or target_sector not in ('envase','refinaria') then
    raise exception 'Gestão do setor necessária' using errcode='42501';
  end if;
  team_role:=public.panel_team_context(target_sector)->>'role';
  if coalesce(team_role,'operator') not in ('coordinator','supervisor','assistant') then
    raise exception 'Gestão do setor necessária' using errcode='42501';
  end if;
  select x.* into d from public.panel_operation_dispatches x
    where x.id=dispatch_id and x.sector=target_sector and x.archived_at is null
      and (team_role='coordinator' or x.sender_id=auth.uid());
  if not found then raise exception 'Aviso indisponível para este perfil' using errcode='42501'; end if;
  select count(*) filter(where case when n.expires_at is not null then n.expires_at>now() else n.read_at is null or n.read_at>now()-interval '24 hours' end),
         count(*) filter(where case when n.expires_at is not null then n.expires_at<=now() else n.read_at is not null and n.read_at<=now()-interval '24 hours' end)
    into active_n,expired_n
    from public.panel_notices n where n.operation_dispatch_id=d.id;
  return jsonb_build_object('id',d.id,'subject',d.subject,'body',d.body,'appointment_at',d.appointment_at,
    'revision',d.management_revision,'operation_priority',d.operation_priority,'active_count',active_n,'expired_count',expired_n);
end;
$$;


create or replace function public.panel_manage_operation_notice_priority(
  target_sector text, dispatch_id uuid, expected_revision bigint, change_action text,
  message_subject text default null, message_body text default null,
  event_at timestamp without time zone default null, change_reason text default null, priority_level text default null
)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  team_role text;
  prior public.panel_operation_dispatches%rowtype;
  receipt_snapshot jsonb;
  new_revision bigint;
  affected integer;
  next_priority text;
  priority_changed boolean;
  content_changed boolean;
  same_subject text:=btrim(message_subject);
  same_body text:=btrim(message_body);
begin
  if auth.uid() is null or target_sector is null or target_sector not in ('envase','refinaria') then
    raise exception 'Gestão do setor necessária' using errcode='42501';
  end if;
  team_role:=public.panel_team_context(target_sector)->>'role';
  if coalesce(team_role,'operator') not in ('coordinator','supervisor','assistant') then
    raise exception 'Gestão do setor necessária' using errcode='42501';
  end if;
  if change_action is null or change_action not in ('edit','archive') or expected_revision is null or expected_revision<0 then
    raise exception 'Alteração inválida' using errcode='22023';
  end if;
  if priority_level is not null and priority_level not in ('comum','media','alta') then raise exception 'Prioridade inválida' using errcode='22023'; end if;
  if char_length(coalesce(change_reason,''))>300 then raise exception 'Motivo excede 300 caracteres' using errcode='22023'; end if;
  if change_action='edit' and (
    same_subject is null or char_length(same_subject) not between 1 and 100 or
    same_body is null or char_length(same_body) not between 1 and 2000 or
    (event_at is not null and (not isfinite(event_at) or event_at<'1900-01-01' or event_at>='10000-01-01'))
  ) then raise exception 'Assunto, mensagem ou data inválidos' using errcode='22023'; end if;
  select d.* into prior from public.panel_operation_dispatches d
    where d.id=dispatch_id and d.sector=target_sector and d.archived_at is null
      and (team_role='coordinator' or d.sender_id=auth.uid())
    for update;
  if not found then raise exception 'Aviso indisponível para este perfil' using errcode='42501'; end if;
  if prior.management_revision<>expected_revision then raise exception 'Aviso atualizado por outra sessão; reabra para editar' using errcode='40001'; end if;
  next_priority:=coalesce(priority_level,prior.operation_priority);
  priority_changed:=next_priority is distinct from prior.operation_priority;
  content_changed:=(prior.subject,prior.body,prior.appointment_at) is distinct from (same_subject,same_body,event_at);
  if change_action='edit' and not content_changed and not priority_changed then
    return jsonb_build_object('changed',false,'revision',prior.management_revision);
  end if;
  -- Lock recipient rows while recording original read confirmations.
  perform 1 from public.panel_notices n where n.operation_dispatch_id=prior.id for update;
  select coalesce(jsonb_agg(jsonb_build_object('notice_id',n.id,'read_at',n.read_at,'expires_at',n.expires_at,'operation_priority',n.operation_priority,'operation_revision',n.operation_revision) order by n.id),'[]'::jsonb)
    into receipt_snapshot from public.panel_notices n where n.operation_dispatch_id=prior.id;
  new_revision:=prior.management_revision+1;
  insert into public.panel_operation_notice_audit(dispatch_id,sector,actor_id,action,revision,reason,previous_dispatch,previous_receipts)
    values(prior.id,prior.sector,auth.uid(),change_action,new_revision,nullif(btrim(change_reason),''),
      jsonb_build_object('subject',prior.subject,'body',prior.body,'appointment_at',prior.appointment_at,
        'operation_priority',prior.operation_priority,'created_at',prior.created_at,'archived_at',prior.archived_at,'sender_id',prior.sender_id,'revision',prior.management_revision),receipt_snapshot);
  if change_action='archive' then
    update public.panel_operation_dispatches d set archived_at=now(),management_revision=new_revision where d.id=prior.id;
    update public.panel_notices n set expires_at=least(coalesce(n.expires_at,now()),now()),operation_revision=new_revision where n.operation_dispatch_id=prior.id;
  else
    update public.panel_operation_dispatches d set subject=same_subject,body=same_body,appointment_at=event_at,
      management_revision=new_revision,operation_priority=next_priority where d.id=prior.id;
    -- Existing duration/recipient set remain unchanged. Legacy notices without explicit expires_at
    -- preserve their original 24h post-read cutoff even if read_at becomes NULL for edited content.
    update public.panel_notices n set subject=same_subject,body=same_body,appointment_at=event_at,
      expires_at=case when priority_changed then public.panel_operation_priority_expiry(next_priority,prior.created_at)
                      when content_changed and n.expires_at is null and n.read_at is not null then n.read_at+interval '24 hours' else n.expires_at end,
      operation_priority=next_priority,operation_revision=new_revision,
      read_at=case when content_changed then null else n.read_at end
      where n.operation_dispatch_id=prior.id;
  end if;
  get diagnostics affected=row_count;
  return jsonb_build_object('changed',true,'revision',new_revision,'recipients',affected);
end;
$$;


-- Old callers retain exact previous send/edit API signatures and retention.
create or replace function public.panel_manage_operation_notice(
 target_sector text,dispatch_id uuid,expected_revision bigint,change_action text,message_subject text default null,message_body text default null,
 event_at timestamp without time zone default null,change_reason text default null)
returns jsonb language sql security invoker set search_path=''
as $$ select public.panel_manage_operation_notice_priority(target_sector,dispatch_id,expected_revision,change_action,message_subject,message_body,event_at,change_reason,null) $$;
revoke all on function public.panel_manage_operation_notice_priority(text,uuid,bigint,text,text,text,timestamp without time zone,text,text) from public,anon,authenticated;
grant execute on function public.panel_manage_operation_notice_priority(text,uuid,bigint,text,text,text,timestamp without time zone,text,text) to authenticated;

-- Reuse the existing permission-filtered result sets. Only append the operation priority.
create or replace function public.panel_operation_history_priority(target_sector text,before_created_at timestamptz default null,before_id uuid default null)
returns table(id uuid,subject text,body text,audience text,target_shift text,created_at timestamptz,recipients jsonb,operation_priority text)
language sql stable security definer set search_path=''
as $$
 select h.id,h.subject,h.body,h.audience,h.target_shift,h.created_at,h.recipients,d.operation_priority
 from public.panel_operation_history(target_sector,before_created_at,before_id) h
 left join public.panel_operation_dispatches d on d.id=h.id and d.sector=target_sector
 where auth.uid() is not null and target_sector in ('envase','refinaria');
$$;
create or replace function public.panel_management_calendar_priority(target_sector text,month_start date)
returns table(id uuid,kind text,subject text,body text,starts_on date,ends_on date,event_time text,operation_priority text)
language sql stable security definer set search_path=''
as $$
 select h.id,h.kind,h.subject,h.body,h.starts_on,h.ends_on,h.event_time,d.operation_priority
 from public.panel_management_calendar(target_sector,month_start) h
 left join public.panel_operation_dispatches d on h.kind='notice' and d.id=h.id and d.sector=target_sector
 where auth.uid() is not null and target_sector in ('envase','refinaria');
$$;
create or replace function public.panel_team_forwardable_priority(target_sector text)
returns table(id uuid,subject text,body text,appointment_at timestamp without time zone,operation_priority text)
language sql stable security definer set search_path=''
as $$
 select h.id,h.subject,h.body,h.appointment_at,n.operation_priority
 from public.panel_team_forwardable(target_sector) h
 left join public.panel_notices n on n.id=h.id and n.recipient_id=auth.uid() and n.sector=target_sector
 where auth.uid() is not null and target_sector in ('envase','refinaria');
$$;
revoke all on function public.panel_operation_history_priority(text,timestamptz,uuid),public.panel_management_calendar_priority(text,date),public.panel_team_forwardable_priority(text) from public,anon,authenticated;
grant execute on function public.panel_operation_history_priority(text,timestamptz,uuid),public.panel_management_calendar_priority(text,date),public.panel_team_forwardable_priority(text) to authenticated;

-- Security invoker uses the recipient-only RLS select/update policies; no manager can
-- confirm another recipient's reading, and an expired/withdrawn notice never creates a receipt.
create or replace function public.panel_confirm_operation_notice_read(target_notice uuid,expected_revision bigint)
returns jsonb language plpgsql security invoker set search_path=''
as $$
declare stamp timestamptz; current_revision bigint;
begin
 if auth.uid() is null or target_notice is null or expected_revision is null then
   raise exception 'Sessão e aviso necessários' using errcode='42501';
 end if;
 update public.panel_notices n set read_at=now()
 where n.id=target_notice and n.kind='operation' and n.read_at is null and n.operation_revision=expected_revision
 returning n.read_at into stamp;
 if found then return jsonb_build_object('status','confirmed','read_at',stamp); end if;
 select n.read_at,n.operation_revision into stamp,current_revision
 from public.panel_notices n where n.id=target_notice and n.kind='operation';
 if not found then return jsonb_build_object('status','unavailable'); end if;
 if stamp is not null then return jsonb_build_object('status','confirmed','read_at',stamp); end if;
 if current_revision<>expected_revision then return jsonb_build_object('status','stale'); end if;
 return jsonb_build_object('status','pending');
end;
$$;
revoke all on function public.panel_confirm_operation_notice_read(uuid,bigint) from public,anon,authenticated;
grant execute on function public.panel_confirm_operation_notice_read(uuid,bigint) to authenticated;
commit;
