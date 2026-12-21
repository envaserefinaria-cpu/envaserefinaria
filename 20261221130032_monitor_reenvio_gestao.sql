begin;
alter table public.panel_monitor_checks add column forwarded_by uuid;
comment on column public.panel_monitor_checks.forwarded_by is 'Login da gestão que reenviou o registro. Não substitui o fiscal original.';
create function public.panel_monitor_recovery_fiscals(target_day date,target_shift text)
returns table(id uuid,name text) language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or target_day is null or target_shift is null or target_shift not in ('A','B','C')
 or not coalesce(public.panel_monitor_lead(target_shift),false) then
   raise exception 'Gestor autorizado do turno necessário' using errcode='42501';
 end if;
 return query select distinct on(r.inspector) r.inspector,r.inspector_name
  from jsonb_array_elements(public.panel_monitor_shift_progress(target_day,target_shift)->'stages') s
  join public.panel_monitor_stage_reports r on r.id=(s->>'id')::bigint
  where r.day=target_day and r.shift=target_shift and r.inspector is not null and nullif(btrim(r.inspector_name),'') is not null
  order by r.inspector,r.id desc;
end;
$$;
revoke all on function public.panel_monitor_recovery_fiscals(date,text) from public,anon,authenticated;
grant execute on function public.panel_monitor_recovery_fiscals(date,text) to authenticated;

create function public.panel_monitor_submit_recovery(target_day date,target_shift text,clean_staff text[],dry_staff text[],answers jsonb,fiscal uuid)
returns bigint language plpgsql security definer set search_path='' as $$
declare accepted_id bigint; cn jsonb; dn jsonb; n text; lead_name text; refcount integer; same_record boolean; start_at timestamptz;
begin
 if auth.uid() is null or target_shift is null or target_shift not in ('A','B','C') or not coalesce(public.panel_monitor_lead(target_shift),false) then raise exception 'Gestor autorizado do turno necessário' using errcode='42501'; end if;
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
 select name into n from public.panel_monitor_recovery_fiscals(target_day,target_shift) where id=fiscal;
 if n is null then raise exception 'Identifique quem fez a fiscalização original' using errcode='22023';end if;
 select coalesce(s.full_name,r.contact_name) into lead_name from public.panel_roster_slots r
 left join public.panel_staff s on s.registration=r.registration where r.sector='envase' and r.slot=target_shift;
 insert into public.panel_monitor_checks(day,shift,inspector,inspector_name,leader_name,clean_id,clean_name,dry_id,dry_name,clean_team,dry_team,forwarded_by)
 values(target_day,target_shift,fiscal,n,lead_name,cn->0->>'id',cn->0->>'name',dn->0->>'id',dn->0->>'name',cn,dn,auth.uid())
 on conflict(day,shift) where voided_at is null do nothing returning id into accepted_id;
 if accepted_id is null then
  select id,inspector=fiscal and clean_team=cn and dry_team=dn into accepted_id,same_record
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

revoke all on function public.panel_monitor_submit_recovery(date,text,text[],text[],jsonb,uuid) from public,anon,authenticated;
grant execute on function public.panel_monitor_submit_recovery(date,text,text[],text[],jsonb,uuid) to authenticated;
grant execute on function public.panel_monitor_lead(text) to authenticated;
commit;
