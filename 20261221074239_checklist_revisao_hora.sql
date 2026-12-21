begin;
create table public.panel_monitor_hour_decisions(
 id bigint generated always as identity primary key,
 report_id bigint not null references public.panel_monitor_stage_reports(id),
 item_key text not null,
 decision text not null check(decision in ('apply','waive')),
 decided_by uuid not null,
 decided_at timestamptz not null default clock_timestamp()
);
alter table public.panel_monitor_hour_decisions enable row level security;
revoke all on public.panel_monitor_hour_decisions from public,anon,authenticated;
create index panel_monitor_hour_decisions_latest on public.panel_monitor_hour_decisions(report_id,item_key,id desc);

-- These activities are eligible for activity-specific training, but not part of the closing questionnaire.
insert into public.panel_monitor_activities(id,area,label) values
 ('hora|pre','limpa','Hora a hora · Preforma (bags)'),
 ('hora|tam','limpa','Hora a hora · Tampas (caixas)'),
 ('hora|rot','limpa','Hora a hora · Rótulos'),
 ('hora|cx','seca','Hora a hora · Caixas'),
 ('hora|insumo','limpa','Hora a hora · Documentos com insumo correto'),
 ('hora|rasuras','limpa','Hora a hora · Documentos sem rasuras'),
 ('hora|manchas','limpa','Hora a hora · Folhas sem manchas'),
 ('hora|descartes','limpa','Hora a hora · Descartes organizados'),
 ('hora|organizacao','limpa','Hora a hora · Setor organizado'),
 ('hora|garrafas','limpa','Hora a hora · Sem garrafas no chão'),
 ('hora|limpeza','limpa','Hora a hora · Setor limpo')
on conflict do nothing;

create function public.panel_monitor_hour_report_active(r public.panel_monitor_stage_reports)
returns boolean language sql stable set search_path='' as $$
 select r.stage='h'
   and r.reset_epoch is not distinct from
       (select max(x.occurred_at) from public.panel_monitor_resets x where x.day=r.day and x.shift=r.shift)
   and r.hour_epoch is not distinct from
       (select max(x.occurred_at) from public.panel_monitor_hour_resets x where x.day=r.day and x.shift=r.shift and x.slot=r.slot and x.day_epoch is not distinct from r.reset_epoch)
   and not exists(select 1 from public.panel_monitor_stage_reports x where x.day=r.day and x.shift=r.shift and x.stage='h' and x.slot=r.slot
      and x.reset_epoch is not distinct from r.reset_epoch and x.hour_epoch is not distinct from r.hour_epoch and x.id>r.id)
   and not exists(select 1 from public.panel_monitor_hour_exceptions x where x.day=r.day and x.shift=r.shift and x.slot=r.slot);
$$;
revoke all on function public.panel_monitor_hour_report_active(public.panel_monitor_stage_reports) from public,anon,authenticated;

