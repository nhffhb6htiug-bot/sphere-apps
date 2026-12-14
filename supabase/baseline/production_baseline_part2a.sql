-- DRAFT PART 2A — BATCH 1 (002–006)
-- Source: original files from main; project ref replacement only.

-- ===== ORIGINAL FILE: supabase/migrations/002_foundation.sql =====
-- =====================================================================
-- SPHERE — PART 1: FOUNDATION
-- Run in: Supabase Dashboard → SQL Editor → + (new query) → paste → Run
-- Safe to run again. Does NOT delete or change any of your data.
--
-- Adds:
--   1) sp_schema_versions  — a list of which Sphere parts are installed
--   2) sp_core_role / sp_core_has_role — one place to ask "what is this user's role?"
--   3) sp_core_profile_guard — stops a normal user from making themselves ADMIN
--      or giving themselves the verified ✔ tick through the API
--   4) sp_core_status — numbers for the Admin Panel "System status" card
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Which parts are installed
-- ---------------------------------------------------------------------
create table if not exists public.sp_schema_versions (
  version    text primary key,          -- '001', '002', ...
  name       text not null,
  applied_at timestamptz not null default now()
);
alter table public.sp_schema_versions enable row level security;
drop policy if exists sp_schema_versions_read on public.sp_schema_versions;
create policy sp_schema_versions_read on public.sp_schema_versions for select to authenticated using (true);
revoke insert, update, delete on public.sp_schema_versions from anon, authenticated;
grant select on public.sp_schema_versions to authenticated;

-- ---------------------------------------------------------------------
-- 2) Roles. The database stores CLIENT / EDITOR / ADMIN (capital letters).
-- ---------------------------------------------------------------------
create or replace function public.sp_core_role(p_user uuid default auth.uid())
returns text language sql stable security definer set search_path = public as $$
  select upper(btrim(role)) from public.profiles where id = p_user;
$$;

create or replace function public.sp_core_has_role(p_role text, p_user uuid default auth.uid())
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.sp_core_role(p_user) = upper(btrim(p_role)), false);
$$;

revoke all on function public.sp_core_role(uuid) from public, anon;
revoke all on function public.sp_core_has_role(text, uuid) from public, anon;
grant execute on function public.sp_core_role(uuid) to authenticated;
grant execute on function public.sp_core_has_role(text, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 3) Role + verification guard on profiles
--    Only blocks privilege escalation from the app/API. Everything that
--    works today keeps working:
--      • sign up as Client or Editor, Client → Editor switch  ✔
--      • editor saving details (sets is_verified = false)       ✔
--      • admin RPCs (verify editor, make/remove admin)           ✔
--      • SQL Editor / Edge Functions                             ✔
-- ---------------------------------------------------------------------
create or replace function public.sp_core_profile_guard()
returns trigger language plpgsql set search_path = public as $$   -- SECURITY INVOKER on purpose
declare
  from_api     boolean := current_user in ('authenticated', 'anon');
  caller_admin boolean := auth.uid() is not null and public.sp_core_has_role('ADMIN');
begin
  -- keep role spelling consistent: CLIENT / EDITOR / ADMIN
  if NEW.role is not null then NEW.role := upper(btrim(NEW.role)); end if;

  if not from_api or caller_admin then
    return NEW;
  end if;

  if TG_OP = 'INSERT' then
    if NEW.role = 'ADMIN' then NEW.role := 'CLIENT'; end if;
    if NEW.is_verified is true then NEW.is_verified := false; end if;
  else
    if NEW.role = 'ADMIN' and OLD.role is distinct from 'ADMIN' then
      raise exception 'Only an admin can make someone an admin.';
    end if;
    if NEW.is_verified is true and OLD.is_verified is not true then
      raise exception 'Only Syahi Films can give the verified tick.';
    end if;
  end if;

  return NEW;
end $$;

drop trigger if exists sp_core_profile_guard on public.profiles;
create trigger sp_core_profile_guard before insert or update on public.profiles
  for each row execute function public.sp_core_profile_guard();

-- ---------------------------------------------------------------------
-- 4) Admin Panel → System status (admins only)
-- ---------------------------------------------------------------------
create or replace function public.sp_core_status()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then
    raise exception 'Admins only';
  end if;
  return jsonb_build_object(
    'clients',          (select count(*) from public.profiles where upper(btrim(role)) = 'CLIENT'),
    'editors',          (select count(*) from public.profiles where upper(btrim(role)) = 'EDITOR'),
    'verified_editors', (select count(*) from public.profiles where upper(btrim(role)) = 'EDITOR' and is_verified is true),
    'admins',           (select count(*) from public.profiles where upper(btrim(role)) = 'ADMIN'),
    'no_role',          (select count(*) from public.profiles where role is null or upper(btrim(role)) not in ('CLIENT', 'EDITOR', 'ADMIN')),
    'jobs',             (select count(*) from public.sp_jobs),
    'messages',         (select count(*) from public.sp_messages),
    'parts',            coalesce((select jsonb_agg(jsonb_build_object('version', v.version, 'name', v.name, 'at', v.applied_at) order by v.version)
                                  from public.sp_schema_versions v), '[]'::jsonb),
    'db_time',          now()
  );
