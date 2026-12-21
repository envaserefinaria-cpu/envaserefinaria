begin;
-- Preserve o registro original, suas respostas e sua revisão.
alter table public.panel_monitor_checks
 add column voided_at timestamptz, add column voided_reason text;
alter table public.panel_monitor_checks drop constraint panel_monitor_checks_day_shift_key;
create unique index panel_monitor_checks_open_day_shift on public.panel_monitor_checks(day,shift)
 where voided_at is null;

create table public.panel_monitor_reset_secret (
 singleton boolean primary key default true check(singleton),
 verifier text not null
);
create table public.panel_monitor_reset_limits (
 actor uuid primary key, started_at timestamptz not null, failures integer not null
);
create table public.panel_monitor_resets (
 id uuid primary key, day date not null, shift text not null check(shift in ('A','B','C')),
 occurred_at timestamptz not null, actor uuid not null, reason text not null,
 original_check bigint references public.panel_monitor_checks(id)
);
create index panel_monitor_resets_day_shift on public.panel_monitor_resets(day,shift,occurred_at desc);
alter table public.panel_monitor_reset_secret enable row level security;
alter table public.panel_monitor_reset_limits enable row level security;
alter table public.panel_monitor_resets enable row level security;
revoke all on public.panel_monitor_reset_secret,public.panel_monitor_reset_limits,public.panel_monitor_resets from public,anon,authenticated;

create function public.panel_monitor_reset_state(target_day date,target_shift text)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare lead boolean;
begin
 if target_day is null or target_shift is null or target_shift not in ('A','B','C') then return null; end if;
 lead:=public.panel_monitor_lead(target_shift);
 if not (lead or public.panel_monitor_inspector(target_shift)) then return null; end if;
 return jsonb_build_object('allowed',lead and exists(select 1 from public.panel_monitor_reset_secret),
  'resetAt',(select max(occurred_at) from public.panel_monitor_resets where day=target_day and shift=target_shift),
  'activeId',case when lead then (select id from public.panel_monitor_checks where day=target_day and shift=target_shift and voided_at is null) end);
end;
$$;

create function public.panel_monitor_reset(target_day date,target_shift text,pin text,reason_text text,request_id uuid,expected_check bigint,expected_reset timestamptz)
returns jsonb language plpgsql security definer set search_path='' as $$
declare who uuid:=auth.uid(); ts timestamptz; verifier_text text; failures_now integer; current_id bigint; last_reset timestamptz; prev public.panel_monitor_resets%rowtype;
begin
 if who is null or target_shift is null or target_shift not in ('A','B','C') or not public.panel_monitor_lead(target_shift)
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
 select * into prev from public.panel_monitor_resets where id=request_id;
 if found then
  if prev.actor=who and prev.day=target_day and prev.shift=target_shift then
   return jsonb_build_object('status','ok','resetAt',prev.occurred_at);
  end if;
  return jsonb_build_object('status','stale');
 end if;
 select id into current_id from public.panel_monitor_checks where day=target_day and shift=target_shift and voided_at is null;
 select max(occurred_at) into last_reset from public.panel_monitor_resets where day=target_day and shift=target_shift;
 if current_id is distinct from expected_check or last_reset is distinct from expected_reset
 then return jsonb_build_object('status','stale'); end if;
 ts:=clock_timestamp();
 update public.panel_monitor_checks set voided_at=ts,voided_reason=btrim(reason_text) where id=current_id;
 insert into public.panel_monitor_resets(id,day,shift,occurred_at,actor,reason,original_check)
 values(request_id,target_day,target_shift,ts,who,btrim(reason_text),current_id);
 delete from public.panel_monitor_reset_limits where actor=who;
 return jsonb_build_object('status','ok','resetAt',ts);
