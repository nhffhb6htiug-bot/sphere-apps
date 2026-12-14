-- Sphere Chat message reactions
create table if not exists public.sp_message_reactions (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.sp_messages(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  emoji text not null check (char_length(emoji) between 1 and 16),
  created_at timestamptz not null default now(),
  constraint sp_message_reactions_message_user_key unique (message_id, user_id)
);
create index if not exists sp_message_reactions_message_id_idx
  on public.sp_message_reactions(message_id);
alter table public.sp_message_reactions enable row level security;
grant select, insert, update, delete on public.sp_message_reactions to authenticated;
drop policy if exists "Participants can read message reactions" on public.sp_message_reactions;
create policy "Participants can read message reactions"
on public.sp_message_reactions for select to authenticated
using (exists (
  select 1 from public.sp_messages m
  where m.id = message_id and auth.uid() in (m.sender_id, m.receiver_id)
));
drop policy if exists "Users can add own message reactions" on public.sp_message_reactions;
create policy "Users can add own message reactions"
on public.sp_message_reactions for insert to authenticated
with check (
  user_id = auth.uid()
  and exists (
    select 1 from public.sp_messages m
    where m.id = message_id and auth.uid() in (m.sender_id, m.receiver_id)
  )
);
drop policy if exists "Users can change own message reactions" on public.sp_message_reactions;
create policy "Users can change own message reactions"
on public.sp_message_reactions for update to authenticated
using (user_id = auth.uid())
with check (
  user_id = auth.uid()
  and exists (
    select 1 from public.sp_messages m
    where m.id = message_id and auth.uid() in (m.sender_id, m.receiver_id)
  )
);
drop policy if exists "Users can remove own message reactions" on public.sp_message_reactions;
create policy "Users can remove own message reactions"
on public.sp_message_reactions for delete to authenticated
using (user_id = auth.uid());
alter table public.sp_message_reactions replica identity full;
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sp_message_reactions'
  ) then
    alter publication supabase_realtime add table public.sp_message_reactions;
  end if;
end $$;