end $$;

revoke all on function public.sp_core_status() from public, anon;
grant execute on function public.sp_core_status() to authenticated;

-- ---------------------------------------------------------------------
-- 5) Record installed parts
-- ---------------------------------------------------------------------
insert into public.sp_schema_versions (version, name)
select '001', 'Contact protection (number block, strikes, suspicious users)'
where exists (select 1 from pg_proc where proname = 'sp_mod_guard')
on conflict (version) do nothing;

insert into public.sp_schema_versions (version, name)
values ('002', 'Foundation (roles, guard, system status)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".
-- Then run supabase/checks/foundation_check.sql to see the result.


-- ===== ORIGINAL FILE: supabase/migrations/003_auth_roles.sql =====
-- =====================================================================
-- SPHERE — PART 2: AUTH + USER ROLES (database side)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002_foundation.sql first. Changes no data.
--
-- The app hides screens by role; this file makes the DATABASE refuse the
-- same actions, so nobody can skip the app and do them through the API:
--   • Bids (sp_applications)  → only EDITOR accounts (or ADMIN), only for themselves
--   • Portfolio (sp_portfolio) → only EDITOR accounts (or ADMIN), only their own
--   • Reviews (sp_ratings)     → only the client who owns that job, for that job's editor
-- =====================================================================

begin;

-- who is in a job (readable by the guard even when the user can't read the job row)
create or replace function public.sp_core_job_parties(p_job uuid, out client_id uuid, out assigned_editor uuid)
language sql stable security definer set search_path = public as $$
  select j.client_id, j.assigned_editor from public.sp_jobs j where j.id = p_job;
$$;
revoke all on function public.sp_core_job_parties(uuid) from public, anon;
grant execute on function public.sp_core_job_parties(uuid) to authenticated;

-- one guard for the three tables (SECURITY INVOKER on purpose: current_user tells us
-- whether the change came from the app/API or from an admin tool / Edge Function)
create or replace function public.sp_core_role_guard()
returns trigger language plpgsql set search_path = public as $$
declare
  me    uuid := auth.uid();
  role_ text;
  jp    record;
begin
  if current_user not in ('authenticated', 'anon') then return NEW; end if;   -- SQL Editor, Edge Functions, admin RPCs
  if me is null then raise exception 'Please log in first.'; end if;
  role_ := public.sp_core_role(me);
  if role_ = 'ADMIN' then return NEW; end if;

  if TG_TABLE_NAME = 'sp_applications' then
    if role_ is distinct from 'EDITOR' then raise exception 'Only editors can place bids.'; end if;
    if NEW.editor_id is distinct from me then raise exception 'You can only bid for yourself.'; end if;

  elsif TG_TABLE_NAME = 'sp_portfolio' then
    if role_ is distinct from 'EDITOR' then raise exception 'Only editors have a portfolio.'; end if;
    if NEW.editor_id is distinct from me then raise exception 'You can only change your own portfolio.'; end if;

  elsif TG_TABLE_NAME = 'sp_ratings' then
    select * into jp from public.sp_core_job_parties(NEW.job_id);
    if jp.client_id is null or jp.client_id is distinct from me or NEW.client_id is distinct from me then
      raise exception 'Only the client of this project can review it.';
    end if;
    if NEW.editor_id is distinct from jp.assigned_editor then
      raise exception 'You can only review the editor who did this project.';
    end if;
  end if;

  return NEW;
end $$;

drop trigger if exists sp_core_role_guard on public.sp_applications;
-- (insert only: the client updates a bid's status when choosing an editor)
create trigger sp_core_role_guard before insert on public.sp_applications
  for each row execute function public.sp_core_role_guard();

drop trigger if exists sp_core_role_guard on public.sp_portfolio;
create trigger sp_core_role_guard before insert or update on public.sp_portfolio
  for each row execute function public.sp_core_role_guard();

drop trigger if exists sp_core_role_guard on public.sp_ratings;
create trigger sp_core_role_guard before insert on public.sp_ratings
  for each row execute function public.sp_core_role_guard();

-- the app asks "who am I?" in one call (role, verified, suspended)
create or replace function public.sp_core_whoami()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', p.id,
    'role', upper(btrim(p.role)),
    'verified', coalesce(p.is_verified, false),
    'suspended', coalesce((select f.is_suspended from public.sp_mod_flags f where f.user_id = p.id), false)
  )
  from public.profiles p where p.id = auth.uid();
$$;
revoke all on function public.sp_core_whoami() from public, anon;
grant execute on function public.sp_core_whoami() to authenticated;

insert into public.sp_schema_versions (version, name)
values ('003', 'Auth + user roles (role checks for bids, portfolio, reviews)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/004_editor_profile.sql =====
-- =====================================================================
-- SPHERE — PART 4: EDITOR PROFILE + VERIFICATION
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002 + 003 first. Adds columns; does not delete anything.
--
-- Adds to profiles:
--   bio, availability (available / busy / away)
--   verification_status      not_applied / pending / approved / rejected
--   verification_fee_status  unpaid / submitted / confirmed   (+ fee_ref = UPI transaction id)
-- Keeps working exactly as before:
--   • sp_verify_editor (✔ tick + code)  → status becomes "approved" automatically
--   • sp_unverify_editor (remove tick)   → status becomes "pending" (re-check)
-- New for admins: sp_ed_review  → confirm fee / fee not found / reject / re-open
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) New profile columns
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists bio text;
alter table public.profiles add column if not exists availability text not null default 'available';
alter table public.profiles add column if not exists verification_status text;
alter table public.profiles add column if not exists verification_fee_status text;
alter table public.profiles add column if not exists verification_fee_ref text;
alter table public.profiles add column if not exists verification_fee_at timestamptz;
alter table public.profiles add column if not exists verification_reviewed_at timestamptz;

alter table public.profiles drop constraint if exists sp_ed_availability_chk;
alter table public.profiles add  constraint sp_ed_availability_chk check (availability in ('available', 'busy', 'away'));
alter table public.profiles drop constraint if exists sp_ed_vstatus_chk;
alter table public.profiles add  constraint sp_ed_vstatus_chk check (verification_status is null or verification_status in ('not_applied', 'pending', 'approved', 'rejected'));
alter table public.profiles drop constraint if exists sp_ed_fee_chk;
alter table public.profiles add  constraint sp_ed_fee_chk check (verification_fee_status is null or verification_fee_status in ('unpaid', 'submitted', 'confirmed'));
alter table public.profiles drop constraint if exists sp_ed_bio_chk;
alter table public.profiles add  constraint sp_ed_bio_chk check (bio is null or char_length(bio) <= 300);

-- existing editors get a status that matches today's data
update public.profiles
set verification_status = case
      when is_verified is true then 'approved'
      when coalesce(categories::text, '') not in ('', '{}', '[]', 'null') then 'pending'
      else 'not_applied' end
where verification_status is null and upper(btrim(role)) = 'EDITOR';

-- ---------------------------------------------------------------------
-- 2) Keep status in step with the ✔ tick + stop editors approving themselves
--    (SECURITY INVOKER on purpose: current_user tells app/API from admin tools)
-- ---------------------------------------------------------------------
create or replace function public.sp_ed_profile_sync()
returns trigger language plpgsql set search_path = public as $$
declare
  from_api     boolean := current_user in ('authenticated', 'anon');
  caller_admin boolean := auth.uid() is not null and public.sp_core_has_role('ADMIN');
begin
  -- the ✔ tick decides the final state
  if NEW.is_verified is true and OLD.is_verified is not true then
    NEW.verification_status := 'approved';
    NEW.verification_reviewed_at := now();
  elsif NEW.is_verified is not true and OLD.is_verified is true then
    if NEW.verification_status is null or NEW.verification_status = 'approved' then
      NEW.verification_status := 'pending';     -- tick removed → needs a new check
    end if;
  end if;

  if from_api and not caller_admin then
    if NEW.verification_status is distinct from OLD.verification_status
       and NEW.verification_status is distinct from 'pending' then
      raise exception 'Only Sphere can approve or reject a verification.';
    end if;
    if NEW.verification_fee_status is distinct from OLD.verification_fee_status
       and NEW.verification_fee_status is distinct from 'submitted' then
      raise exception 'Only Sphere can confirm the verification fee.';
    end if;
    if NEW.verification_fee_status = 'submitted' and OLD.verification_fee_status is distinct from 'submitted' then
      NEW.verification_fee_at := now();
    end if;
    NEW.verification_reviewed_at := OLD.verification_reviewed_at;
  end if;
  return NEW;
end $$;

drop trigger if exists sp_ed_profile_sync on public.profiles;
create trigger sp_ed_profile_sync before update on public.profiles
  for each row execute function public.sp_ed_profile_sync();

-- ---------------------------------------------------------------------
-- 3) Tell admins when an editor applies or says "I paid ₹29"
-- ---------------------------------------------------------------------
create or replace function public.sp_ed_notify_admins(p_title text, p_body text)
returns void language sql security definer set search_path = public as $$
  insert into public.sp_notifications (user_id, title, body)
  select id, p_title, p_body from public.profiles where upper(btrim(role)) = 'ADMIN';
