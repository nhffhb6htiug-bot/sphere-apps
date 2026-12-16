begin;
create or replace function public.sp_core_role(p_user uuid default auth.uid())
returns text language sql stable security definer set search_path = public as $$
  select upper(btrim(role)) from public.profiles where id = p_user;
$$;
create or replace function public.sp_core_has_role(p_role text, p_user uuid default auth.uid())
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.sp_core_role(p_user) = upper(btrim(p_role)), false);
$$;
create or replace function public.sp_core_status()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  return jsonb_build_object(
    'clients',(select count(*) from public.profiles where upper(btrim(role))='CLIENT'),
    'editors',(select count(*) from public.profiles where upper(btrim(role))='EDITOR'),
    'verified_editors',(select count(*) from public.profiles where upper(btrim(role))='EDITOR' and is_verified is true),
    'admins',(select count(*) from public.profiles where upper(btrim(role))='ADMIN'),
    'no_role',(select count(*) from public.profiles where role is null or upper(btrim(role)) not in ('CLIENT','EDITOR','ADMIN')),
    'jobs',(select count(*) from public.sp_jobs),
    'messages',(select count(*) from public.sp_messages),
    'parts',coalesce((select jsonb_agg(jsonb_build_object('version',v.version,'name',v.name,'at',v.applied_at) order by v.version) from public.sp_schema_versions v),'[]'::jsonb),
    'db_time',now()
  );
end $$;
revoke all on function public.sp_core_role(uuid) from public, anon;
revoke all on function public.sp_core_has_role(text,uuid) from public, anon;
revoke all on function public.sp_core_status() from public, anon;
grant execute on function public.sp_core_role(uuid) to authenticated;
grant execute on function public.sp_core_has_role(text,uuid) to authenticated;
grant execute on function public.sp_core_status() to authenticated;
insert into public.sp_schema_versions(version,name)
values ('002','Foundation (roles, guard, system status)')
on conflict(version) do update set applied_at=now();
commit;
