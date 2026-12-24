-- Cancellation is a non-payment terminal state. Do not classify it as paid.
create or replace function public.sp_pay_status_of(p_status text, p_payment text)
returns text
language sql
immutable
set search_path = public, extensions
as $function$
  select case
    when p_status = 'refunded' or coalesce(p_payment, '') ilike '%refund%' then 'refunded'
    when p_payment = 'cancelled' and p_status = 'closed' then null
    when coalesce(p_payment, '') in ('escrow-held', 'paid', 'captured', 'held')
      or p_status in ('in-progress', 'delivered', 'approved', 'closed') then 'paid'
    when p_status = 'payment-pending' then 'pending'
    else null end;
$function$;