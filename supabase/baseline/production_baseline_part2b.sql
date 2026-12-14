-- SPHERE PRODUCTION RECOVERY BASELINE — PART 2B
-- Scope: verified staging index definitions + explicitly agreed new component contracts.
-- DRAFT ONLY. Do not apply until reviewed against the target production schema.
-- Dependencies: public.profiles, public.sp_core_has_role(text, uuid),
--               sphere_private.push_config (created by migration 037).
-- No storage policies or unrelated application RPCs are included.

begin;

-- ---------------------------------------------------------------------------
-- 1) Four unique indexes: exact predicates read from staging pg_indexes.
--    Only the index names are normalized for production.
-- ---------------------------------------------------------------------------
create unique index if not exists sp_change_requests_one_active_per_job
  on public.sp_change_requests using btree (job_id)
  where (status = any (array['pending'::text, 'accepted_awaiting_payment'::text]));

create unique index if not exists sp_disputes_one_open_case_per_job
  on public.sp_disputes using btree (job_id)
  where (status = 'open'::text);

create unique index if not exists sp_project_extensions_one_pending_per_job
  on public.sp_project_extensions using btree (job_id)
  where (status = 'pending'::text);

create unique index if not exists sp_revisions_one_active_per_job
  on public.sp_revisions using btree (job_id)
  where (status = any (array['open'::text, 'awaiting_payment'::text]));

-- ---------------------------------------------------------------------------
-- 2) sp_schema_versions: authenticated admins may read; service_role may
--    operate. Ordinary authenticated users receive no access.
-- ---------------------------------------------------------------------------
alter table public.sp_schema_versions enable row level security;

drop policy if exists sp_schema_versions_read on public.sp_schema_versions;
drop policy if exists sp_schema_versions_admin_read on public.sp_schema_versions;
drop policy if exists sp_schema_versions_service_role_all on public.sp_schema_versions;

create policy sp_schema_versions_admin_read
  on public.sp_schema_versions
  for select to authenticated
  using (public.sp_core_has_role('ADMIN'));

create policy sp_schema_versions_service_role_all
  on public.sp_schema_versions
  for all to service_role
  using (true) with check (true);

revoke all on table public.sp_schema_versions from anon, authenticated;
grant select on table public.sp_schema_versions to authenticated;
grant all on table public.sp_schema_versions to service_role;

-- ---------------------------------------------------------------------------
-- 3) AI usage ledger: service_role only, one counter per user/day.
-- ---------------------------------------------------------------------------
create table if not exists public.sp_ai_usage (
  user_id uuid not null references public.profiles(id) on delete cascade,
  day date not null,
  count integer not null default 0 check (count >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint sp_ai_usage_user_day_key unique (user_id, day)
);

alter table public.sp_ai_usage enable row level security;
drop policy if exists sp_ai_usage_service_role_all on public.sp_ai_usage;
create policy sp_ai_usage_service_role_all
  on public.sp_ai_usage
  for all to service_role
  using (true) with check (true);

revoke all on table public.sp_ai_usage from anon, authenticated;
grant all on table public.sp_ai_usage to service_role;

-- ---------------------------------------------------------------------------
-- 4) Client error intake. The BEFORE trigger masks common PII/token patterns
--    and enforces a rolling limit of 20 rows per user per 10 minutes.
-- ---------------------------------------------------------------------------
create table if not exists public.sp_client_errors (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  message text not null default '',
  source text,
  line integer,
  stack text,
  page text,
  app_version text,
  app_env text,
  ua text,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete set null
);

create index if not exists sp_client_errors_at_idx
  on public.sp_client_errors (at desc);
create index if not exists sp_client_errors_user_at_idx
  on public.sp_client_errors (user_id, at desc);

alter table public.sp_client_errors enable row level security;
drop policy if exists sp_client_errors_owner_insert on public.sp_client_errors;
drop policy if exists sp_client_errors_admin_read on public.sp_client_errors;
drop policy if exists sp_client_errors_service_role_all on public.sp_client_errors;

create policy sp_client_errors_owner_insert
  on public.sp_client_errors
  for insert to authenticated
  with check (user_id = auth.uid());

create policy sp_client_errors_admin_read
  on public.sp_client_errors
  for select to authenticated
  using (public.sp_core_has_role('ADMIN'));

create policy sp_client_errors_service_role_all
  on public.sp_client_errors
  for all to service_role
  using (true) with check (true);

revoke all on table public.sp_client_errors from anon, authenticated;
grant insert on table public.sp_client_errors to authenticated;
grant select on table public.sp_client_errors to authenticated;
grant all on table public.sp_client_errors to service_role;
grant usage, select on sequence public.sp_client_errors_id_seq to authenticated, service_role;