$$;
revoke all on function public.sp_ed_notify_admins(text, text) from public, anon, authenticated;

create or replace function public.sp_ed_profile_after()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text := coalesce(nullif(NEW.full_name, ''), 'An editor');
begin
  if auth.uid() is distinct from NEW.id then return null; end if;   -- only when the editor does it themselves
  if NEW.verification_fee_status = 'submitted' and OLD.verification_fee_status is distinct from 'submitted' then
    perform public.sp_ed_notify_admins('Verification fee submitted 💳',
      who || ' says they paid the verification fee. Open Admin Panel → Pending Verification to check it.');
  end if;
  if NEW.verification_status = 'pending' and OLD.verification_status is distinct from 'pending'
     and NEW.is_verified is not true and upper(btrim(NEW.role)) = 'EDITOR' then
    perform public.sp_ed_notify_admins('Editor waiting for verification 🎬',
      who || ' applied for verification. Open Admin Panel → Pending Verification.');
  end if;
  return null;
end $$;

drop trigger if exists sp_ed_profile_after on public.profiles;
create trigger sp_ed_profile_after after update on public.profiles
  for each row execute function public.sp_ed_profile_after();

-- ---------------------------------------------------------------------
-- 4) Admin actions (Admin PIN): confirm fee, fee not found, reject, re-open
--    Approving is still the existing "✔ Verify after call" (sp_verify_editor).
-- ---------------------------------------------------------------------
create or replace function public.sp_ed_review(p_editor uuid, p_action text, p_note text, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  perform public.sp_admin_check_pin(p_pin := p_pin);

  if p_action = 'confirm_fee' then
    update public.profiles set verification_fee_status = 'confirmed' where id = p_editor;
    insert into public.sp_notifications (user_id, title, body) values (p_editor, 'Verification fee received ✅',
      'We received your verification fee. Our team will call you for the verification.');
  elsif p_action = 'reject_fee' then
    update public.profiles set verification_fee_status = 'unpaid', verification_fee_ref = null, verification_fee_at = null where id = p_editor;
    insert into public.sp_notifications (user_id, title, body) values (p_editor, 'Payment not found ⚠️',
      coalesce(nullif(btrim(p_note), ''), 'We could not find your verification payment. Please check the transaction ID and submit it again.'));
  elsif p_action = 'reject' then
    if coalesce(btrim(p_note), '') = '' then raise exception 'Please write a reason.'; end if;
    update public.profiles set verification_status = 'rejected', is_verified = false,
           verification_note = btrim(p_note), verification_reviewed_at = now() where id = p_editor;
    insert into public.sp_notifications (user_id, title, body) values (p_editor, 'Verification not approved',
      'Reason: ' || btrim(p_note) || ' — You can update your profile and apply again.');
  elsif p_action = 'reopen' then
    update public.profiles set verification_status = 'pending' where id = p_editor;
  else
    raise exception 'Unknown action: %', p_action;
  end if;
end $$;
revoke all on function public.sp_ed_review(uuid, text, text, text) from public, anon;
grant execute on function public.sp_ed_review(uuid, text, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 5) Public extra details for editor pages (bio + availability only)
-- ---------------------------------------------------------------------
create or replace view public.sp_editor_public_extra as
  select id, bio, availability from public.profiles where upper(btrim(role)) in ('EDITOR', 'ADMIN');
grant select on public.sp_editor_public_extra to anon, authenticated;

-- ---------------------------------------------------------------------
-- 6) Contact protection also checks the bio (if number block is installed)
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_proc where proname = 'sp_mod_guard') then
    execute 'drop trigger if exists zz_sp_mod_guard on public.profiles';
    execute 'create trigger zz_sp_mod_guard before insert or update of full_name, price_range, bio on public.profiles
             for each row execute function public.sp_mod_guard(''full_name,price_range,bio'', ''profile'', ''id'')';
  end if;
