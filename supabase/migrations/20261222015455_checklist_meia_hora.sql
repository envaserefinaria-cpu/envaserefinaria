begin;
do $$ begin
 if exists(select 1 from public.panel_monitor_stage_reports where day>=date '2026-12-22' and stage='h' and slot<24)
 or exists(select 1 from public.panel_monitor_checks where day>=date '2026-12-22')
 or exists(select 1 from public.panel_monitor_hour_resets where day>=date '2026-12-22' and slot<24)
 or exists(select 1 from public.panel_monitor_hour_exceptions where day>=date '2026-12-22' and slot<24) then
  raise exception 'Há registros anteriores no período novo; confirmar outra data de início.';
 end if;
end $$;
alter table public.panel_monitor_stage_reports drop constraint panel_monitor_stage_reports_slot_check, add constraint panel_monitor_stage_reports_slot_check check(slot between -1 and 71);
alter table public.panel_monitor_hour_resets drop constraint panel_monitor_hour_resets_slot_check, add constraint panel_monitor_hour_resets_slot_check check(slot between 0 and 71);
alter table public.panel_monitor_hour_exceptions drop constraint panel_monitor_hour_exceptions_slot_check, add constraint panel_monitor_hour_exceptions_slot_check check(slot between 0 and 71);
insert into public.panel_monitor_activities(id,area,label) values
 ('hora|prensa','limpa','Meia em meia hora · Garrafas na prensa de qualidade'),
 ('hora|peso','limpa','A cada duas horas · Controle de peso da enchedora realizado')
 on conflict do nothing;
create or replace function public.panel_monitor_slot_in_shift(target_day date,target_shift text,target_slot integer)
returns boolean language sql immutable set search_path='' as $$
 select coalesce(target_shift in ('A','B','C') and target_day is not null and
  case when target_day>=date '2026-12-22' then target_slot between 24 and 71
  and mod((target_slot-24)/2+24-(case target_shift when 'A' then 6 when 'B' then 14 else 22 end),24)<8
  else public.panel_monitor_hour_in_shift(target_shift,target_slot) end,false);
$$;
revoke all on function public.panel_monitor_slot_in_shift(date,text,integer) from public,anon,authenticated;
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
 if ((target_stage='h') and not public.panel_monitor_slot_in_shift(target_day,target_shift,target_slot))
   or (target_stage<>'h' and target_slot<>-1) then
  raise exception 'Horário inválido para o turno' using errcode='22023';
 end if;
 if target_stage='h' then
  expected:=(select array_agg('rotina|'||target_slot||'|'||x) from unnest(array['insumo','rasuras','manchas','descartes','organizacao','garrafas','limpeza']) x);
  if target_slot<24 or mod(target_slot-24,2)=1 then
   expected:=expected||(select array_agg('h'||target_slot||'|'||x) from unnest(array['pre','tam','rot','cx']) x);
  end if;
  if target_slot>=24 then
   expected:=expected||array['rotina|'||target_slot||'|prensa'];
   if mod(target_slot-24,4)=1 then expected:=expected||array['rotina|'||target_slot||'|peso']; end if;
  end if;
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
create or replace function public.panel_monitor_reset_hour_state(target_day date,target_shift text,target_slot integer)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare lead boolean; daycut timestamptz; hcut timestamptz;
begin
 if target_day is null or not public.panel_monitor_slot_in_shift(target_day,target_shift,target_slot) then return null; end if;
 lead:=public.panel_monitor_lead(target_shift);
 if not (lead or public.panel_monitor_inspector(target_shift)) then return null; end if;
 select max(occurred_at) into daycut from public.panel_monitor_resets where day=target_day and shift=target_shift;
 select max(occurred_at) into hcut from public.panel_monitor_hour_resets
 where day=target_day and shift=target_shift and slot=target_slot and day_epoch is not distinct from daycut;
 return jsonb_build_object('allowed',lead and exists(select 1 from public.panel_monitor_reset_secret),
 'dayEpoch',daycut,'hourEpoch',hcut,
 'activeId',case when lead then (select id from public.panel_monitor_stage_reports
 where day=target_day and shift=target_shift and stage='h' and slot=target_slot and reset_epoch is not distinct from daycut
 and hour_epoch is not distinct from hcut order by id desc limit 1) end);
