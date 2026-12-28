-- Enable native FCM only for users who have registered an Android token.
-- Restrict direct notification inserts so public clients cannot use push delivery to spam other users.
begin;
revoke insert on public.sp_notifications from anon, authenticated;

create or replace function sphere_private.sp_fcm_mark_pending()
returns trigger
language plpgsql
security definer
set search_path = public, sphere_private
as $$
begin
  if NEW.push_status in ('disabled','none') and NEW.user_id is not null
     and exists (select 1 from public.sp_fcm_tokens d where d.user_id = NEW.user_id) then
    NEW.push_status := 'pending';
  end if;
  return NEW;
end
$$;
revoke all on function sphere_private.sp_fcm_mark_pending() from public, anon, authenticated;
drop trigger if exists zzz_sp_fcm_mark_pending on public.sp_notifications;
create trigger zzz_sp_fcm_mark_pending
before insert on public.sp_notifications
for each row execute function sphere_private.sp_fcm_mark_pending();

insert into public.sp_schema_versions(version,name)
values ('066','Queue push notifications only for registered native FCM devices')
on conflict (version) do update set applied_at=now();
commit;