end $$;

insert into public.sp_schema_versions (version, name)
values ('004', 'Editor profile + verification (bio, availability, states, ₹29 fee tracking)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/005_job_posting.sql =====
-- =====================================================================
-- SPHERE — PART 5: JOB CREATION + AI REQUIREMENT COLLECTION
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002 first. Adds columns + one table; deletes nothing.
--
--   sp_jobs        + title, video_length, video_format, style_notes,
--                    reference_links, revisions_expected, ai_assisted
--   sp_job_drafts  — a client's unfinished job posts (Draft). Only that client
--                    can see them; editors never do. Posting a draft creates a
--                    normal job with status "open".
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Structured requirements on jobs
-- ---------------------------------------------------------------------
alter table public.sp_jobs add column if not exists title              text;
alter table public.sp_jobs add column if not exists video_length       text;
alter table public.sp_jobs add column if not exists video_format       text;
alter table public.sp_jobs add column if not exists style_notes        text;
alter table public.sp_jobs add column if not exists reference_links    text;
alter table public.sp_jobs add column if not exists revisions_expected int;
alter table public.sp_jobs add column if not exists ai_assisted        boolean not null default false;

alter table public.sp_jobs drop constraint if exists sp_job_title_chk;
alter table public.sp_jobs add  constraint sp_job_title_chk  check (title is null or char_length(title) <= 80);
alter table public.sp_jobs drop constraint if exists sp_job_len_chk;
alter table public.sp_jobs add  constraint sp_job_len_chk    check (video_length is null or char_length(video_length) <= 40);
alter table public.sp_jobs drop constraint if exists sp_job_format_chk;
alter table public.sp_jobs add  constraint sp_job_format_chk check (video_format is null or char_length(video_format) <= 30);
alter table public.sp_jobs drop constraint if exists sp_job_style_chk;
alter table public.sp_jobs add  constraint sp_job_style_chk  check (style_notes is null or char_length(style_notes) <= 1500);
alter table public.sp_jobs drop constraint if exists sp_job_refs_chk;
alter table public.sp_jobs add  constraint sp_job_refs_chk   check (reference_links is null or char_length(reference_links) <= 1000);
alter table public.sp_jobs drop constraint if exists sp_job_revs_chk;
alter table public.sp_jobs add  constraint sp_job_revs_chk   check (revisions_expected is null or revisions_expected between 0 and 10);

-- ---------------------------------------------------------------------
-- 2) Drafts (private to the client)
-- ---------------------------------------------------------------------
create table if not exists public.sp_job_drafts (
  id         uuid primary key default gen_random_uuid(),
  client_id  uuid not null references auth.users(id) on delete cascade default auth.uid(),
  data       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists sp_job_drafts_client_idx on public.sp_job_drafts (client_id, updated_at desc);

alter table public.sp_job_drafts drop constraint if exists sp_job_drafts_size_chk;
alter table public.sp_job_drafts add  constraint sp_job_drafts_size_chk check (pg_column_size(data) <= 20000);

alter table public.sp_job_drafts enable row level security;
drop policy if exists sp_job_drafts_own on public.sp_job_drafts;
create policy sp_job_drafts_own on public.sp_job_drafts for all to authenticated
  using (client_id = auth.uid()) with check (client_id = auth.uid());
revoke all on public.sp_job_drafts from anon;
grant select, insert, update, delete on public.sp_job_drafts to authenticated;

create or replace function public.sp_job_drafts_touch()
returns trigger language plpgsql set search_path = public as $$
declare n int;
begin
  NEW.updated_at := now();
  if TG_OP = 'INSERT' then
    select count(*) into n from public.sp_job_drafts where client_id = NEW.client_id;
    if n >= 20 then raise exception 'You can keep up to 20 drafts. Post or delete an old draft first.'; end if;
  end if;
  return NEW;
end $$;
drop trigger if exists sp_job_drafts_touch on public.sp_job_drafts;
create trigger sp_job_drafts_touch before insert or update on public.sp_job_drafts
  for each row execute function public.sp_job_drafts_touch();

-- ---------------------------------------------------------------------
-- 3a) Contact check: "Instagram reel" / "Insta" are normal words in video jobs,
--     so only "insta id", "insta pe", "DM me" etc. count as warning words now.
--     (Same checker as 001, only the warning-word list changed.)
-- ---------------------------------------------------------------------
do $do$
begin
  if exists (select 1 from pg_proc where proname = 'sp_mod_re') then
    execute $fn$
