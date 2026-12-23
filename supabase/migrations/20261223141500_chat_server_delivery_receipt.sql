-- WhatsApp-style server delivery receipt.
-- A message gets its delivery tick once Sphere has safely accepted and stored it.
-- Held messages are excluded until moderation releases them.
create or replace function public.sp_messages_server_delivery_receipt()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if coalesce(NEW.mod_status, 'ok') <> 'held' then
    NEW.delivered_at := coalesce(NEW.delivered_at, now());
  end if;
  return NEW;
end;
$$;

drop trigger if exists zzzz_sp_messages_server_delivery_receipt on public.sp_messages;
create trigger zzzz_sp_messages_server_delivery_receipt
before insert on public.sp_messages
for each row
execute function public.sp_messages_server_delivery_receipt();
