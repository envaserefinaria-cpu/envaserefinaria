-- Edit and withdraw operation notices, without physical record deletion.
-- Uses existing sender/sector/coordinator authorization and recipient set.
begin;

alter table public.panel_operation_dispatches
  add column if not exists management_revision bigint not null default 0;
create table if not exists public.panel_operation_notice_audit (
  id uuid primary key default gen_random_uuid(),
  dispatch_id uuid not null,
  sector text not null check (sector in ('envase','refinaria')),
  actor_id uuid not null,
  action text not null check (action in ('edit','archive')),
  revision bigint not null,
  changed_at timestamptz not null default now(),
  reason text,
  previous_dispatch jsonb not null,
  previous_receipts jsonb not null,
  unique(dispatch_id,revision)
);
alter table public.panel_operation_notice_audit enable row level security;
revoke all on table public.panel_operation_notice_audit from public, anon, authenticated;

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
    'revision',d.management_revision,'active_count',active_n,'expired_count',expired_n);
end;
$$;

create or replace function public.panel_manage_operation_notice(
  target_sector text, dispatch_id uuid, expected_revision bigint, change_action text,
  message_subject text default null, message_body text default null,
  event_at timestamp without time zone default null, change_reason text default null
)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  team_role text;
  prior public.panel_operation_dispatches%rowtype;
  receipt_snapshot jsonb;
  new_revision bigint;
  affected integer;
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
  if change_action='edit' and (prior.subject,prior.body,prior.appointment_at) is not distinct from (same_subject,same_body,event_at) then
    return jsonb_build_object('changed',false,'revision',prior.management_revision);
  end if;
  -- Lock recipient rows while recording original read confirmations.
  perform 1 from public.panel_notices n where n.operation_dispatch_id=prior.id for update;
  select coalesce(jsonb_agg(jsonb_build_object('notice_id',n.id,'read_at',n.read_at,'expires_at',n.expires_at) order by n.id),'[]'::jsonb)
    into receipt_snapshot from public.panel_notices n where n.operation_dispatch_id=prior.id;
  new_revision:=prior.management_revision+1;
  insert into public.panel_operation_notice_audit(dispatch_id,sector,actor_id,action,revision,reason,previous_dispatch,previous_receipts)
    values(prior.id,prior.sector,auth.uid(),change_action,new_revision,nullif(btrim(change_reason),''),
      jsonb_build_object('subject',prior.subject,'body',prior.body,'appointment_at',prior.appointment_at,
        'created_at',prior.created_at,'archived_at',prior.archived_at,'sender_id',prior.sender_id,'revision',prior.management_revision),receipt_snapshot);
  if change_action='archive' then
    update public.panel_operation_dispatches d set archived_at=now(),management_revision=new_revision where d.id=prior.id;
    update public.panel_notices n set expires_at=least(coalesce(n.expires_at,now()),now()) where n.operation_dispatch_id=prior.id;
  else
    update public.panel_operation_dispatches d set subject=same_subject,body=same_body,appointment_at=event_at,
      management_revision=new_revision where d.id=prior.id;
    -- Existing duration/recipient set remain unchanged. Legacy notices without explicit expires_at
    -- preserve their original 24h post-read cutoff even if read_at becomes NULL for edited content.
    update public.panel_notices n set subject=same_subject,body=same_body,appointment_at=event_at,
      expires_at=case when n.expires_at is null and n.read_at is not null then n.read_at+interval '24 hours' else n.expires_at end,
      read_at=null
      where n.operation_dispatch_id=prior.id;
  end if;
  get diagnostics affected=row_count;
  return jsonb_build_object('changed',true,'revision',new_revision,'recipients',affected);
end;
$$;
revoke all on function public.panel_operation_notice_edit_state(text,uuid) from public,anon,authenticated;
grant execute on function public.panel_operation_notice_edit_state(text,uuid) to authenticated;
revoke all on function public.panel_manage_operation_notice(text,uuid,bigint,text,text,text,timestamp without time zone,text) from public,anon,authenticated;
grant execute on function public.panel_manage_operation_notice(text,uuid,bigint,text,text,text,timestamp without time zone,text) to authenticated;
commit;