end;
$$;
create or replace function public.panel_monitor_reset_hour(target_day date,target_shift text,target_slot integer,pin text,reason_text text,request_id uuid,expected_report bigint,expected_day_epoch timestamptz,expected_hour_epoch timestamptz)
returns jsonb language plpgsql security definer set search_path='' as $$
declare who uuid:=auth.uid(); ts timestamptz; verifier_text text; failures_now integer; current_id bigint; daycut timestamptz; hcut timestamptz; prev public.panel_monitor_hour_resets%rowtype;
begin
 if who is null or not public.panel_monitor_slot_in_shift(target_day,target_shift,target_slot) or not public.panel_monitor_lead(target_shift)
 then raise exception 'Somente a liderança autorizada do turno pode resetar' using errcode='42501'; end if;
 if target_day is null or target_day>(now() at time zone 'America/Campo_Grande')::date or request_id is null
  or reason_text is null or length(btrim(reason_text)) not between 4 and 400
 then return jsonb_build_object('status','invalid'); end if;
 select verifier into verifier_text from public.panel_monitor_reset_secret where singleton;
 if verifier_text is null then return jsonb_build_object('status','unavailable'); end if;
 -- Serialize retries so concurrent requests cannot exceed the attempt limit.
 perform pg_advisory_xact_lock(950501,hashtext(who::text));
 ts:=clock_timestamp();
 insert into public.panel_monitor_reset_limits(actor,started_at,failures) values(who,ts,0)
 on conflict(actor) do update set
 started_at=case when public.panel_monitor_reset_limits.started_at<=ts-interval '15 minutes' then ts else public.panel_monitor_reset_limits.started_at end,
 failures=case when public.panel_monitor_reset_limits.started_at<=ts-interval '15 minutes' then 0 else public.panel_monitor_reset_limits.failures end
 returning failures into failures_now;
 if failures_now>=5 then return jsonb_build_object('status','locked'); end if;
 if pin is null or pin !~ '^[0-9]{4,12}$' or extensions.crypt(pin,verifier_text) is distinct from verifier_text
 then
  update public.panel_monitor_reset_limits set failures=failures+1 where actor=who;
  return jsonb_build_object('status',case when failures_now=4 then 'locked' else 'bad_pin' end);
 end if;
 perform pg_advisory_xact_lock(950502,hashtext(target_day::text||':'||target_shift));
 select * into prev from public.panel_monitor_hour_resets where id=request_id;
 if found then
  if prev.actor=who and prev.day=target_day and prev.shift=target_shift and prev.slot=target_slot then
   return jsonb_build_object('status','ok','hourEpoch',prev.occurred_at,'dayEpoch',prev.day_epoch);
  end if;
  return jsonb_build_object('status','stale');
 end if;
 select max(occurred_at) into daycut from public.panel_monitor_resets where day=target_day and shift=target_shift;
 select max(occurred_at) into hcut from public.panel_monitor_hour_resets
 where day=target_day and shift=target_shift and slot=target_slot and day_epoch is not distinct from daycut;
 select id into current_id from public.panel_monitor_stage_reports
 where day=target_day and shift=target_shift and stage='h' and slot=target_slot and reset_epoch is not distinct from daycut
 and hour_epoch is not distinct from hcut order by id desc limit 1;
 if current_id is distinct from expected_report or daycut is distinct from expected_day_epoch or hcut is distinct from expected_hour_epoch
 then return jsonb_build_object('status','stale'); end if;
 ts:=clock_timestamp();
 insert into public.panel_monitor_hour_resets(id,day,shift,slot,day_epoch,occurred_at,actor,reason,original_report)
 values(request_id,target_day,target_shift,target_slot,daycut,ts,who,btrim(reason_text),current_id);
 delete from public.panel_monitor_reset_limits where actor=who;
 return jsonb_build_object('status','ok','hourEpoch',ts,'dayEpoch',daycut);
end;
$$;
create or replace function public.panel_monitor_stage_month(target_month date)
returns table(day date,shift text,stage text,slot integer,inspector_name text,leader_name text,sent_at timestamptz,annulled boolean, rows jsonb)
language plpgsql stable security definer set search_path='' as $$
begin
 if not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C')) then
  raise exception 'Gestão do turno necessária' using errcode='42501';
 end if;
 if target_month is null or extract(day from target_month)<>1 then
  raise exception 'Informe o primeiro dia do mês' using errcode='22023';
 end if;
 return query
 select e.day,e.shift,e.stage,e.slot,e.inspector_name,e.leader_name,e.sent_at,e.annulled,e.rows
 from (
  select distinct on(q.day,q.shift,q.stage,q.slot,q.reset_epoch,q.hour_epoch) q.*,
   exists(select 1 from public.panel_monitor_resets r where r.day=q.day and r.shift=q.shift and r.occurred_at>q.sent_at)
   or (q.stage='h' and exists(select 1 from public.panel_monitor_hour_resets h
       where h.day=q.day and h.shift=q.shift and h.slot=q.slot and h.occurred_at>q.sent_at)) as annulled
  from public.panel_monitor_stage_reports q
  where q.day>=target_month and q.day<(target_month+interval '1 month')::date and public.panel_monitor_lead(q.shift)
  order by q.day,q.shift,q.stage,q.slot,q.reset_epoch,q.hour_epoch,q.id desc
 ) e order by e.day desc,left(e.shift,1),case e.stage when 'e' then 0 when 'h' then 1 else 2 end,
 case when e.stage='h' then mod((case when e.slot<24 then 2*e.slot else e.slot-24 end)+48-2*(case e.shift when 'A' then 6 when 'B' then 14 else 22 end),48) else -1 end,e.sent_at desc;
end;
$$;
create or replace function public.panel_monitor_hour_review_month(target_month date)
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
 order by (d.decision is null) desc,r.day desc,r.shift,mod((case when r.slot<24 then 2*r.slot else r.slot-24 end)+48-2*(case r.shift when 'A' then 6 when 'B' then 14 else 22 end),48),x->>'key';
end;
$$;
create or replace function public.panel_monitor_require_half_receipts()
returns trigger language plpgsql set search_path='' as $$
declare progress jsonb; absent_slot integer;
begin
 if new.day<date '2026-12-22' then return new; end if;
 progress:=public.panel_monitor_shift_progress(new.day,new.shift);
 if not exists (select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='e')
 or not exists (select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='s') then
  raise exception 'Envie Entrada e Saída antes do fechamento' using errcode='22023';
 end if;
 select h into absent_slot from generate_series(24,71) h
 where public.panel_monitor_slot_in_shift(new.day,new.shift,h)
 and not (progress->'exceptions' ? h::text)
 and not exists(select 1 from jsonb_array_elements(progress->'stages') s where s->>'stage'='h' and (s->>'slot')::integer=h) limit 1;
 if absent_slot is not null then raise exception 'Envie todas as fiscalizações de meia hora antes de finalizar' using errcode='22023'; end if;
 return new;
end;
$$;
revoke all on function public.panel_monitor_require_half_receipts() from public,anon,authenticated;
create trigger panel_monitor_half_receipts_before_insert before insert on public.panel_monitor_checks for each row execute function public.panel_monitor_require_half_receipts();
commit;
