-- Step 5: accurate per-conversation unread counts and total chat badge.
-- The function can only report messages addressed to the authenticated caller.
begin;

create or replace function public.sp_chat_unread_counts()
returns table(other_id uuid, unread_count bigint)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select m.sender_id as other_id, count(*)::bigint as unread_count
  from public.sp_messages m
  where auth.uid() is not null
    and m.receiver_id = auth.uid()
    and m.read_at is null
    and not exists (
      select 1
      from public.sp_chat_clears c
      where c.user_id = auth.uid()
        and c.other_id = m.sender_id
        and m.created_at <= c.cleared_at
    )
  group by m.sender_id;
$$;

revoke all on function public.sp_chat_unread_counts() from public, anon;
grant execute on function public.sp_chat_unread_counts() to authenticated;

insert into public.sp_schema_versions (version, name)
values ('049', 'Chat: accurate unread counts and badge synchronization')
on conflict (version) do update set name = excluded.name, applied_at = now();

commit;