create or replace function public.sp_mod_mask(p_text text, p_min int default 10, out masked text, out hard boolean, out soft boolean)
language plpgsql immutable set search_path = public as $$
declare
  t text := p_text;
  tok  text := public.sp_mod_re('tok');
  tok6 text := public.sp_mod_re('tok6');
  sep  text := public.sp_mod_re('sep');
  phone_re text;
  email_re  text := '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}';
  email2_re text := '[A-Za-z0-9._-]+([[:space:]]*@[[:space:]]*|[[:space:]]*(\[|\()[[:space:]]*at[[:space:]]*(\]|\))[[:space:]]*|[[:space:]]+at[[:space:]]+)[A-Za-z0-9-]+([[:space:]]*\.[[:space:]]*|[[:space:]]*(\[|\()[[:space:]]*dot[[:space:]]*(\]|\))[[:space:]]*|[[:space:]]+dot[[:space:]]+)(com|in|net|org|co)\M';
  link_re   text := '((https?://|www\.)[^[:space:]]+|([A-Za-z0-9-]+\.)+(com|in|net|org|me|io|co|xyz|app|link|site|online|store|info|ly|ee|gg|tv|page|dev)\M(/[^[:space:]]*)?)';
  allow_re  text := '^(https?://)?(www\.|m\.)?(drive\.google\.com|docs\.google\.com|youtube\.com|youtu\.be|wetransfer\.com|we\.tl|dropbox\.com|mega\.nz|1drv\.ms|onedrive\.live\.com|sphere-live\.onrender\.com)([/?#].*)?$';
  handle_re text := '(^|[^A-Za-z0-9_.@])@[A-Za-z0-9_.]*[A-Za-z][A-Za-z0-9_.]{1,29}';
  soft_re   text := '\m(whats ?app|watsapp|whatsap|wtsp|insta id|insta pe|insta par|insta handle|instagram id|instagram pe|instagram par|instagram handle|dm me|dm karo|telegram|snapchat|g ?pay|google pay|paytm|phone ?pe|call me|call kar|call karo|call karna|number do|number de|number bhej|number bhejo|mera number|mera no|apna number|apna no|contact number|personal number|direct pay|direct payment|outside the app|bahar deal)\M';
  soft_hi   text := '(व्हाट्सएप|व्हाट्सऐप|मेरा नंबर|अपना नंबर)';
  keep text[] := '{}';
  m text;
  i int;
  support text[] := array['7739363798','9468289750','8708712986'];
