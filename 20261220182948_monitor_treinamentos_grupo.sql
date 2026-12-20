begin;

create function public.panel_monitor_train_group(target_shift text,staff_ids text[],target_activity text,done_at timestamptz)
returns integer language plpgsql security definer set search_path='' as $$
declare matched integer; inserted integer;
begin
 if target_shift is null or target_shift not in ('A','B','C') or not public.panel_monitor_lead(target_shift)
 then raise exception 'Gestão do turno necessária' using errcode='42501'; end if;
 if coalesce(cardinality(staff_ids),0) not between 1 and 100
  or done_at is null or done_at>now()
  or not exists(select 1 from public.panel_monitor_activities a where a.id=target_activity and a.area in ('limpa','seca'))
 then raise exception 'Confira os participantes, a atividade e a data de conclusão' using errcode='22023'; end if;
 select count(*) into matched from public.panel_staff s
 where s.registration=any(staff_ids) and s.sector='envase' and s.shift=target_shift;
 if matched<>cardinality(staff_ids)
 then raise exception 'Selecione colaboradores distintos do turno autorizado' using errcode='22023'; end if;
 insert into public.panel_monitor_training(registration,activity,completed_at,enrolled_by)
 select s.registration,target_activity,done_at,auth.uid()
 from public.panel_staff s where s.registration=any(staff_ids) and s.sector='envase' and s.shift=target_shift
 on conflict(registration,activity,completed_at) do nothing;
 get diagnostics inserted=row_count;
 return inserted;
end;
$$;

create function public.panel_monitor_training_history(target_shift text,target_staff text)
returns table(activity_label text, area text, completed_at timestamptz)
language plpgsql stable security definer set search_path='' as $$
begin
 if target_shift is null or target_shift not in ('A','B','C') or not public.panel_monitor_lead(target_shift)
  or not exists(select 1 from public.panel_staff s where s.registration=target_staff and s.sector='envase' and s.shift=target_shift)
 then raise exception 'Acesso restrito à gestão do turno do colaborador' using errcode='42501'; end if;
 return query select a.label,a.area,t.completed_at from public.panel_monitor_training t
 join public.panel_monitor_activities a on a.id=t.activity where t.registration=target_staff
 order by t.completed_at desc,t.id desc;
end;
$$;

revoke all on function public.panel_monitor_train_group(text,text[],text,timestamptz),public.panel_monitor_training_history(text,text) from public,anon,authenticated;
grant execute on function public.panel_monitor_train_group(text,text[],text,timestamptz),public.panel_monitor_training_history(text,text) to authenticated;
commit;
