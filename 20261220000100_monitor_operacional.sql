begin;

create table public.panel_monitor_activities (
 id text primary key, area text not null check(area in ('limpa','seca','utilidades')), label text not null
);
create table public.panel_monitor_checks (
 id bigint generated always as identity primary key,
 day date not null, shift text not null check (shift in ('A','B','C')),
 inspector uuid not null, inspector_name text not null, leader_name text,
 clean_id text not null, clean_name text not null, dry_id text not null, dry_name text not null,
 received_at timestamptz not null default now(),
 unique(day,shift)
);
create table public.panel_monitor_answers (
 check_id bigint references public.panel_monitor_checks(id) on delete cascade,
 activity text references public.panel_monitor_activities(id),
 answer smallint not null check(answer in (0,1)),
 note text, inspected_at timestamptz not null,
 primary key(check_id,activity),
 check(answer=1 or nullif(btrim(note),'') is not null)
);
create table public.panel_monitor_training (
 id bigint generated always as identity primary key,
 registration text not null references public.panel_staff(registration),
 activity text not null references public.panel_monitor_activities(id),
 completed_at timestamptz not null, enrolled_by uuid not null,
 unique(registration,activity,completed_at)
);
create table public.panel_monitor_review (
 check_id bigint primary key references public.panel_monitor_checks(id) on delete cascade,
 reviewer uuid not null, reviewed_at timestamptz not null default now(),
 timing boolean not null, quality boolean not null, followup boolean,
 confirmed_deviations text[] not null default '{}'
);
alter table public.panel_monitor_activities enable row level security;
alter table public.panel_monitor_checks enable row level security;
alter table public.panel_monitor_answers enable row level security;
alter table public.panel_monitor_training enable row level security;
alter table public.panel_monitor_review enable row level security;
revoke all on public.panel_monitor_activities,public.panel_monitor_checks,public.panel_monitor_answers,public.panel_monitor_training,public.panel_monitor_review from public,anon,authenticated;

-- A direção do turno é lida da mesma escala usada em Gestão.
create function public.panel_monitor_lead(target_shift text)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.panel_team_members me where me.user_id=auth.uid() and
  (me.role='coordinator' or (me.sector='envase' and (me.role='supervisor' or (me.role='assistant' and me.shift=target_shift)))));
$$;
create function public.panel_monitor_inspector(target_shift text)
returns boolean language sql stable security definer set search_path='' as $$
 select target_shift in ('A','B','C') and exists(
  select 1 from public.panel_team_members me where me.user_id=auth.uid()
   and me.sector='envase' and me.shift=target_shift and
   translate(upper(coalesce(me.position,'')),'ÁÀÂÃÉÊÍÓÔÕÚÇ','AAAAEEIOOOUC')
    ~ '(^|[^A-Z0-9])OPERADOR([[:space:]]+DE[[:space:]]+[A-Z]+)*[[:space:]]+(0?2|II)([^A-Z0-9]|$)'
 );
$$;
create function public.panel_monitor_roster(target_shift text)
returns table(staff_id text,staff_name text) language plpgsql stable security definer set search_path='' as $$
begin
 if target_shift not in ('A','B','C') or not (public.panel_monitor_inspector(target_shift) or public.panel_monitor_lead(target_shift))
 then return; end if;
 return query select s.registration,s.full_name from public.panel_staff s where s.sector='envase' and s.shift=target_shift order by s.full_name,s.registration;