begin
  hard := false; soft := false;
  if t is null or btrim(t) = '' then masked := t; return; end if;
  phone_re := '(?:(?:\+|00)?91' || sep || '|0' || sep || ')?' || tok6 || '(?:' || sep || tok || '){' || (greatest(p_min, 2) - 1) || '}';

  -- Syahi Films support numbers are always allowed
  for i in 1 .. array_length(support, 1) loop
    t := replace(t, support[i], '‹S' || i || '›');
  end loop;

  -- emails
  if t ~* email_re then t := regexp_replace(t, email_re, '📵', 'gi'); hard := true; end if;
  if t ~* email2_re then t := regexp_replace(t, email2_re, '📵', 'gi'); hard := true; end if;

  -- links: footage / preview sites stay, everything else hidden
  for m in select (regexp_matches(t, link_re, 'gi'))[1] loop
    if m ~* allow_re then
      keep := keep || m;
      t := replace(t, m, '‹L' || array_length(keep, 1) || '›');
    else
      t := replace(t, m, '📵');
      hard := true;
    end if;
  end loop;

  -- @instagram style IDs
  if t ~ handle_re then t := regexp_replace(t, handle_re, '\1📵', 'g'); hard := true; end if;

  -- phone numbers (10 digits starting 6-9, any spacing, digits or words)
  if t ~* phone_re then t := regexp_replace(t, phone_re, '📵', 'gi'); hard := true; end if;

  -- put back allowed links and support numbers
  if array_length(keep, 1) is not null then
    for i in reverse array_length(keep, 1) .. 1 loop
      t := replace(t, '‹L' || i || '›', keep[i]);
    end loop;
  end if;
  for i in 1 .. array_length(support, 1) loop
    t := replace(t, '‹S' || i || '›', support[i]);
  end loop;

  -- warning words (message goes through, strike is recorded)
  if not hard and (t ~* soft_re or t ~ soft_hi) then soft := true; end if;

  masked := t;
end $$;
$fn$;
  end if;
end $do$;

-- ---------------------------------------------------------------------
-- 3b) Contact protection also checks the new text fields (if installed)
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_proc where proname = 'sp_mod_guard') then
    execute 'drop trigger if exists zz_sp_mod_guard on public.sp_jobs';
    execute 'create trigger zz_sp_mod_guard before insert or update of description, title, style_notes, reference_links on public.sp_jobs
             for each row execute function public.sp_mod_guard(''description,title,style_notes,reference_links'', ''job'', ''client_id'')';
  end if;
end $$;

insert into public.sp_schema_versions (version, name)
values ('005', 'Job posting (structured requirements, drafts, AI-assisted)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/006_bidding.sql =====
-- =====================================================================
-- SPHERE — PART 6: JOB DISCOVERY + EDITOR BIDDING
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002, 003, 004 first. Adds columns/functions; deletes nothing.
--
--   sp_applications  + delivery_days (estimated completion), updated_at,
--                      status pending / selected / rejected
--   One bid per editor per job (unique), edits only while the job is open.
--   sp_bid_eligibility  — who may bid (same rules for app + database)
--   sp_bid_select       — client picks one bid: job → that editor, other bids → rejected
--   sp_bid_editor_stats, sp_bid_counts — public numbers for comparing bids
-- Settings: free_works (3, as today), bids_verified_only (0 = keep today's rule)
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings (only added if missing)
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'free_works', '3'         where not exists (select 1 from public.sp_settings where key = 'free_works');
insert into public.sp_settings (key, value) select 'bids_verified_only', '0' where not exists (select 1 from public.sp_settings where key = 'bids_verified_only');

create or replace function public.sp_setting_int(p_key text, p_default int)
returns int language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(regexp_replace(value::text, '[^0-9]', '', 'g'), '')::int from public.sp_settings where key = p_key), p_default);
$$;

-- ---------------------------------------------------------------------
-- 2) Bid columns
-- ---------------------------------------------------------------------
alter table public.sp_applications add column if not exists delivery_days int;
alter table public.sp_applications add column if not exists updated_at timestamptz;
alter table public.sp_applications alter column status set default 'pending';
update public.sp_applications set status = 'pending' where status is null;

alter table public.sp_applications drop constraint if exists sp_app_days_chk;
alter table public.sp_applications add  constraint sp_app_days_chk check (delivery_days is null or delivery_days between 1 and 90);
alter table public.sp_applications drop constraint if exists sp_app_amount_chk;
alter table public.sp_applications add  constraint sp_app_amount_chk check (bid_amount is null or (bid_amount > 0 and bid_amount <= 10000000)) not valid;
alter table public.sp_applications drop constraint if exists sp_app_msg_chk;
alter table public.sp_applications add  constraint sp_app_msg_chk check (message is null or char_length(message) <= 600) not valid;

-- one bid per editor per job (only created if old data has no duplicates)
do $$
begin
  if not exists (select 1 from public.sp_applications group by job_id, editor_id having count(*) > 1) then
    execute 'create unique index if not exists sp_app_job_editor_uq on public.sp_applications (job_id, editor_id)';
  else
    raise notice 'Duplicate bids exist in old data — unique index skipped. Ask Claude to clean them up.';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 3) Who may bid (used by the app to explain, and by the database to enforce)
