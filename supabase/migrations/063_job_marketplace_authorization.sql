-- SPHERE 063: editor marketplace visibility and secure bidding on staging/production schema.
-- Does not disable RLS, expose service keys, or grant direct job-status updates.
begin;

alter table public.sp_jobs enable row level security;
alter table public.sp_applications enable row level security;

-- Public marketplace visibility is limited to authenticated, active editor profiles.
-- Clients and assigned editors retain access to their own projects.
drop policy if exists staging_job_read on public.sp_jobs;
drop policy if exists sp_jobs_marketplace_read on public.sp_jobs;
create policy sp_jobs_marketplace_read on public.sp_jobs
for select to authenticated
using (
  client_id = (select auth.uid())
  or assigned_editor = (select auth.uid())
  or (
    status = 'open'
    and assigned_editor is null
    and client_id <> (select auth.uid())
    and (deadline is null or deadline >= (now() at time zone 'Asia/Kolkata')::date)
    and audience = 'all'
    and exists (
      select 1 from public.profiles p
      where p.id = (select auth.uid())
        and upper(btrim(p.role)) = 'EDITOR'
        and not coalesce(p.suspended, false)
    )
  )
);

-- Editors may create and edit only their own pending bids on another client's
-- currently open, non-expired job. Clients select bids only through the guarded RPC.
drop policy if exists sp_applications_editor_insert on public.sp_applications;
create policy sp_applications_editor_insert on public.sp_applications
for insert to authenticated
with check (
  editor_id = (select auth.uid())
  and status = 'pending'
  and exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid())
      and upper(btrim(p.role)) = 'EDITOR'
      and not coalesce(p.suspended, false)
      and coalesce(p.availability, 'available') <> 'away'
  )
  and exists (
    select 1 from public.sp_jobs j
    where j.id = job_id
      and j.client_id <> (select auth.uid())
      and j.status = 'open'
      and j.assigned_editor is null
      and (j.deadline is null or j.deadline >= (now() at time zone 'Asia/Kolkata')::date)
      and j.audience = 'all'
  )
);

drop policy if exists sp_applications_editor_update on public.sp_applications;
create policy sp_applications_editor_update on public.sp_applications
for update to authenticated
using (
  editor_id = (select auth.uid())
  and status = 'pending'
  and exists (select 1 from public.sp_jobs j where j.id = job_id and j.status = 'open' and j.client_id <> (select auth.uid()))
)
with check (
  editor_id = (select auth.uid())
  and status = 'pending'
  and exists (select 1 from public.sp_jobs j where j.id = job_id and j.status = 'open' and j.client_id <> (select auth.uid()))
);

grant select, insert, update on public.sp_applications to authenticated;
revoke delete, truncate, references, trigger on public.sp_applications from anon, authenticated;

create or replace function public.sp_marketplace_bid_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  p public.profiles%rowtype;
  j public.sp_jobs%rowtype;
begin
  -- Trusted server-side RPCs (e.g. sp_bid_select) own status transitions.
  if current_user not in ('authenticated','anon') then return new; end if;
  if me is null or new.editor_id is distinct from me then raise exception 'Only the signed-in editor can submit this bid.'; end if;

  select * into p from public.profiles where id = me;
  if not found or upper(btrim(p.role)) <> 'EDITOR' or coalesce(p.suspended,false) then
    raise exception 'Only active editor accounts can bid.';
  end if;
  if coalesce(p.availability,'available') = 'away' then raise exception 'Switch your availability to Available before bidding.'; end if;

  select * into j from public.sp_jobs where id = new.job_id;
  if not found or j.client_id = me or j.status <> 'open' or j.assigned_editor is not null
     or (j.deadline is not null and j.deadline < (now() at time zone 'Asia/Kolkata')::date)
     or j.audience <> 'all' then
    raise exception 'This job is not eligible for bidding.';
  end if;

  if tg_op = 'INSERT' then
    new.status := 'pending';
    return new;
  end if;

  if old.editor_id is distinct from me or new.editor_id is distinct from old.editor_id
     or new.job_id is distinct from old.job_id
     or new.status is distinct from old.status
     or coalesce(old.status,'pending') <> 'pending' then
    raise exception 'Only your own pending bid can be edited.';
  end if;
  return new;
end;
$$;

revoke all on function public.sp_marketplace_bid_guard() from public, anon, authenticated;
drop trigger if exists staging_marketplace_bid_guard on public.sp_applications;
create trigger staging_marketplace_bid_guard
before insert or update on public.sp_applications
for each row execute function public.sp_marketplace_bid_guard();