end;
$$;
create function public.panel_monitor_submit(target_day date,target_shift text,clean_staff text,dry_staff text,answers jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare accepted_id bigint; cn text; dn text; n text; lead_name text; refcount integer; same_record boolean; start_at timestamptz;
begin
 if not coalesce(public.panel_monitor_inspector(target_shift),false) then raise exception 'Operador 2 do turno necessário' using errcode='42501'; end if;
 if target_day is null or jsonb_typeof(answers) is distinct from 'array' or jsonb_array_length(answers) > 250
 then raise exception 'Fiscalizações inválidas' using errcode='22023'; end if;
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
 on conflict(day,shift) do nothing returning id into accepted_id;
 if accepted_id is null then
  select id,inspector=auth.uid() and clean_id=clean_staff and dry_id=dry_staff into accepted_id,same_record
   from public.panel_monitor_checks where day=target_day and shift=target_shift;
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
create function public.panel_monitor_train(target_staff text,target_activity text,done_at timestamptz)
returns void language plpgsql security definer set search_path='' as $$
declare staff_shift text;
begin
 select s.shift into staff_shift from public.panel_staff s where s.sector='envase' and s.registration=target_staff;
 if staff_shift not in ('A','B','C') or staff_shift is null or not public.panel_monitor_lead(staff_shift)
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if done_at is null or done_at>now() or not exists(select 1 from public.panel_monitor_activities where id=target_activity and area in ('limpa','seca'))
 then raise exception 'Atividade ou data inválida' using errcode='22023'; end if;
 insert into public.panel_monitor_training(registration,activity,completed_at,enrolled_by)
 values(target_staff,target_activity,done_at,auth.uid()) on conflict(registration,activity,completed_at) do nothing;
end;
$$;
create function public.panel_monitor_review_check(target_id bigint,on_time boolean,well_recorded boolean,followed_up boolean,confirmed text[])
returns void language plpgsql security definer set search_path='' as $$
declare target public.panel_monitor_checks%rowtype; has_deviations boolean;
begin
 select * into target from public.panel_monitor_checks where id=target_id;
 if target.id is null or not public.panel_monitor_lead(target.shift) or target.inspector=auth.uid()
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
create function public.panel_monitor_month(target_month date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not (public.panel_monitor_lead('A') or public.panel_monitor_lead('B') or public.panel_monitor_lead('C'))
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if target_month is null or extract(day from target_month)<>1 then raise exception 'Informe o primeiro dia do mês' using errcode='22023'; end if;
 return jsonb_build_object('catalog',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'area',area,'label',label) order by label,id),'[]') from public.panel_monitor_activities),
 'checks',coalesce((
  select jsonb_agg(jsonb_build_object('id',m.id,'day',m.day,'shift',m.shift,'leader',m.leader_name,'inspectorId',m.inspector,'inspector',m.inspector_name,
   'cleanId',m.clean_id,'clean',m.clean_name,'dryId',m.dry_id,'dry',m.dry_name,'receivedAt',m.received_at,
   'review',case when r.check_id is null then null else jsonb_build_object('timing',r.timing,'quality',r.quality,'followup',r.followup,'confirmed',r.confirmed_deviations) end,
   'answers',(select jsonb_agg(jsonb_build_object('activity',a.activity,'label',k.label,'area',k.area,'value',a.answer,'note',a.note,'at',a.inspected_at,
    'double',a.answer=0 and coalesce(a.activity=any(r.confirmed_deviations),false) and exists(select 1 from public.panel_monitor_training t
     where t.registration=case k.area when 'limpa' then m.clean_id when 'seca' then m.dry_id end
       and t.activity=a.activity and t.completed_at<=a.inspected_at)) order by a.inspected_at,a.activity)
    from public.panel_monitor_answers a join public.panel_monitor_activities k on k.id=a.activity where a.check_id=m.id)
  ) order by m.day,m.shift)
  from public.panel_monitor_checks m left join public.panel_monitor_review r on r.check_id=m.id
  where m.day>=target_month and m.day<(target_month+interval '1 month')::date and public.panel_monitor_lead(m.shift)
 ),'[]'));
end;
$$;
revoke all on function public.panel_monitor_roster(text),public.panel_monitor_submit(date,text,text,text,jsonb),public.panel_monitor_train(text,text,timestamptz),public.panel_monitor_review_check(bigint,boolean,boolean,boolean,text[]),public.panel_monitor_month(date),public.panel_monitor_lead(text),public.panel_monitor_inspector(text) from public,anon,authenticated;
grant execute on function public.panel_monitor_inspector(text),public.panel_monitor_roster(text),public.panel_monitor_submit(date,text,text,text,jsonb),public.panel_monitor_train(text,text,timestamptz),public.panel_monitor_review_check(bigint,boolean,boolean,boolean,text[]),public.panel_monitor_month(date) to authenticated;

