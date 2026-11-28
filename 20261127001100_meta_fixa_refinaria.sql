begin;

create or replace function public.panel_check_monthly_goals(target_sector text, target_month text)
returns void language plpgsql security definer set search_path = ''
as $$
begin
  if target_sector is null or target_sector not in ('envase','refinaria')
    or target_month is null or left(target_month,4)='0000' or target_month !~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
    or not exists (
      select 1 from public.panel_profiles p where p.user_id = auth.uid() and p.approved
        and (p.role = 'management' or p.sector = target_sector)
    ) then
    return;
  end if;

  with stages(stage, label, product) as (
    select * from (values
      ('envase', 'Envase', ''),
      ('919', 'Refinaria · Degomagem', 'oleo de soja neutro seco'),
      ('1043', 'Refinaria · Branqueamento', 'oleo de soja branqueado - nb'),
      ('559', 'Refinaria · Desodorização', 'oleo de soja branq/desodorizado - nbd')
    ) as s(code, name, material) where (code = 'envase') = (target_sector = 'envase')
  ), days as (
    select s.stage, sum((r.payload->>'q')::numeric) as actual
    from public.panel_records r join stages s on (s.stage = 'envase' or (
      public.panel_staff_name_key(r.payload->>'u') = 'kg'
      and public.panel_staff_name_key(r.payload->>'p') = s.product
      and (r.payload->>'process' is null or r.payload->>'process' = s.stage)
    ))
    where r.sector = target_sector and r.kind = 'producao' and r.payload->>'n' = '203'
      and r.payload->>'d' ~ ('^' || target_month || '-[0-9]{2}$')
      and r.payload->>'t' in ('1','2','3') and jsonb_typeof(r.payload->'q') = 'number'
    group by s.stage, r.payload->>'d' having count(distinct r.payload->>'t') = 3
  ), plans as (
    select 'envase'::text as stage, sum((r.payload->>'quantity')::numeric) as target
    from public.panel_records r
    where target_sector = 'envase' and r.sector = target_sector and r.kind = 'ordem'
      and r.source_id ~ ('^' || target_month || '-[0-9]{2}$')
      and jsonb_typeof(r.payload->'quantity') = 'number'
      and r.payload->'deleted' is distinct from 'true'::jsonb
    union all
    select s.stage, 750000 * extract(day from ((target_month || '-01')::date + interval '1 month - 1 day'))
    from stages s where target_sector = 'refinaria'
  ), announced as (
    insert into public.panel_reached_goals (sector, month, stage)
    select target_sector, target_month, d.stage
    from days d join plans p using (stage)
    where p.target > 0 group by d.stage, p.target having sum(d.actual) >= p.target
    on conflict do nothing returning stage
  )
  insert into public.panel_notices (recipient_id, kind, sector, subject, body)
  select p.user_id, 'goal', target_sector, 'Meta mensal batida · ' || s.label,
    case when target_sector = 'envase' then 'A produção realizada atingiu a ordem cadastrada de '
      else 'A produção realizada atingiu a meta de 750 t por dia no acumulado de ' end ||
    right(target_month, 2) || '/' || left(target_month, 4) || '.'
  from announced a join stages s using (stage)
  cross join public.panel_profiles p where p.approved;
end;
$$;

commit;
