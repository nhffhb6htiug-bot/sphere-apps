-- Remove the incorrect insert-time delivery receipt.
-- delivered_at must only be set by the recipient's authenticated device after it
-- reconnects and acknowledges pending messages (markDelivered in the app).
drop trigger if exists zzzz_sp_messages_server_delivery_receipt on public.sp_messages;
drop function if exists public.sp_messages_server_delivery_receipt();