-- ---------------------------------------------------------------------
create or replace function public.sp_bid_eligibility(p_editor uuid default auth.uid(), p_job uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p record; j record;
  works int; free_works int := public.sp_setting_int('free_works', 3);
  ok_json jsonb;
begin
  select id, upper(btrim(role)) as role, is_verified, verification_status, availability, categories
    into p from public.profiles where id = p_editor;
  if p.id is null then return jsonb_build_object('ok', false, 'code', 'no_profile', 'message', 'Please log in again.'); end if;
  if p.role not in ('EDITOR', 'ADMIN') then
    return jsonb_build_object('ok', false, 'code', 'not_editor', 'message', 'Only editors can place bids.');
  end if;
  if exists (select 1 from public.sp_mod_flags f where f.user_id = p_editor and f.is_suspended) then
    return jsonb_build_object('ok', false, 'code', 'suspended', 'message', 'Your account is suspended. Contact Sphere support.');
  end if;

  if p_job is not null then
    select id, client_id, status, deadline into j from public.sp_jobs where id = p_job;
    if j.id is null then return jsonb_build_object('ok', false, 'code', 'no_job', 'message', 'This job does not exist any more.'); end if;
    if j.client_id = p_editor then return jsonb_build_object('ok', false, 'code', 'own_job', 'message', 'You cannot bid on your own job.'); end if;
    if j.status is distinct from 'open' then return jsonb_build_object('ok', false, 'code', 'closed', 'message', 'This job is no longer taking bids.'); end if;
    if j.deadline is not null and j.deadline::date < (now() at time zone 'Asia/Kolkata')::date then
      return jsonb_build_object('ok', false, 'code', 'expired', 'message', 'This job has expired.');
    end if;
  end if;

  if p.role = 'ADMIN' then return jsonb_build_object('ok', true, 'code', 'admin', 'verified', true); end if;

  if coalesce(p.availability, 'available') = 'away' then
    return jsonb_build_object('ok', false, 'code', 'away', 'message', 'Your status is "Away". Switch to Available on Home to place bids.');
  end if;
  if p.is_verified is true then return jsonb_build_object('ok', true, 'code', 'verified', 'verified', true); end if;

  if p.verification_status = 'rejected' then
    return jsonb_build_object('ok', false, 'code', 'rejected', 'message', 'Your verification was not approved. Fix the reason and apply again to place bids.');
  end if;
  if coalesce(p.verification_status, 'not_applied') = 'not_applied'
     and coalesce(p.categories::text, '') in ('', '{}', '[]', 'null') then
    return jsonb_build_object('ok', false, 'code', 'not_applied', 'message', 'Fill your editor application first (Profile → Verification status).');
  end if;
  if public.sp_setting_int('bids_verified_only', 0) = 1 then
    return jsonb_build_object('ok', false, 'code', 'verified_only', 'message', 'Only verified ✔ editors can bid right now. Get verified to start bidding.');
  end if;

  select count(*) into works from public.sp_jobs
   where assigned_editor = p_editor and status in ('in-progress', 'delivered', 'approved', 'closed');
  if works >= free_works then
    return jsonb_build_object('ok', false, 'code', 'need_verification', 'message',
      'You have finished ' || free_works || ' paid works. Get verified (✔ tick) to keep getting new work.');
  end if;
  return jsonb_build_object('ok', true, 'code', 'free_works', 'verified', false, 'works_used', works, 'free_works', free_works);
end $$;
revoke all on function public.sp_bid_eligibility(uuid, uuid) from public, anon;
grant execute on function public.sp_bid_eligibility(uuid, uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 4) Guard on bids (SECURITY INVOKER: current_user tells app/API from admin tools)
-- ---------------------------------------------------------------------
create or replace function public.sp_bid_guard()
returns trigger language plpgsql set search_path = public as $$
declare
  me uuid := auth.uid();
  e jsonb;
  jp record;
  jstatus text;
begin
  if current_user not in ('authenticated', 'anon') then return NEW; end if;   -- admin tools, Edge Functions, RPCs
  if me is not null and public.sp_core_has_role('ADMIN') and NEW.editor_id is distinct from me then return NEW; end if;

  if TG_OP = 'INSERT' then
    e := public.sp_bid_eligibility(NEW.editor_id, NEW.job_id);
    if not coalesce((e->>'ok')::boolean, false) then raise exception '%', e->>'message'; end if;
    NEW.status := 'pending';
    NEW.updated_at := now();
    return NEW;
  end if;

  -- UPDATE
  select * into jp from public.sp_core_job_parties(NEW.job_id);
  if me = jp.client_id then
    -- the client only changes the status (older app versions select this way)
    if NEW.bid_amount is distinct from OLD.bid_amount or NEW.message is distinct from OLD.message
       or NEW.delivery_days is distinct from OLD.delivery_days or NEW.editor_id is distinct from OLD.editor_id then
      raise exception 'Only the editor can change their bid.';
    end if;
    return NEW;
  end if;
  if me = OLD.editor_id then
    select status into jstatus from public.sp_jobs where id = NEW.job_id;
    if NEW.status is distinct from OLD.status then raise exception 'You cannot change the status of your bid.'; end if;
    if coalesce(OLD.status, 'pending') <> 'pending' or jstatus is distinct from 'open' then
      raise exception 'This bid can no longer be changed.';
    end if;
    if NEW.job_id is distinct from OLD.job_id or NEW.editor_id is distinct from OLD.editor_id then
      raise exception 'Not allowed.';
    end if;
    NEW.updated_at := now();
    return NEW;
  end if;
  raise exception 'Not allowed.';
end $$;

drop trigger if exists sp_bid_guard on public.sp_applications;
create trigger sp_bid_guard before insert or update on public.sp_applications
  for each row execute function public.sp_bid_guard();

-- ---------------------------------------------------------------------
-- 5) Client selects one bid (all in one step)
--    Same result as before for the chosen editor: job → "negotiating" with the
--    bid as the editor's price, so the client can lock it and pay.
--    New: every other bid becomes "rejected" and those editors are told.
-- ---------------------------------------------------------------------
create or replace function public.sp_bid_select(p_application uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  a record; j record;
  me uuid := auth.uid();
  label text;
begin
  select * into a from public.sp_applications where id = p_application;
  if a.id is null then raise exception 'This bid does not exist any more.'; end if;
  select * into j from public.sp_jobs where id = a.job_id for update;
  if j.client_id is distinct from me and not public.sp_core_has_role('ADMIN') then
    raise exception 'Only the client of this job can choose an editor.';
  end if;
  if j.status is distinct from 'open' or j.assigned_editor is not null then
    raise exception 'An editor has already been chosen for this job.';
  end if;
  if coalesce(a.status, 'pending') <> 'pending' then raise exception 'This bid is no longer available.'; end if;
  if exists (select 1 from public.sp_mod_flags f where f.user_id = a.editor_id and f.is_suspended) then
    raise exception 'This editor is not available right now. Please choose another bid.';
  end if;

  update public.sp_jobs
     set assigned_editor = a.editor_id, status = 'negotiating',
         proposed_amount = a.bid_amount, proposed_by = a.editor_id
   where id = j.id;
  update public.sp_applications set status = 'selected', updated_at = now() where id = a.id;
  update public.sp_applications set status = 'rejected', updated_at = now()
   where job_id = j.id and id <> a.id and coalesce(status, 'pending') = 'pending';

  label := coalesce(nullif(j.title, ''), j.category, 'project');
  insert into public.sp_notifications (user_id, title, body)
  values (a.editor_id, 'You got selected! 🎉', 'The client chose your bid for "' || label || '". Open the project to confirm the final price.');
  insert into public.sp_notifications (user_id, title, body)
  select editor_id, 'Bid not selected', 'The client chose another editor for "' || label || '". Keep bidding — new jobs come every day.'
    from public.sp_applications where job_id = j.id and id <> a.id and status = 'rejected' and updated_at > now() - interval '1 minute';

  return jsonb_build_object('job_id', j.id, 'editor_id', a.editor_id, 'amount', a.bid_amount);
end $$;
revoke all on function public.sp_bid_select(uuid) from public, anon;
grant execute on function public.sp_bid_select(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 6) Numbers for comparing bids / browsing jobs (no private data)
-- ---------------------------------------------------------------------
create or replace function public.sp_bid_editor_stats(p_editors uuid[])
returns table (editor_id uuid, completed int, active int, rating numeric, reviews int)
language sql stable security definer set search_path = public as $$
  select e.id,
         (select count(*) from public.sp_jobs j where j.assigned_editor = e.id and j.status in ('approved', 'closed'))::int,
         (select count(*) from public.sp_jobs j where j.assigned_editor = e.id and j.status in ('negotiating', 'payment-pending', 'in-progress', 'delivered'))::int,
         (select round(avg(r.stars)::numeric, 1) from public.sp_ratings r where r.editor_id = e.id),
         (select count(*) from public.sp_ratings r where r.editor_id = e.id)::int
  from unnest(p_editors) as e(id)
  where array_length(p_editors, 1) <= 100;
$$;
revoke all on function public.sp_bid_editor_stats(uuid[]) from public, anon;
grant execute on function public.sp_bid_editor_stats(uuid[]) to authenticated;

create or replace function public.sp_bid_counts(p_jobs uuid[])
returns table (job_id uuid, bids int)
language sql stable security definer set search_path = public as $$
  select j.id, (select count(*) from public.sp_applications a where a.job_id = j.id)::int
  from public.sp_jobs j
  where j.id = any(p_jobs) and j.status = 'open' and array_length(p_jobs, 1) <= 300;
$$;
revoke all on function public.sp_bid_counts(uuid[]) from public, anon;
grant execute on function public.sp_bid_counts(uuid[]) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('006', 'Job discovery + bidding (delivery time, one bid per job, eligibility, select + close other bids)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".
