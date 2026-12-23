-- Step 8: enable private chat access and Supabase Realtime delivery.
-- Only chat participants can read a message; only the receiver can update receipts.
begin;

alter table public.sp_messages enable row level security;
revoke all on public.sp_messages from anon, authenticated;
grant select, insert on public.sp_messages to authenticated;
grant update (delivered_at, read_at) on public.sp_messages to authenticated;

drop policy if exists sp_messages_participant_read on public.sp_messages;
create policy sp_messages_participant_read
  on public.sp_messages for select to authenticated
  using (sender_id = (select auth.uid()) or receiver_id = (select auth.uid()));

drop policy if exists sp_messages_sender_insert on public.sp_messages;
create policy sp_messages_sender_insert
  on public.sp_messages for insert to authenticated
  with check (sender_id = (select auth.uid()) and receiver_id <> (select auth.uid()));

drop policy if exists sp_messages_receiver_receipts on public.sp_messages;
create policy sp_messages_receiver_receipts
  on public.sp_messages for update to authenticated
  using (receiver_id = (select auth.uid()))
  with check (receiver_id = (select auth.uid()));

alter table public.sp_chat_clears enable row level security;
revoke all on public.sp_chat_clears from anon, authenticated;
grant select, insert on public.sp_chat_clears to authenticated;
grant update (cleared_at) on public.sp_chat_clears to authenticated;

drop policy if exists sp_chat_clears_own_read on public.sp_chat_clears;
create policy sp_chat_clears_own_read
  on public.sp_chat_clears for select to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists sp_chat_clears_own_insert on public.sp_chat_clears;
create policy sp_chat_clears_own_insert
  on public.sp_chat_clears for insert to authenticated
  with check (user_id = (select auth.uid()));

drop policy if exists sp_chat_clears_own_update on public.sp_chat_clears;
create policy sp_chat_clears_own_update
  on public.sp_chat_clears for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

alter publication supabase_realtime add table public.sp_messages;

insert into public.sp_schema_versions (version, name)
values ('050', 'Chat: participant-only access and Realtime publication')
on conflict (version) do update set name = excluded.name, applied_at = now();

commit;