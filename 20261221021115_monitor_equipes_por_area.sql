begin;
alter table public.panel_monitor_checks add column clean_team jsonb, add column dry_team jsonb;
alter table public.panel_monitor_answers add column responsible_id text;
create function public.panel_monitor_submit_team(target_day date,target_shift text,clean_staff text[],dry_staff text[],answers jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare accepted_id bigint; cn jsonb; dn jsonb; n text; lead_name text; refcount integer; same_record boolean; start_at timestamptz;
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then raise exception 'Operador 2 do turno necessário' using errcode='42501'; end if;
 if target_day is null or jsonb_typeof(answers) is distinct from 'array' or jsonb_array_length(answers) > 250
 then raise exception 'Fiscalizações inválidas' using errcode='22023'; end if;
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
 on conflict(day,shift) do nothing returning id into accepted_id;
 if accepted_id is null then
  select id,inspector=auth.uid() and clean_team=cn and dry_team=dn into accepted_id,same_record
   from public.panel_monitor_checks where day=target_day and shift=target_shift;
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
create or replace function public.panel_monitor_month(target_month date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'))
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if target_month is null or extract(day from target_month)<>1 then raise exception 'Informe o primeiro dia do mês' using errcode='22023'; end if;
 return jsonb_build_object('catalog',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'area',area,'label',label) order by label,id),'[]') from public.panel_monitor_activities),
 'checks',coalesce((
  select jsonb_agg(jsonb_build_object('id',m.id,'day',m.day,'shift',m.shift,'leader',m.leader_name,'inspectorId',m.inspector,'inspector',m.inspector_name,
   'cleanId',m.clean_id,'clean',m.clean_name,'dryId',m.dry_id,'dry',m.dry_name,'receivedAt',m.received_at,'cleanTeam',m.clean_team,'dryTeam',m.dry_team,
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

revoke all on function public.panel_monitor_submit_team(date,text,text[],text[],jsonb) from public,anon,authenticated;
grant execute on function public.panel_monitor_submit_team(date,text,text[],text[],jsonb) to authenticated;
commit;
