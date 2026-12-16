-- Fix: profiles has a categories[] column, not a category column.
-- The previous Pro job-alert trigger referenced p.category and caused
-- job posting to fail with "column p.category does not exist".
create or replace function public.sp_pro_job_alert()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
begin
  if NEW.status = 'open'
     and coalesce((public.sp_mon_cfg('pro')->'benefits'->>'priority_alerts')::boolean, false) then
    insert into public.sp_notifications (user_id, title, body)
    select p.id,
           '⭐ New job for you',
           '"' || coalesce(nullif(NEW.title, ''), NEW.category, 'New job') || '" — ₹' || coalesce(NEW.budget, 0) || '. Bid early!'
      from public.profiles p
      join public.sp_subscriptions s
        on s.user_id = p.id
       and s.status = 'active'
       and s.current_period_end > now()
     where p.id <> NEW.client_id
       and NEW.category = any(coalesce(p.categories, '{}'::text[]))
     limit 100;
  end if;
  return null;
end
$function$;