create or replace function public.sp_bid_eligibility(p_editor uuid default auth.uid(), p_job uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  p public.profiles%rowtype;
  j public.sp_jobs%rowtype;
begin
  if auth.uid() is null or p_editor is distinct from auth.uid() then
    return jsonb_build_object('ok',false,'code','not_authenticated','message','Please sign in again.');
  end if;
  select * into p from public.profiles where id = auth.uid();
  if not found or upper(btrim(p.role)) <> 'EDITOR' then
    return jsonb_build_object('ok',false,'code','not_editor','message','Only editor accounts can place bids.');
  end if;
  if coalesce(p.suspended,false) then
    return jsonb_build_object('ok',false,'code','suspended','message','Your account is suspended. Contact Sphere support.');
  end if;
  if coalesce(p.availability,'available') = 'away' then
    return jsonb_build_object('ok',false,'code','away','message','Switch to Available before placing bids.');
  end if;
  if p_job is not null then
    select * into j from public.sp_jobs where id = p_job;
    if not found then return jsonb_build_object('ok',false,'code','no_job','message','This job is no longer available.'); end if;
    if j.client_id = auth.uid() then return jsonb_build_object('ok',false,'code','own_job','message','You cannot bid on your own job.'); end if;
    if j.status <> 'open' or j.assigned_editor is not null then
      return jsonb_build_object('ok',false,'code','closed','message','This job is no longer taking bids.');
    end if;
    if j.deadline is not null and j.deadline < (now() at time zone 'Asia/Kolkata')::date then
      return jsonb_build_object('ok',false,'code','expired','message','This job has expired.');
    end if;
    if j.audience <> 'all' then
      return jsonb_build_object('ok',false,'code','premium_restricted','message','This job is restricted to eligible Premium editors.');
    end if;
  end if;
  return jsonb_build_object('ok',true,'code',case when p.is_verified then 'verified' else 'unverified' end,'verified',coalesce(p.is_verified,false));
end;
$$;
revoke all on function public.sp_bid_eligibility(uuid,uuid) from public, anon;
grant execute on function public.sp_bid_eligibility(uuid,uuid) to authenticated;

create or replace function public.sp_bid_select(p_application uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  a public.sp_applications%rowtype;
  j public.sp_jobs%rowtype;
  me uuid := auth.uid();
  label text;
begin
  if me is null then raise exception 'Please sign in again.'; end if;
  if not exists (select 1 from public.profiles p where p.id=me and upper(btrim(p.role))='CLIENT' and not coalesce(p.suspended,false))
     and not exists (select 1 from public.profiles ap where ap.id=me and upper(btrim(ap.role))='ADMIN' and not coalesce(ap.suspended,false)) then
    raise exception 'Only an active client can choose an editor.';
  end if;
  select * into a from public.sp_applications where id=p_application;
  if not found then raise exception 'This bid does not exist.'; end if;
  select * into j from public.sp_jobs where id=a.job_id for update;
  if not found or (j.client_id is distinct from me and not exists (select 1 from public.profiles ap where ap.id=me and upper(btrim(ap.role))='ADMIN' and not coalesce(ap.suspended,false))) then
    raise exception 'Only the client who posted this job can choose an editor.';
  end if;
  if j.status <> 'open' or j.assigned_editor is not null or a.status <> 'pending' then
    raise exception 'This job or bid is no longer available.';
  end if;
  if not exists (select 1 from public.profiles p where p.id=a.editor_id and upper(btrim(p.role))='EDITOR' and not coalesce(p.suspended,false)) then
    raise exception 'This editor is not available.';
  end if;

  update public.sp_jobs
    set assigned_editor=a.editor_id, status='negotiating',
        proposed_amount=a.bid_amount, proposed_by=a.editor_id
    where id=j.id;
  update public.sp_applications set status='selected' where id=a.id;
  update public.sp_applications set status='rejected'
    where job_id=j.id and id<>a.id and status='pending';

  label := coalesce(nullif(j.title,''),j.category,'project');
  insert into public.sp_notifications(user_id,title,body,job_id,category)
    values(a.editor_id,'You got selected!','The client chose your bid for "'||label||'".',j.id,'bids');
  return jsonb_build_object('job_id',j.id,'editor_id',a.editor_id,'amount',a.bid_amount);
end;
$$;
revoke all on function public.sp_bid_select(uuid) from public, anon;
grant execute on function public.sp_bid_select(uuid) to authenticated;

create or replace function public.sp_bid_counts(p_jobs uuid[])
returns table(job_id uuid,bids integer)
language sql
stable
security definer
set search_path = ''
as $$
  select j.id,
    (select count(*)::integer from public.sp_applications a where a.job_id=j.id)
  from public.sp_jobs j
  where j.id=any(p_jobs) and j.status='open'
    and array_length(p_jobs,1) between 1 and 300
    and exists(select 1 from public.profiles p where p.id=auth.uid() and upper(btrim(p.role))='EDITOR' and not coalesce(p.suspended,false));
$$;
revoke all on function public.sp_bid_counts(uuid[]) from public, anon;
grant execute on function public.sp_bid_counts(uuid[]) to authenticated;

grant usage on schema sphere_staging_private to authenticated;
grant execute on function exists (select 1 from public.profiles ap where ap.id=me and upper(btrim(ap.role))='ADMIN' and not coalesce(ap.suspended,false)) to authenticated;

insert into public.sp_schema_versions(version,name)
values('063','Job marketplace visibility + authenticated editor bidding authorization')
on conflict(version) do update set applied_at=now(),name=excluded.name;

commit;