create or replace function public.sp_client_errors_mask_and_limit()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  recent_count integer;
begin
  if new.user_id is null then
    raise exception 'A signed-in user is required to submit a client error.';
  end if;

  -- Mask email addresses, phone-like digit sequences, and common token forms.
  new.message := left(coalesce(new.message, ''), 4000);
  new.source := left(coalesce(new.source, ''), 1000);
  new.stack := left(coalesce(new.stack, ''), 12000);
  new.page := left(coalesce(new.page, ''), 1000);
  new.app_version := left(coalesce(new.app_version, ''), 100);
  new.app_env := left(coalesce(new.app_env, ''), 40);
  new.ua := left(coalesce(new.ua, ''), 1000);

  new.message := regexp_replace(new.message, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[EMAIL]', 'gi');
  new.source := regexp_replace(new.source, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[EMAIL]', 'gi');
  new.stack := regexp_replace(new.stack, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[EMAIL]', 'gi');
  new.page := regexp_replace(new.page, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[EMAIL]', 'gi');
  new.ua := regexp_replace(new.ua, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '[EMAIL]', 'gi');

  new.message := regexp_replace(new.message, '(\+?[0-9][0-9 ()-]{8,}[0-9])', '[PHONE]', 'g');
  new.stack := regexp_replace(new.stack, '(\+?[0-9][0-9 ()-]{8,}[0-9])', '[PHONE]', 'g');
  new.page := regexp_replace(new.page, '(\+?[0-9][0-9 ()-]{8,}[0-9])', '[PHONE]', 'g');

  new.message := regexp_replace(new.message, '(Bearer[[:space:]]+[A-Za-z0-9._~+/-]+=*)', '[TOKEN]', 'gi');
  new.stack := regexp_replace(new.stack, '(Bearer[[:space:]]+[A-Za-z0-9._~+/-]+=*)', '[TOKEN]', 'gi');
  new.message := regexp_replace(new.message, '(sb_(secret|publishable)_[A-Za-z0-9_-]+)', '[TOKEN]', 'gi');
  new.stack := regexp_replace(new.stack, '(sb_(secret|publishable)_[A-Za-z0-9_-]+)', '[TOKEN]', 'gi');
  new.message := regexp_replace(new.message, '((api[_-]?key|access[_-]?token|refresh[_-]?token|password)[=:][^[:space:]]+)', '[TOKEN]', 'gi');
  new.stack := regexp_replace(new.stack, '((api[_-]?key|access[_-]?token|refresh[_-]?token|password)[=:][^[:space:]]+)', '[TOKEN]', 'gi');

  select count(*) into recent_count
    from public.sp_client_errors e
   where e.user_id = new.user_id
     and e.at > now() - interval '10 minutes';

  if recent_count >= 20 then
    raise exception 'Client error rate limit exceeded.';
  end if;

  return new;
end;
$$;

drop trigger if exists sp_client_errors_mask_limit on public.sp_client_errors;
create trigger sp_client_errors_mask_limit
before insert on public.sp_client_errors
for each row execute function public.sp_client_errors_mask_and_limit();

revoke all on function public.sp_client_errors_mask_and_limit() from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 5) Admin error summary. Contract:
--    {"last_24h": number, "top":[{"n":number,"message":text,
--      "people":number,"version":text,"last_at":timestamp}]}
-- ---------------------------------------------------------------------------
create or replace function public.sp_admin_client_errors()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  result jsonb;
begin
  if not public.sp_core_has_role('ADMIN') then
    raise exception 'Admins only';
  end if;

  select jsonb_build_object(
    'last_24h',
      (select count(*) from public.sp_client_errors e
        where e.at >= now() - interval '24 hours'),
    'top',
      coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'n', x.n,
            'message', x.message,
            'people', x.people,
            'version', x.version,
            'last_at', x.last_at
          ) order by x.n desc, x.last_at desc
        )
        from (
          select
            left(coalesce(nullif(btrim(e.message), ''), '(empty error)'), 500) as message,
            count(*)::bigint as n,
            count(distinct e.user_id)::bigint as people,
            max(e.app_version) as version,
            max(e.at) as last_at
          from public.sp_client_errors e
          where e.at >= now() - interval '30 days'
          group by left(coalesce(nullif(btrim(e.message), ''), '(empty error)'), 500)
          order by count(*) desc, max(e.at) desc
          limit 20
        ) x
      ), '[]'::jsonb)
  ) into result;

  return result;
end;
$$;

revoke all on function public.sp_admin_client_errors() from public, anon;
grant execute on function public.sp_admin_client_errors() to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6) 30-day retention. Function is callable only by service_role; a daily
--    pg_cron schedule is installed when pg_cron is available.
-- ---------------------------------------------------------------------------
create or replace function public.sp_client_errors_prune()
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  removed bigint;
begin
  if auth.role() <> 'service_role' then
    raise exception 'Service role only';
  end if;

  delete from public.sp_client_errors
   where at < now() - interval '30 days';

  get diagnostics removed = row_count;
  return removed;
end;
$$;

revoke all on function public.sp_client_errors_prune() from public, anon, authenticated;
grant execute on function public.sp_client_errors_prune() to service_role;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid)
      from cron.job
     where jobname = 'sphere-client-errors-retention';
    perform cron.schedule(
      'sphere-client-errors-retention',
      '17 2 * * *',
      $job$select public.sp_client_errors_prune();$job$
    );
  end if;
exception when undefined_table or insufficient_privilege then
  raise notice 'pg_cron schedule not installed; invoke sp_client_errors_prune with service_role daily.';
end;
$$;

-- ---------------------------------------------------------------------------
-- 7) Cleanup webhook authentication. The secret is compared against the
--    private push configuration; no secret is returned to the caller.
-- ---------------------------------------------------------------------------
create or replace function public.sp_cleanup_auth(p_secret text)
returns boolean
language plpgsql
stable
security definer
set search_path = public, sphere_private
as $$
declare
  expected_secret text;
begin
  if auth.role() <> 'service_role' then
    raise exception 'Service role only';
  end if;

  if p_secret is null or length(p_secret) < 32 then
    return false;
  end if;

  select trigger_secret into expected_secret
    from sphere_private.push_config
   where id = 1;

  return expected_secret is not null and expected_secret = p_secret;
end;
$$;

revoke all on function public.sp_cleanup_auth(text) from public, anon, authenticated;
grant execute on function public.sp_cleanup_auth(text) to service_role;

commit;