-- Inserção da lista oficial de itens a partir da versão atual do Checklist 5s.
insert into public.panel_monitor_activities(id,area,label) values
('e|Resfriamento|Setor|0','utilidades','Resfriamento · Setor · Setor limpo e organizado (Entrada)'),
('e|Resfriamento|Setor|1','utilidades','Resfriamento · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Resfriamento|Compressor Beres|0','utilidades','Resfriamento · Compressor Bellis · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Resfriamento|Compressor Beres|1','utilidades','Resfriamento · Compressor Bellis · Limpeza e organização (5S) (Entrada)'),
('e|Resfriamento|Compressor Beres|2','utilidades','Resfriamento · Compressor Bellis · Proteções e parada de emergência ok (Entrada)'),
('e|Resfriamento|Compressor Maikala|0','utilidades','Resfriamento · Compressor Mayekawa · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Resfriamento|Compressor Maikala|1','utilidades','Resfriamento · Compressor Mayekawa · Limpeza e organização (5S) (Entrada)'),
('e|Resfriamento|Compressor Maikala|2','utilidades','Resfriamento · Compressor Mayekawa · Proteções e parada de emergência ok (Entrada)'),
('e|Resfriamento|Torres Alpina|0','utilidades','Resfriamento · Torres Alpina · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Resfriamento|Torres Alpina|1','utilidades','Resfriamento · Torres Alpina · Limpeza e organização (5S) (Entrada)'),
('e|Resfriamento|Torres Alpina|2','utilidades','Resfriamento · Torres Alpina · Proteções e parada de emergência ok (Entrada)'),
('e|Resfriamento|Mecalor|0','utilidades','Resfriamento · Mecalor · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Resfriamento|Mecalor|1','utilidades','Resfriamento · Mecalor · Limpeza e organização (5S) (Entrada)'),
('e|Resfriamento|Mecalor|2','utilidades','Resfriamento · Mecalor · Proteções e parada de emergência ok (Entrada)'),
('e|Sopradora|Setor|0','limpa','Sopradora · Setor · Setor limpo e organizado (Entrada)'),
('e|Sopradora|Setor|1','limpa','Sopradora · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Sopradora|Setor|2','limpa','Sopradora · Setor · Preforma no silo e bags de reserva conferidos (Entrada)'),
('e|Sopradora|Sopradora|0','limpa','Sopradora · Sopradora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Sopradora|Sopradora|1','limpa','Sopradora · Sopradora · Limpeza e organização (5S) (Entrada)'),
('e|Sopradora|Sopradora|2','limpa','Sopradora · Sopradora · Proteções e parada de emergência ok (Entrada)'),
('e|Sopradora|Confit|0','limpa','Sopradora · Confit · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Sopradora|Confit|1','limpa','Sopradora · Confit · Limpeza e organização (5S) (Entrada)'),
('e|Sopradora|Confit|2','limpa','Sopradora · Confit · Proteções e parada de emergência ok (Entrada)'),
('e|Sopradora|Silo de preforma|0','limpa','Sopradora · Silo de preforma · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Sopradora|Silo de preforma|1','limpa','Sopradora · Silo de preforma · Limpeza e organização (5S) (Entrada)'),
('e|Sopradora|Silo de preforma|2','limpa','Sopradora · Silo de preforma · Proteções e parada de emergência ok (Entrada)'),
('e|Sopradora|Transporte aéreo|0','limpa','Sopradora · Transporte aéreo · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Sopradora|Transporte aéreo|1','limpa','Sopradora · Transporte aéreo · Limpeza e organização (5S) (Entrada)'),
('e|Sopradora|Transporte aéreo|2','limpa','Sopradora · Transporte aéreo · Proteções e parada de emergência ok (Entrada)'),
('e|Sopradora|Preform check|0','limpa','Sopradora · Preform check · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Sopradora|Preform check|1','limpa','Sopradora · Preform check · Limpeza e organização (5S) (Entrada)'),
('e|Sopradora|Preform check|2','limpa','Sopradora · Preform check · Proteções e parada de emergência ok (Entrada)'),
('e|Enchedora|Setor|0','limpa','Enchedora · Setor · Setor limpo e organizado (Entrada)'),
('e|Enchedora|Setor|1','limpa','Enchedora · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Enchedora|Setor|2','limpa','Enchedora · Setor · Tampas abastecidas na tampadora (Entrada)'),
('e|Enchedora|Enchedora|0','limpa','Enchedora · Enchedora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Enchedora|Enchedora|1','limpa','Enchedora · Enchedora · Limpeza e organização (5S) (Entrada)'),
('e|Enchedora|Enchedora|2','limpa','Enchedora · Enchedora · Proteções e parada de emergência ok (Entrada)'),
('e|Enchedora|Tampadora|0','limpa','Enchedora · Tampadora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Enchedora|Tampadora|1','limpa','Enchedora · Tampadora · Limpeza e organização (5S) (Entrada)'),
('e|Enchedora|Tampadora|2','limpa','Enchedora · Tampadora · Proteções e parada de emergência ok (Entrada)'),
('e|Enchedora|Checkmat de saída da enchedora|0','limpa','Enchedora · Checkmat de saída da enchedora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Enchedora|Checkmat de saída da enchedora|1','limpa','Enchedora · Checkmat de saída da enchedora · Limpeza e organização (5S) (Entrada)'),
('e|Enchedora|Checkmat de saída da enchedora|2','limpa','Enchedora · Checkmat de saída da enchedora · Proteções e parada de emergência ok (Entrada)'),
('e|Enchedora|Transporte de garrafa não rotulada|0','limpa','Enchedora · Transporte de garrafa não rotulada · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Enchedora|Transporte de garrafa não rotulada|1','limpa','Enchedora · Transporte de garrafa não rotulada · Limpeza e organização (5S) (Entrada)'),
('e|Enchedora|Transporte de garrafa não rotulada|2','limpa','Enchedora · Transporte de garrafa não rotulada · Proteções e parada de emergência ok (Entrada)'),
('e|Rotuladora|Setor|0','limpa','Rotuladora · Setor · Setor limpo e organizado (Entrada)'),
('e|Rotuladora|Setor|1','limpa','Rotuladora · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Rotuladora|Setor|2','limpa','Rotuladora · Setor · Rótulos nos 2 agregados (2 pratos cada) e cola abastecida (Entrada)'),
('e|Rotuladora|Rotuladora|0','limpa','Rotuladora · Rotuladora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Rotuladora|Rotuladora|1','limpa','Rotuladora · Rotuladora · Limpeza e organização (5S) (Entrada)'),
('e|Rotuladora|Rotuladora|2','limpa','Rotuladora · Rotuladora · Proteções e parada de emergência ok (Entrada)'),
('e|Rotuladora|Checkmat da rotuladora|0','limpa','Rotuladora · Checkmat da rotuladora · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Rotuladora|Checkmat da rotuladora|1','limpa','Rotuladora · Checkmat da rotuladora · Limpeza e organização (5S) (Entrada)'),
('e|Rotuladora|Checkmat da rotuladora|2','limpa','Rotuladora · Checkmat da rotuladora · Proteções e parada de emergência ok (Entrada)'),
('e|Rotuladora|Transporte de garrafas rotuladas|0','limpa','Rotuladora · Transporte de garrafas rotuladas · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Rotuladora|Transporte de garrafas rotuladas|1','limpa','Rotuladora · Transporte de garrafas rotuladas · Limpeza e organização (5S) (Entrada)'),
('e|Rotuladora|Transporte de garrafas rotuladas|2','limpa','Rotuladora · Transporte de garrafas rotuladas · Proteções e parada de emergência ok (Entrada)'),
('e|Encaixotadora|Setor|0','seca','Encaixotadora · Setor · Setor limpo e organizado (Entrada)'),
('e|Encaixotadora|Setor|1','seca','Encaixotadora · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Encaixotadora|Setor|2','seca','Encaixotadora · Setor · Caixas (pallets) e cola disponíveis (Entrada)'),
('e|Encaixotadora|Variopac|0','seca','Encaixotadora · Variopac · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Encaixotadora|Variopac|1','seca','Encaixotadora · Variopac · Limpeza e organização (5S) (Entrada)'),
('e|Encaixotadora|Variopac|2','seca','Encaixotadora · Variopac · Proteções e parada de emergência ok (Entrada)'),
('e|Encaixotadora|Variopac|qualidade-caixa','seca','Encaixotadora · Variopac · Caixa bem montada na saída da Variopac, com todas as abas fechadas e sem abertura. (Entrada)'),
('e|Encaixotadora|Transporte de caixas|0','seca','Encaixotadora · Transporte de caixas · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Encaixotadora|Transporte de caixas|1','seca','Encaixotadora · Transporte de caixas · Limpeza e organização (5S) (Entrada)'),
('e|Encaixotadora|Transporte de caixas|2','seca','Encaixotadora · Transporte de caixas · Proteções e parada de emergência ok (Entrada)'),
('e|Paletizador|Setor|0','seca','Paletizador · Setor · Setor limpo e organizado (Entrada)'),
('e|Paletizador|Setor|1','seca','Paletizador · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Paletizador|Setor|2','seca','Paletizador · Setor · Pallets disponíveis para o magazine (Entrada)'),
('e|Paletizador|Paletizador|0','seca','Paletizador · Paletizador · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Paletizador|Paletizador|1','seca','Paletizador · Paletizador · Limpeza e organização (5S) (Entrada)'),
('e|Paletizador|Paletizador|2','seca','Paletizador · Paletizador · Proteções e parada de emergência ok (Entrada)'),
('e|Paletizador|Magazine de pallet|0','seca','Paletizador · Magazine de pallet · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Paletizador|Magazine de pallet|1','seca','Paletizador · Magazine de pallet · Limpeza e organização (5S) (Entrada)'),
('e|Paletizador|Magazine de pallet|2','seca','Paletizador · Magazine de pallet · Proteções e parada de emergência ok (Entrada)'),
('e|Robopac|Setor|0','seca','Robopac · Setor · Setor limpo e organizado (Entrada)'),
('e|Robopac|Setor|1','seca','Robopac · Setor · Piso livre de vazamentos e obstruções (Entrada)'),
('e|Robopac|Setor|2','seca','Robopac · Setor · Bobinas de stretch disponíveis (Entrada)'),
('e|Robopac|Robopac (estrechador)|0','seca','Robopac · Robopac (estrechador) · Sem alarmes, ruídos ou vazamentos (Entrada)'),
('e|Robopac|Robopac (estrechador)|1','seca','Robopac · Robopac (estrechador) · Limpeza e organização (5S) (Entrada)'),
('e|Robopac|Robopac (estrechador)|2','seca','Robopac · Robopac (estrechador) · Proteções e parada de emergência ok (Entrada)'),
('s|Resfriamento|Setor|0','utilidades','Resfriamento · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Resfriamento|Compressor Beres|0','utilidades','Resfriamento · Compressor Bellis · Equipamento limpo e sem pendências (Saída)'),
('s|Resfriamento|Compressor Beres|1','utilidades','Resfriamento · Compressor Bellis · Anomalias registradas para o próximo turno (Saída)'),
('s|Resfriamento|Compressor Maikala|0','utilidades','Resfriamento · Compressor Mayekawa · Equipamento limpo e sem pendências (Saída)'),
('s|Resfriamento|Compressor Maikala|1','utilidades','Resfriamento · Compressor Mayekawa · Anomalias registradas para o próximo turno (Saída)'),
('s|Resfriamento|Torres Alpina|0','utilidades','Resfriamento · Torres Alpina · Equipamento limpo e sem pendências (Saída)'),
('s|Resfriamento|Torres Alpina|1','utilidades','Resfriamento · Torres Alpina · Anomalias registradas para o próximo turno (Saída)'),
('s|Resfriamento|Mecalor|0','utilidades','Resfriamento · Mecalor · Equipamento limpo e sem pendências (Saída)'),
('s|Resfriamento|Mecalor|1','utilidades','Resfriamento · Mecalor · Anomalias registradas para o próximo turno (Saída)'),
('s|Sopradora|Setor|0','limpa','Sopradora · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Sopradora|Setor|1','limpa','Sopradora · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Sopradora|Sopradora|0','limpa','Sopradora · Sopradora · Equipamento limpo e sem pendências (Saída)'),
('s|Sopradora|Sopradora|1','limpa','Sopradora · Sopradora · Anomalias registradas para o próximo turno (Saída)'),
('s|Sopradora|Confit|0','limpa','Sopradora · Confit · Equipamento limpo e sem pendências (Saída)'),
('s|Sopradora|Confit|1','limpa','Sopradora · Confit · Anomalias registradas para o próximo turno (Saída)'),
('s|Sopradora|Silo de preforma|0','limpa','Sopradora · Silo de preforma · Equipamento limpo e sem pendências (Saída)'),
('s|Sopradora|Silo de preforma|1','limpa','Sopradora · Silo de preforma · Anomalias registradas para o próximo turno (Saída)'),
('s|Sopradora|Transporte aéreo|0','limpa','Sopradora · Transporte aéreo · Equipamento limpo e sem pendências (Saída)'),
('s|Sopradora|Transporte aéreo|1','limpa','Sopradora · Transporte aéreo · Anomalias registradas para o próximo turno (Saída)'),
('s|Sopradora|Preform check|0','limpa','Sopradora · Preform check · Equipamento limpo e sem pendências (Saída)'),
('s|Sopradora|Preform check|1','limpa','Sopradora · Preform check · Anomalias registradas para o próximo turno (Saída)'),
('s|Enchedora|Setor|0','limpa','Enchedora · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Enchedora|Setor|1','limpa','Enchedora · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Enchedora|Enchedora|0','limpa','Enchedora · Enchedora · Equipamento limpo e sem pendências (Saída)'),
('s|Enchedora|Enchedora|1','limpa','Enchedora · Enchedora · Anomalias registradas para o próximo turno (Saída)'),
('s|Enchedora|Tampadora|0','limpa','Enchedora · Tampadora · Equipamento limpo e sem pendências (Saída)'),
('s|Enchedora|Tampadora|1','limpa','Enchedora · Tampadora · Anomalias registradas para o próximo turno (Saída)'),
('s|Enchedora|Checkmat de saída da enchedora|0','limpa','Enchedora · Checkmat de saída da enchedora · Equipamento limpo e sem pendências (Saída)'),
('s|Enchedora|Checkmat de saída da enchedora|1','limpa','Enchedora · Checkmat de saída da enchedora · Anomalias registradas para o próximo turno (Saída)'),
('s|Enchedora|Transporte de garrafa não rotulada|0','limpa','Enchedora · Transporte de garrafa não rotulada · Equipamento limpo e sem pendências (Saída)'),
('s|Enchedora|Transporte de garrafa não rotulada|1','limpa','Enchedora · Transporte de garrafa não rotulada · Anomalias registradas para o próximo turno (Saída)'),
('s|Rotuladora|Setor|0','limpa','Rotuladora · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Rotuladora|Setor|1','limpa','Rotuladora · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Rotuladora|Rotuladora|0','limpa','Rotuladora · Rotuladora · Equipamento limpo e sem pendências (Saída)'),
('s|Rotuladora|Rotuladora|1','limpa','Rotuladora · Rotuladora · Anomalias registradas para o próximo turno (Saída)'),
('s|Rotuladora|Checkmat da rotuladora|0','limpa','Rotuladora · Checkmat da rotuladora · Equipamento limpo e sem pendências (Saída)'),
('s|Rotuladora|Checkmat da rotuladora|1','limpa','Rotuladora · Checkmat da rotuladora · Anomalias registradas para o próximo turno (Saída)'),
('s|Rotuladora|Transporte de garrafas rotuladas|0','limpa','Rotuladora · Transporte de garrafas rotuladas · Equipamento limpo e sem pendências (Saída)'),
('s|Rotuladora|Transporte de garrafas rotuladas|1','limpa','Rotuladora · Transporte de garrafas rotuladas · Anomalias registradas para o próximo turno (Saída)'),
('s|Encaixotadora|Setor|0','seca','Encaixotadora · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Encaixotadora|Setor|1','seca','Encaixotadora · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Encaixotadora|Variopac|0','seca','Encaixotadora · Variopac · Equipamento limpo e sem pendências (Saída)'),
('s|Encaixotadora|Variopac|1','seca','Encaixotadora · Variopac · Anomalias registradas para o próximo turno (Saída)'),
('s|Encaixotadora|Transporte de caixas|0','seca','Encaixotadora · Transporte de caixas · Equipamento limpo e sem pendências (Saída)'),
('s|Encaixotadora|Transporte de caixas|1','seca','Encaixotadora · Transporte de caixas · Anomalias registradas para o próximo turno (Saída)'),
('s|Paletizador|Setor|0','seca','Paletizador · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Paletizador|Setor|1','seca','Paletizador · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Paletizador|Paletizador|0','seca','Paletizador · Paletizador · Equipamento limpo e sem pendências (Saída)'),
('s|Paletizador|Paletizador|1','seca','Paletizador · Paletizador · Anomalias registradas para o próximo turno (Saída)'),
('s|Paletizador|Magazine de pallet|0','seca','Paletizador · Magazine de pallet · Equipamento limpo e sem pendências (Saída)'),
('s|Paletizador|Magazine de pallet|1','seca','Paletizador · Magazine de pallet · Anomalias registradas para o próximo turno (Saída)'),
('s|Robopac|Setor|0','seca','Robopac · Setor · Setor limpo e descarte segregado (Saída)'),
('s|Robopac|Setor|1','seca','Robopac · Setor · Insumos remanescentes conferidos e informados ao próximo turno (Saída)'),
('s|Robopac|Robopac (estrechador)|0','seca','Robopac · Robopac (estrechador) · Equipamento limpo e sem pendências (Saída)'),
('s|Robopac|Robopac (estrechador)|1','seca','Robopac · Robopac (estrechador) · Anomalias registradas para o próximo turno (Saída)');

commit;
