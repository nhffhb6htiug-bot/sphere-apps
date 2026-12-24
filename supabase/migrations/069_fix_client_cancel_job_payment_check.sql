-- Sphere: fix client project cancellation against the current payment schema.
-- sp_jobs intentionally has no razorpay_payment_id column; payment truth lives in sp_payments.
create or replace function public.sp_client_cancel_job(p_job uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  j record;
  payment_state text;
  n int := 0;
begin
  if me is null then
    raise exception 'Please log in.';
  end if;

  select id, client_id, status, title, category, assigned_editor
    into j
    from public.sp_jobs
   where id = p_job
   for update;

  if not found then
    raise exception 'Project not found.';
  end if;

  if j.client_id is distinct from me then
    raise exception 'This is not your project.';
  end if;

  if j.status = 'cancelled' then
    return jsonb_build_object('ok', true, 'already', true);
  end if;

  if j.status not in ('open', 'negotiating', 'payment-pending') then
    raise exception 'This project can no longer be cancelled — the work has started. If something is wrong, open a dispute from the project.';
  end if;

  select p.status
    into payment_state
    from public.sp_payments p
   where p.job_id = p_job
   limit 1;

  if payment_state in ('paid', 'refunded')
     or public.sp_pay_status_of(j.status, (select sj.payment_status from public.sp_jobs sj where sj.id = p_job)) = 'paid' then
    raise exception 'This project has a payment and can no longer be cancelled. If something is wrong, open a dispute from the project.';
  end if;

  update public.sp_jobs
     set status = 'cancelled'
   where id = p_job;

  insert into public.sp_notifications (user_id, title, body, category, job_id)
  select distinct x.editor_id,
         'Project cancelled',
         'The client cancelled "' || coalesce(nullif(j.title, ''), j.category, 'a project') || '".',
         'general',
         p_job
    from (
      select j.assigned_editor as editor_id
      union
      select a.editor_id
        from public.sp_applications a
       where a.job_id = p_job
    ) x
   where x.editor_id is not null
     and x.editor_id <> me;

  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'notified', n);
end
$$;

revoke all on function public.sp_client_cancel_job(uuid) from public, anon;
grant execute on function public.sp_client_cancel_job(uuid) to authenticated;
