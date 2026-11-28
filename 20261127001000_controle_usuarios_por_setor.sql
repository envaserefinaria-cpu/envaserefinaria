begin;

create function public.panel_manage_sector_list(target_sector text)
returns table(user_id uuid,email text,name text,role text,sector text,approved boolean,confirmed boolean)
language plpgsql stable security definer set search_path=''
as $$
begin
 if target_sector is null or target_sector not in ('envase','refinaria') then
  raise exception 'Setor inválido' using errcode='22023';
 end if;

 return query
 select account.user_id,account.email,account.name,account.role,
        case when profile.role='management' then null else account.sector end,
        account.approved,account.confirmed
 from public.panel_manage_list() account
 left join public.panel_profiles profile on profile.user_id=account.user_id
 where profile.role='management'
    or account.sector=target_sector
    or (account.role='management' and account.sector is null)
 order by account.email;
end;
$$;

revoke all on function public.panel_manage_sector_list(text) from public,anon,authenticated;
grant execute on function public.panel_manage_sector_list(text) to authenticated;

commit;
