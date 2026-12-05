begin;

-- Escala 5x2+4x2: 5 dias trabalhados, 2 folgas, 4 dias trabalhados, 2 folgas.
-- Ponto inicial fixo: 01/12/2026 = primeiro dia trabalhado.
create or replace function public.panel_workday_5x2_4x2(target_day date)
returns boolean
language sql
stable
set search_path=''
as $$
 select target_day is not null
   and ((target_day - date '2026-12-01') % 13)::integer in (0,1,2,3,4,7,8,9,10);
$$;

comment on function public.panel_workday_5x2_4x2(date)
is 'Retorna true para dias trabalhados no ciclo 5x2+4x2 iniciado em 01/12/2026.';

revoke all on function public.panel_workday_5x2_4x2(date)
  from public, anon, authenticated;
grant execute on function public.panel_workday_5x2_4x2(date)
  to authenticated;

commit;