create function public.panel_monitor_review_hour(target_report bigint,target_key text,decision text)
returns bigint language plpgsql security definer set search_path='' as $$
declare r public.panel_monitor_stage_reports; x jsonb; oid text; prev bigint; prev_dec text;
begin
 if auth.uid() is null or $3 is null or $3 not in ('apply','waive') then
  raise exception 'Decisão inválida' using errcode='22023';
 end if;
 select q.* into r from public.panel_monitor_stage_reports q where q.id=target_report;
 if r.id is null or r.stage<>'h' or not coalesce(public.panel_monitor_lead(r.shift),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 perform pg_advisory_xact_lock(950502,hashtext(r.day::text||':'||r.shift));
 if not public.panel_monitor_hour_report_active(r) then
  raise exception 'O relatório não está mais ativo' using errcode='22023';
 end if;
 select a into x from jsonb_array_elements(r.rows) a where a->>'key'=target_key;
 oid:=nullif(x->>'ownerId','__a_identificar__');
 if coalesce(x->>'status','') not in ('Não OK','Abaixo da meta')
    or oid is null or nullif(x->>'ownerName','') is null
    or public.panel_monitor_schedule_absence(oid,r.day) is not null then
  raise exception 'Desvio sem responsável elegível para pontuar' using errcode='22023';
 end if;
 select h.id,h.decision into prev,prev_dec from public.panel_monitor_hour_decisions h
 where h.report_id=target_report and h.item_key=target_key order by h.id desc limit 1;
 if prev_dec=$3 then return prev; end if;
 insert into public.panel_monitor_hour_decisions(report_id,item_key,decision,decided_by)
 values(target_report,target_key,$3,auth.uid()) returning id into prev;
 return prev;
end;
$$;

create function public.panel_monitor_hour_review_month(target_month date)
returns table(report_id bigint,day date,shift text,slot integer,inspector_name text,leader_name text,item_key text,label text,status text,note text,actual numeric,goal numeric,
 owner_id text,owner_name text,decision text,"double" boolean,absence text)
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce((public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C')),false) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 if target_month is null or extract(day from target_month)<>1 then
  raise exception 'Informe o primeiro dia do mês' using errcode='22023';
 end if;
 return query select r.id,r.day,r.shift,r.slot,r.inspector_name,r.leader_name,x->>'key',x->>'label',x->>'status',x->>'note',
  (x->>'value')::numeric,(x->>'goal')::numeric,o.id,x->>'ownerName',d.decision,
  exists(select 1 from public.panel_monitor_training t where t.registration=o.id and t.activity='hora|'||regexp_replace(x->>'key','^.*\|','')
   and t.completed_at<=(x->>'at')::timestamptz),
  case when o.id is not null then public.panel_monitor_schedule_absence(o.id,r.day) end
 from public.panel_monitor_stage_reports r cross join lateral jsonb_array_elements(r.rows) x
 cross join lateral (select case when nullif(x->>'ownerName','') is not null then nullif(x->>'ownerId','__a_identificar__') end as id) o
 left join lateral (select h.decision from public.panel_monitor_hour_decisions h where h.report_id=r.id and h.item_key=x->>'key' order by h.id desc limit 1) d on true
 where r.stage='h' and r.day>=target_month and r.day<(target_month+interval '1 month')::date and public.panel_monitor_lead(r.shift)
  and public.panel_monitor_hour_report_active(r) and x->>'status' in ('Não OK','Abaixo da meta')
 order by (d.decision is null) desc,r.day desc,r.shift,case when r.shift='C' and r.slot<6 then r.slot+24 else r.slot end,x->>'key';
end;
$$;
revoke all on function public.panel_monitor_review_hour(bigint,text,text),public.panel_monitor_hour_review_month(date) from public,anon,authenticated;
grant execute on function public.panel_monitor_review_hour(bigint,text,text),public.panel_monitor_hour_review_month(date) to authenticated;

create or replace function public.panel_monitor_send_stage_hour_safe(target_day date,target_shift text,target_stage text,target_slot integer,reset_epoch timestamptz,items jsonb,target_hour_epoch timestamptz)
returns jsonb language plpgsql security definer set search_path='' as $$
declare expected text[]; latest public.panel_monitor_stage_reports%rowtype; eid bigint; ts timestamptz; cut timestamptz; hcut timestamptz;
 start_hour integer; start_at timestamptz; inspector_label text; leader_label text;
 crew jsonb; clean_crew jsonb:='{}'; filtered jsonb; matched integer; area text; elem jsonb; oid text; owner_label text; allowed jsonb; clean_items jsonb:='[]';
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then
  raise exception 'Operador 2 autorizado deste turno necessário' using errcode='42501';
 end if;
 if target_day is null or target_stage is null or target_stage not in ('e','h','s') or target_slot is null
  or jsonb_typeof(items) is distinct from 'array' or pg_column_size(items)>200000 then
  raise exception 'Relatório incompleto ou inválido' using errcode='22023';
 end if;
 start_hour:=case target_shift when 'A' then 6 when 'B' then 14 else 22 end;
 start_at:=(target_day+make_time(start_hour,0,0)) at time zone 'America/Campo_Grande';
 if ((target_stage='h') and (target_slot not between 0 and 23 or mod(target_slot+24-start_hour,24)>=8))
   or (target_stage<>'h' and target_slot<>-1) then
  raise exception 'Horário inválido para o turno' using errcode='22023';
 end if;
 if target_stage='h' then
  select array_agg('h'||target_slot||'|'||x) into expected from unnest(array['pre','tam','rot','cx']) x;
  expected:=expected||(select array_agg('rotina|'||target_slot||'|'||x) from unnest(array['insumo','rasuras','manchas','descartes','organizacao','garrafas','limpeza']) x);
 else
  select array_agg(id) into expected from public.panel_monitor_activities where left(id,2)=target_stage||'|';
  if target_stage='s' then expected:=expected||array['t|colaR','t|colaV','t|str']; end if;
 end if;
 if jsonb_array_length(items)<>cardinality(expected) or (select count(distinct x->>'key') from jsonb_array_elements(items) x)<>cardinality(expected)
  or exists(select 1 from jsonb_to_recordset(items) x(key text,label text,status text,note text,at timestamptz,"value" numeric,goal numeric)
   where x.key is null or not(x.key=any(expected)) or coalesce(length(x.label),0) not between 1 and 500
   or x.at is null or x.at < start_at-interval '12 hours' or x.at > start_at+interval '24 hours' or x.at>now()+interval '5 minutes'
   or length(coalesce(x.note,''))>1000 or x.status is null
   or (x.key~'^(h[0-9]+|t)\|' and (x."value" is null or x."value" not between 0 and 9007199254740991 or x."value"<>trunc(x."value") or x.goal is null or x.goal not between 1 and 10000
      or x.status<>case when x."value"<x.goal then 'Abaixo da meta' else 'Meta atingida' end))
   or (x.key!~'^(h[0-9]+|t)\|' and (x."value" is not null or x.goal is not null or x.status not in ('OK','Não OK')))
   or (x.status in ('Não OK','Abaixo da meta') and nullif(btrim(x.note),'') is null)) then
  raise exception 'Complete todos os itens e as justificativas da etapa' using errcode='22023';
 end if;
 perform pg_advisory_xact_lock(950502,hashtext(target_day::text||':'||target_shift));
 select max(occurred_at) into cut from public.panel_monitor_resets where day=target_day and shift=target_shift;
 if target_stage='h' then
  select max(occurred_at) into hcut from public.panel_monitor_hour_resets
  where day=target_day and shift=target_shift and slot=target_slot and day_epoch is not distinct from cut;
 end if;
 if hcut is distinct from target_hour_epoch or (hcut is not null and exists(select 1 from jsonb_to_recordset(items) x(at timestamptz) where x.at<=hcut)) then
  raise exception 'Horário anulado. Preencha novamente somente este horário' using errcode='22023';
 end if;
 if cut is distinct from reset_epoch or (cut is not null and exists(select 1 from jsonb_to_recordset(items) x(at timestamptz) where x.at<=cut)) then
  raise exception 'Turno resetado. Reabra o checklist e confira as respostas novas' using errcode='22023';
 end if;
 if target_stage='h' and exists(select 1 from public.panel_monitor_hour_exceptions e where e.day=target_day and e.shift=target_shift and e.slot=target_slot) then
  return jsonb_build_object('status','not_applicable');
 end if;
 if target_stage='h' then
  crew:=items->0->'crew';
  if jsonb_typeof(crew) is distinct from 'object' then
   raise exception 'Atualize o Checklist e informe a equipe deste horário' using errcode='22023';
  end if;
  foreach area in array array['limpa','seca'] loop
   if jsonb_typeof(crew->area) is distinct from 'array' then
    raise exception 'Informe a equipe de cada área' using errcode='22023';
   end if;
   if jsonb_array_length(crew->area) not between 1 and 3 then
    raise exception 'Selecione de um a três colaboradores por área' using errcode='22023';
   end if;
   select jsonb_agg(jsonb_build_object('id',s.registration,'name',s.full_name) order by v.n),count(distinct s.registration)
    into filtered,matched
    from jsonb_array_elements(crew->area) with ordinality v(p,n)
    join public.panel_staff s on s.registration=v.p->>'id' and s.sector='envase' and s.shift=target_shift;
   if matched<>jsonb_array_length(crew->area) then
    raise exception 'Selecione colaboradores distintos da equipe do turno por área' using errcode='22023';
   end if;
   clean_crew:=jsonb_set(clean_crew,array[area],filtered,true);
  end loop;
  for elem in select v from jsonb_array_elements(items) v loop
   oid:=elem->>'ownerId';
   elem:=elem-'crew'-'ownerName'-'ownerId';
   if elem->>'status' in ('Não OK','Abaixo da meta') then
    if oid is null then raise exception 'Selecione um responsável ou A identificar' using errcode='22023';end if;
    elem:=elem||jsonb_build_object('ownerId',oid);
    if oid<>'__a_identificar__' then
     allowed:=case when elem->>'key' like 'rotina|%' then (clean_crew->'limpa')||(clean_crew->'seca')
                   when elem->>'key' like '%|cx' then clean_crew->'seca' else clean_crew->'limpa' end;
     select p->>'name' into owner_label from jsonb_array_elements(allowed) p where p->>'id'=oid limit 1;
     if owner_label is null then raise exception 'O responsável deve pertencer à equipe da área neste horário' using errcode='22023';end if;
     elem:=elem||jsonb_build_object('ownerName',owner_label);
    end if;
   end if;
   if jsonb_array_length(clean_items)=0 then elem:=elem||jsonb_build_object('crew',clean_crew);end if;
   clean_items:=clean_items||jsonb_build_array(elem);
  end loop;
  items:=clean_items;
 end if;
 select r.* into latest from public.panel_monitor_stage_reports r
 where r.day=target_day and r.shift=target_shift and r.stage=target_stage and r.slot=target_slot
 and r.reset_epoch is not distinct from cut and r.hour_epoch is not distinct from hcut order by r.id desc limit 1;
 if latest.id is not null then
  if latest.inspector=auth.uid() and latest.rows=items then
   return jsonb_build_object('id',latest.id,'at',latest.sent_at,'by',latest.inspector_name);
  end if;
  return jsonb_build_object('status','already_sent','by',latest.inspector_name);
 end if;
 if hcut is null and exists(select 1 from public.panel_monitor_checks m where m.day=target_day and m.shift=target_shift and m.voided_at is null) then
  return jsonb_build_object('status','turn_closed');
 end if;
 select name into inspector_label from public.panel_team_members where user_id=auth.uid() limit 1;
 select coalesce(s.full_name,r.contact_name) into leader_label from public.panel_roster_slots r
 left join public.panel_staff s on s.registration=r.registration where r.sector='envase' and r.slot=target_shift;
 ts:=clock_timestamp();
 insert into public.panel_monitor_stage_reports(day,shift,stage,slot,inspector,inspector_name,leader_name,sent_at,reset_epoch,hour_epoch,rows)
 values(target_day,target_shift,target_stage,target_slot,auth.uid(),inspector_label,leader_label,ts,cut,hcut,items) returning id into eid;
 return jsonb_build_object('id',eid,'at',ts,'by',inspector_label);
end;
$$;



create or replace function public.panel_monitor_submit(target_day date,target_shift text,clean_staff text,dry_staff text,answers jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare accepted_id bigint; cn text; dn text; n text; lead_name text; refcount integer; same_record boolean; start_at timestamptz;
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then raise exception 'Operador 2 do turno necessário' using errcode='42501'; end if;
 if target_day is null or jsonb_typeof(answers) is distinct from 'array' or jsonb_array_length(answers) > 250
 then raise exception 'Fiscalizações inválidas' using errcode='22023'; end if;
 perform pg_advisory_xact_lock(950502,hashtext(target_day::text||':'||target_shift));
 if exists(select 1 from public.panel_monitor_resets r where r.day=target_day and r.shift=target_shift and r.occurred_at=(select max(z.occurred_at) from public.panel_monitor_resets z where z.day=target_day and z.shift=target_shift) and (
  nullif(answers->0->>'reset_at','')::timestamptz is distinct from r.occurred_at or exists(
  select 1 from jsonb_to_recordset(answers) a(inspected_at timestamptz) where a.inspected_at<=r.occurred_at)))
 then raise exception 'Este turno foi resetado. Abra o checklist novo' using errcode='22023'; end if;
 select count(*) into refcount from public.panel_monitor_activities where id not like 'hora|%';
 if jsonb_array_length(answers)<>refcount then raise exception 'Finalize todos os itens configurados' using errcode='22023'; end if;
 start_at:=(target_day+case target_shift when 'A' then time '06:00' when 'B' then time '14:00' else time '22:00' end) at time zone 'America/Campo_Grande';
 if exists(select 1 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz)
  where a.activity is null or not exists(select 1 from public.panel_monitor_activities c where c.id=a.activity and c.id not like 'hora|%')
    or a.answer is null or a.answer not in (0,1) or a.inspected_at is null
    or a.inspected_at < start_at - interval '12 hours' or a.inspected_at > start_at + interval '24 hours'
    or a.inspected_at > now()+interval '5 minutes' or length(coalesce(a.note,''))>1000
    or (a.answer=0 and nullif(btrim(a.note),'') is null))
 then raise exception 'Verifique horários, respostas e justificativas do turno' using errcode='22023'; end if;
 if (select count(distinct a->>'activity') from jsonb_array_elements(answers) a)<>refcount
 then raise exception 'Itens repetidos ou incompletos' using errcode='22023'; end if;
 select s.full_name into cn from public.panel_staff s where s.registration=clean_staff and s.sector='envase' and s.shift=target_shift;
 select s.full_name into dn from public.panel_staff s where s.registration=dry_staff and s.sector='envase' and s.shift=target_shift;
 if cn is null or dn is null then raise exception 'Escolha os responsáveis da equipe do turno' using errcode='22023'; end if;
 select me.name into n from public.panel_team_members me where me.user_id=auth.uid() limit 1;
 select coalesce(s.full_name,r.contact_name) into lead_name from public.panel_roster_slots r
 left join public.panel_staff s on s.registration=r.registration where r.sector='envase' and r.slot=target_shift;
 insert into public.panel_monitor_checks(day,shift,inspector,inspector_name,leader_name,clean_id,clean_name,dry_id,dry_name)
 values(target_day,target_shift,auth.uid(),n,lead_name,clean_staff,cn,dry_staff,dn)
 on conflict(day,shift) where voided_at is null do nothing returning id into accepted_id;
 if accepted_id is null then
  select id,inspector=auth.uid() and clean_id=clean_staff and dry_id=dry_staff into accepted_id,same_record
   from public.panel_monitor_checks where day=target_day and shift=target_shift and voided_at is null;
  if same_record and not exists(
   (select a.activity,a.answer,nullif(btrim(a.note),''),a.inspected_at from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz))
   except (select u.activity,u.answer,u.note,u.inspected_at from public.panel_monitor_answers u where u.check_id=accepted_id)
  ) then return accepted_id; end if;
  raise exception 'Já existe um checklist finalizado para este dia e turno' using errcode='23505';
 end if;
 insert into public.panel_monitor_answers(check_id,activity,answer,note,inspected_at)
 select accepted_id,a.activity,a.answer,nullif(btrim(a.note),''),a.inspected_at
 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz);
 return accepted_id;
end;
$$;
create or replace function public.panel_monitor_submit_team(target_day date,target_shift text,clean_staff text[],dry_staff text[],answers jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare accepted_id bigint; cn jsonb; dn jsonb; n text; lead_name text; refcount integer; same_record boolean; start_at timestamptz;
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then raise exception 'Operador 2 do turno necessário' using errcode='42501'; end if;
 if target_day is null or jsonb_typeof(answers) is distinct from 'array' or jsonb_array_length(answers) > 250
 then raise exception 'Fiscalizações inválidas' using errcode='22023'; end if;
 perform pg_advisory_xact_lock(950502,hashtext(target_day::text||':'||target_shift));
 if exists(select 1 from public.panel_monitor_resets r where r.day=target_day and r.shift=target_shift and r.occurred_at=(select max(z.occurred_at) from public.panel_monitor_resets z where z.day=target_day and z.shift=target_shift) and (
  nullif(answers->0->>'reset_at','')::timestamptz is distinct from r.occurred_at or exists(
  select 1 from jsonb_to_recordset(answers) a(inspected_at timestamptz) where a.inspected_at<=r.occurred_at)))
 then raise exception 'Este turno foi resetado. Abra o checklist novo' using errcode='22023'; end if;
 select count(*) into refcount from public.panel_monitor_activities where id not like 'hora|%';
 if jsonb_array_length(answers)<>refcount then raise exception 'Finalize todos os itens configurados' using errcode='22023'; end if;
 start_at:=(target_day+case target_shift when 'A' then time '06:00' when 'B' then time '14:00' else time '22:00' end) at time zone 'America/Campo_Grande';
 if exists(select 1 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz,responsible_id text)
  where a.activity is null or not exists(select 1 from public.panel_monitor_activities c where c.id=a.activity and c.id not like 'hora|%')
    or a.answer is null or a.answer not in (0,1) or a.inspected_at is null
    or a.inspected_at < start_at - interval '12 hours' or a.inspected_at > start_at + interval '24 hours'
    or a.inspected_at > now()+interval '5 minutes' or length(coalesce(a.note,''))>1000
    or (a.answer=0 and nullif(btrim(a.note),'') is null))
 then raise exception 'Verifique horários, respostas e justificativas do turno' using errcode='22023'; end if;
 if (select count(distinct a->>'activity') from jsonb_array_elements(answers) a)<>refcount
 then raise exception 'Itens repetidos ou incompletos' using errcode='22023'; end if;
 if coalesce(cardinality(clean_staff),0) not between 1 and 3 or coalesce(cardinality(dry_staff),0) not between 1 and 3
 then raise exception 'Informe de um a três responsáveis por área' using errcode='22023'; end if;
 select jsonb_agg(jsonb_build_object('id',s.registration,'name',s.full_name) order by array_position(clean_staff,s.registration)) into cn
 from public.panel_staff s where s.registration=any(clean_staff) and s.sector='envase' and s.shift=target_shift;
 select jsonb_agg(jsonb_build_object('id',s.registration,'name',s.full_name) order by array_position(dry_staff,s.registration)) into dn
 from public.panel_staff s where s.registration=any(dry_staff) and s.sector='envase' and s.shift=target_shift;
 if coalesce(jsonb_array_length(cn),0)<>cardinality(clean_staff) or coalesce(jsonb_array_length(dn),0)<>cardinality(dry_staff)
 then raise exception 'Escolha pessoas distintas da equipe do turno em cada área' using errcode='22023'; end if;
 if exists(select 1 from jsonb_to_recordset(answers) a(activity text,answer smallint,responsible_id text)
  join public.panel_monitor_activities k on k.id=a.activity
  where a.responsible_id is not null and (a.answer<>0 or k.area='utilidades' or
   not (a.responsible_id=any(case k.area when 'limpa' then clean_staff else dry_staff end))))
 then raise exception 'O responsável pelo desvio deve pertencer à área fiscalizada' using errcode='22023'; end if;
 select me.name into n from public.panel_team_members me where me.user_id=auth.uid() limit 1;
 select coalesce(s.full_name,r.contact_name) into lead_name from public.panel_roster_slots r
 left join public.panel_staff s on s.registration=r.registration where r.sector='envase' and r.slot=target_shift;
 insert into public.panel_monitor_checks(day,shift,inspector,inspector_name,leader_name,clean_id,clean_name,dry_id,dry_name,clean_team,dry_team)
 values(target_day,target_shift,auth.uid(),n,lead_name,cn->0->>'id',cn->0->>'name',dn->0->>'id',dn->0->>'name',cn,dn)
 on conflict(day,shift) where voided_at is null do nothing returning id into accepted_id;
 if accepted_id is null then
  select id,inspector=auth.uid() and clean_team=cn and dry_team=dn into accepted_id,same_record
   from public.panel_monitor_checks where day=target_day and shift=target_shift and voided_at is null;
  if same_record and not exists(
   (select a.activity,a.answer,nullif(btrim(a.note),''),a.inspected_at,a.responsible_id from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz,responsible_id text))
   except (select u.activity,u.answer,u.note,u.inspected_at,u.responsible_id from public.panel_monitor_answers u where u.check_id=accepted_id)
  ) then return accepted_id; end if;
  raise exception 'Já existe um checklist finalizado para este dia e turno' using errcode='23505';
 end if;
 insert into public.panel_monitor_answers(check_id,activity,answer,note,inspected_at,responsible_id)
 select accepted_id,a.activity,a.answer,nullif(btrim(a.note),''),a.inspected_at,a.responsible_id
 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz,responsible_id text);
 return accepted_id;
end;
$$;
commit;