end;
$$;
revoke all on function public.panel_monitor_reset_state(date,text),public.panel_monitor_reset(date,text,text,text,uuid,bigint,timestamptz) from public,anon,authenticated;
grant execute on function public.panel_monitor_reset_state(date,text),public.panel_monitor_reset(date,text,text,text,uuid,bigint,timestamptz) to authenticated;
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
 select count(*) into refcount from public.panel_monitor_activities;
 if jsonb_array_length(answers)<>refcount then raise exception 'Finalize todos os itens configurados' using errcode='22023'; end if;
 start_at:=(target_day+case target_shift when 'A' then time '06:00' when 'B' then time '14:00' else time '22:00' end) at time zone 'America/Campo_Grande';
 if exists(select 1 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz)
  where a.activity is null or not exists(select 1 from public.panel_monitor_activities c where c.id=a.activity)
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
 select count(*) into refcount from public.panel_monitor_activities;
 if jsonb_array_length(answers)<>refcount then raise exception 'Finalize todos os itens configurados' using errcode='22023'; end if;
 start_at:=(target_day+case target_shift when 'A' then time '06:00' when 'B' then time '14:00' else time '22:00' end) at time zone 'America/Campo_Grande';
 if exists(select 1 from jsonb_to_recordset(answers) a(activity text,answer smallint,note text,inspected_at timestamptz,responsible_id text)
  where a.activity is null or not exists(select 1 from public.panel_monitor_activities c where c.id=a.activity)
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
create or replace function public.panel_monitor_review_check(target_id bigint,on_time boolean,well_recorded boolean,followed_up boolean,confirmed text[])
returns void language plpgsql security definer set search_path='' as $$
declare target public.panel_monitor_checks%rowtype; has_deviations boolean;
begin
 select * into target from public.panel_monitor_checks where id=target_id for update;
 if target.id is null or target.voided_at is not null or not public.panel_monitor_lead(target.shift) or target.inspector=auth.uid()
 then raise exception 'Revisão deve ser feita pela liderança do turno' using errcode='42501'; end if;
 has_deviations:=exists(select 1 from public.panel_monitor_answers where check_id=target_id and answer=0);
 if on_time is null or well_recorded is null or (has_deviations and followed_up is null) or exists(
 select 1 from unnest(coalesce(confirmed,'{}')) x where not exists(
 select 1 from public.panel_monitor_answers a join public.panel_monitor_activities k on k.id=a.activity
 where a.check_id=target_id and a.answer=0 and k.area in ('limpa','seca') and a.activity=x))
 then raise exception 'Revisão inválida' using errcode='22023'; end if;
 insert into public.panel_monitor_review(check_id,reviewer,timing,quality,followup,confirmed_deviations)
 values(target_id,auth.uid(),on_time,well_recorded,case when has_deviations then followed_up end,coalesce(confirmed,'{}'))
 on conflict(check_id) do update set reviewer=excluded.reviewer,reviewed_at=now(),timing=excluded.timing,quality=excluded.quality,
 followup=excluded.followup,confirmed_deviations=excluded.confirmed_deviations;
end;
$$;
create or replace function public.panel_monitor_month(target_month date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'))
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if target_month is null or extract(day from target_month)<>1 then raise exception 'Informe o primeiro dia do mês' using errcode='22023'; end if;
 return jsonb_build_object('catalog',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'area',area,'label',label) order by label,id),'[]') from public.panel_monitor_activities),
 'checks',coalesce((
  select jsonb_agg(jsonb_build_object('id',m.id,'day',m.day,'shift',m.shift,'leader',m.leader_name,'inspectorId',m.inspector,'inspector',m.inspector_name,
   'cleanId',m.clean_id,'clean',m.clean_name,'dryId',m.dry_id,'dry',m.dry_name,'receivedAt',m.received_at,'voidedAt',m.voided_at,'voidReason',m.voided_reason,'cleanTeam',m.clean_team,'dryTeam',m.dry_team,
   'review',case when r.check_id is null then null else jsonb_build_object('timing',r.timing,'quality',r.quality,'followup',r.followup,'confirmed',r.confirmed_deviations) end,
   'answers',(select jsonb_agg(jsonb_build_object('activity',a.activity,'label',k.label,'area',k.area,'value',a.answer,'note',a.note,'at',a.inspected_at,'responsibleId',a.responsible_id,
    'responsibleName',(select p->>'name' from jsonb_array_elements(case k.area when 'limpa' then m.clean_team when 'seca' then m.dry_team else null end) p where p->>'id'=a.responsible_id limit 1),
    'double',a.answer=0 and coalesce(a.activity=any(r.confirmed_deviations),false) and exists(select 1 from public.panel_monitor_training t
     where t.registration=case when m.clean_team is not null then a.responsible_id
        else case k.area when 'limpa' then m.clean_id when 'seca' then m.dry_id end end
       and t.activity=a.activity and t.completed_at<=a.inspected_at)) order by a.inspected_at,a.activity)
    from public.panel_monitor_answers a join public.panel_monitor_activities k on k.id=a.activity where a.check_id=m.id)
  ) order by m.day,m.shift)
  from public.panel_monitor_checks m left join public.panel_monitor_review r on r.check_id=m.id
  where m.day>=target_month and m.day<(target_month+interval '1 month')::date and public.panel_monitor_lead(m.shift)
 ),'[]'));
end;
$$;


commit;
