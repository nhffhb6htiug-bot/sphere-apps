-- Restore the missing private chat-media bucket in the current production project.
-- Uploads are limited to each authenticated user's own folder. Reads require
-- an existing chat message and participant membership.
begin;
insert into storage.buckets (id, name, public, file_size_limit)
values ('sphere-chat', 'sphere-chat', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = 52428800;
drop policy if exists sp_chat_media_upload_own on storage.objects;
create policy sp_chat_media_upload_own on storage.objects for insert to authenticated
with check (bucket_id = 'sphere-chat' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists sp_chat_media_read_participant on storage.objects;
create policy sp_chat_media_read_participant on storage.objects for select to authenticated
using (bucket_id = 'sphere-chat' and exists (
  select 1 from public.sp_messages m
  where m.media_path = storage.objects.name
    and (m.sender_id = (select auth.uid()) or m.receiver_id = (select auth.uid()))
));
drop policy if exists sp_chat_media_delete_own on storage.objects;
create policy sp_chat_media_delete_own on storage.objects for delete to authenticated
using (bucket_id = 'sphere-chat' and (storage.foldername(name))[1] = (select auth.uid())::text);
commit;