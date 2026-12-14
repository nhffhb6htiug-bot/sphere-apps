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


-- ===== ORIGINAL FILE: supabase/migrations/007_payments.sql =====
-- =====================================================================
-- SPHERE — PART 7: EDITOR SELECTION + PAYMENT
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002, 003, 006 first. Adds tables/functions; deletes nothing.
-- The existing Razorpay Edge Functions keep working unchanged.
--
--   sp_payments        one payment record per project (job): pending / paid /
--                      failed / refunded. Client + editor can read their own,
--                      nobody can write it from the app.
--   sp_payment_splits  Sphere's internal split (editor share, Sphere fee, bonus
--                      pool). Admins only — never shown to clients.
--   sp_pay_lock_price  accept the other side's price → "payment-pending"
--   sp_pay_start       before Razorpay opens: is this project ready to pay? not paid already?
--   sp_pay_record      after Razorpay: remember order/payment IDs or the failure
--   Paid / refunded only come from the server side (Edge Functions → job row).
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Tables
-- ---------------------------------------------------------------------
create table if not exists public.sp_payments (
  id              uuid primary key default gen_random_uuid(),
  job_id          uuid not null,
  client_id       uuid not null,
  editor_id       uuid,
  amount          numeric(12,2) not null,
  currency        text not null default 'INR',
  status          text not null default 'pending',
  provider        text not null default 'razorpay',
  order_id        text,
  payment_id      text,
  attempts        int not null default 0,
  failure_reason  text,
  duplicate_refs  text[] not null default '{}',
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  paid_at         timestamptz,
  refunded_at     timestamptz
);
create unique index if not exists sp_payments_job_uq on public.sp_payments (job_id);   -- one payment per project
alter table public.sp_payments drop constraint if exists sp_payments_status_chk;
alter table public.sp_payments add  constraint sp_payments_status_chk check (status in ('pending', 'paid', 'failed', 'refunded'));

create table if not exists public.sp_payment_splits (
  job_id               uuid primary key,
  editor_base          numeric(12,2) not null,
  platform_fee_percent numeric(5,2)  not null,
  platform_fee         numeric(12,2) not null,
  bonus_pool           numeric(12,2) not null default 0,
  editor_payout        numeric(12,2) not null,
  updated_at           timestamptz not null default now()
);

alter table public.sp_payments       enable row level security;
alter table public.sp_payment_splits enable row level security;
drop policy if exists sp_payments_read on public.sp_payments;
create policy sp_payments_read on public.sp_payments for select to authenticated
  using (client_id = auth.uid() or editor_id = auth.uid() or public.sp_core_has_role('ADMIN'));
drop policy if exists sp_payment_splits_admin on public.sp_payment_splits;
create policy sp_payment_splits_admin on public.sp_payment_splits for select to authenticated
  using (public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_payments, public.sp_payment_splits from anon, authenticated;
revoke all on public.sp_payment_splits from anon;
grant select on public.sp_payments, public.sp_payment_splits to authenticated;

-- ---------------------------------------------------------------------
-- 2) What the job row says about payment
-- ---------------------------------------------------------------------
create or replace function public.sp_pay_status_of(p_status text, p_payment text)
returns text language sql immutable as $$
  select case
    when p_status = 'refunded' or coalesce(p_payment, '') ilike '%refund%' then 'refunded'
    when coalesce(p_payment, '') in ('escrow-held', 'paid', 'captured', 'held')
      or p_status in ('in-progress', 'delivered', 'approved', 'closed') then 'paid'
    when p_status = 'payment-pending' then 'pending'
    else null end;
$$;

-- keep sp_payments in step with the job (works with the existing Edge Functions)
create or replace function public.sp_pay_sync_job()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  st text := public.sp_pay_status_of(NEW.status, NEW.payment_status);
  amt numeric := coalesce(NEW.locked_amount, NEW.budget);
  j jsonb := to_jsonb(NEW);
  oid text := coalesce(j->>'razorpay_order_id', j->>'order_id');
  pid text := coalesce(j->>'razorpay_payment_id', j->>'payment_id');
  pct numeric;
begin
  if st is null or amt is null then return null; end if;

  insert into public.sp_payments as p (job_id, client_id, editor_id, amount, status, order_id, payment_id, paid_at, refunded_at)
  values (NEW.id, NEW.client_id, NEW.assigned_editor, amt, st, oid, pid,
          case when st = 'paid' then now() end, case when st = 'refunded' then now() end)
  on conflict (job_id) do update set
    editor_id   = excluded.editor_id,
    amount      = case when p.status in ('pending', 'failed') then excluded.amount else p.amount end,
    status      = case
                    when excluded.status = 'refunded' then 'refunded'
                    when excluded.status = 'paid' and p.status <> 'refunded' then 'paid'
                    else p.status end,          -- "pending" never overwrites failed/paid
    order_id    = coalesce(p.order_id, excluded.order_id),
    payment_id  = coalesce(p.payment_id, excluded.payment_id),
    paid_at     = case when excluded.status = 'paid' and p.paid_at is null then now() else p.paid_at end,
    refunded_at = case when excluded.status = 'refunded' and p.refunded_at is null then now() else p.refunded_at end,
    updated_at  = now();

  -- Sphere's internal split, fixed once the price is locked (admins only)
  if st = 'pending' or not exists (select 1 from public.sp_payment_splits where job_id = NEW.id) then
    pct := coalesce((select nullif(regexp_replace(value::text, '[^0-9.]', '', 'g'), '')::numeric
                       from public.sp_settings where key = 'platform_fee_percent'), 5);
    insert into public.sp_payment_splits as s (job_id, editor_base, platform_fee_percent, platform_fee, editor_payout)
    values (NEW.id, amt, pct, round(amt * pct / 100, 2), amt - round(amt * pct / 100, 2))
    on conflict (job_id) do update set
      editor_base = excluded.editor_base, platform_fee_percent = excluded.platform_fee_percent,
      platform_fee = excluded.platform_fee, editor_payout = excluded.editor_payout, updated_at = now()
    where not exists (select 1 from public.sp_payments x where x.job_id = NEW.id and x.status in ('paid', 'refunded'));
  end if;
  return null;
end $$;

drop trigger if exists sp_pay_sync_job on public.sp_jobs;
create trigger sp_pay_sync_job after insert or update of status, payment_status, locked_amount, assigned_editor on public.sp_jobs
  for each row execute function public.sp_pay_sync_job();

-- existing projects get their payment record (no change to the jobs themselves)
insert into public.sp_payments (job_id, client_id, editor_id, amount, status, paid_at, refunded_at)
select id, client_id, assigned_editor, coalesce(locked_amount, budget),
       public.sp_pay_status_of(status, payment_status),
       case when public.sp_pay_status_of(status, payment_status) = 'paid' then now() end,
       case when public.sp_pay_status_of(status, payment_status) = 'refunded' then now() end
from public.sp_jobs
where public.sp_pay_status_of(status, payment_status) is not null and coalesce(locked_amount, budget) is not null
on conflict (job_id) do nothing;

-- ---------------------------------------------------------------------
-- 3) Accept the other side's price → lock it → "payment-pending"
-- ---------------------------------------------------------------------
create or replace function public.sp_pay_lock_price(p_job uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; me uuid := auth.uid(); label text;
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if me is distinct from j.client_id and me is distinct from j.assigned_editor then raise exception 'This is not your project.'; end if;
  if j.status is distinct from 'negotiating' or j.assigned_editor is null then raise exception 'The price for this project is already decided.'; end if;
  if j.proposed_amount is null or j.proposed_amount <= 0 then raise exception 'No price has been proposed yet.'; end if;
  if j.proposed_by = me then raise exception 'Waiting for the other side to accept your price.'; end if;

  update public.sp_jobs set locked_amount = j.proposed_amount, budget = j.proposed_amount, status = 'payment-pending' where id = j.id;

  label := coalesce(nullif(j.title, ''), j.category, 'project');
  insert into public.sp_notifications (user_id, title, body) values
    (j.client_id, 'Price locked 🔒', 'Final amount ₹' || j.proposed_amount || ' for "' || label || '" is locked. Please make the payment to start the work.'),
    (j.assigned_editor, 'Price locked 🔒', 'Final amount ₹' || j.proposed_amount || ' for "' || label || '" is locked. Waiting for the client''s payment.');
  return jsonb_build_object('job_id', j.id, 'amount', j.proposed_amount);
end $$;
revoke all on function public.sp_pay_lock_price(uuid) from public, anon;
grant execute on function public.sp_pay_lock_price(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 4) Before Razorpay opens: ready to pay? not paid already?
-- ---------------------------------------------------------------------
create or replace function public.sp_pay_start(p_job uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; p record; me uuid := auth.uid();
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then return jsonb_build_object('ok', false, 'code', 'no_job', 'message', 'Project not found.'); end if;
  if me is distinct from j.client_id then return jsonb_build_object('ok', false, 'code', 'not_client', 'message', 'Only the client of this project can pay.'); end if;
  select * into p from public.sp_payments where job_id = j.id;
  if p.status = 'paid' or public.sp_pay_status_of(j.status, j.payment_status) = 'paid' then
    return jsonb_build_object('ok', false, 'code', 'paid', 'message', 'This project is already paid ✅');
  end if;
  if p.status = 'refunded' or j.status = 'refunded' then
    return jsonb_build_object('ok', false, 'code', 'refunded', 'message', 'This project was refunded.');
  end if;
  if j.status is distinct from 'payment-pending' or j.locked_amount is null then
    return jsonb_build_object('ok', false, 'code', 'not_ready', 'message', 'The price must be agreed and locked before paying.');
  end if;
  update public.sp_payments set status = 'pending', attempts = attempts + 1, failure_reason = null, updated_at = now()
   where job_id = j.id;
  return jsonb_build_object('ok', true, 'amount', j.locked_amount, 'currency', 'INR');
end $$;
revoke all on function public.sp_pay_start(uuid) from public, anon;
grant execute on function public.sp_pay_start(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 5) After Razorpay: remember the IDs, or why it failed. Never marks "paid".
-- ---------------------------------------------------------------------
create or replace function public.sp_pay_record(p_job uuid, p_result text, p_order text, p_payment text, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare p record; me uuid := auth.uid(); label text;
begin
  select * into p from public.sp_payments where job_id = p_job for update;
  if p.id is null then return; end if;
  if me is distinct from p.client_id then raise exception 'Not your payment.'; end if;
  p_order := left(nullif(btrim(p_order), ''), 80);
  p_payment := left(nullif(btrim(p_payment), ''), 80);

  if p_result = 'failed' then
    if p.status in ('pending', 'failed') then
      update public.sp_payments set status = 'failed', failure_reason = left(coalesce(p_reason, 'Payment failed'), 300),
             order_id = coalesce(p_order, order_id), updated_at = now() where id = p.id;
    end if;
  elsif p_result = 'success' then
    if p.status = 'paid' and p.payment_id is not null and p_payment is not null and p.payment_id <> p_payment then
      -- a second payment for the same project: keep it on record and tell the admins to refund it
      update public.sp_payments set duplicate_refs = array_append(duplicate_refs, p_payment), updated_at = now() where id = p.id;
      select coalesce(nullif(title, ''), category, 'project') into label from public.sp_jobs where id = p_job;
      insert into public.sp_notifications (user_id, title, body)
      select id, 'Duplicate payment ⚠️', 'Project "' || label || '" was paid twice. Refund the extra payment in Razorpay (ID ' || p_payment || ').'
        from public.profiles where upper(btrim(role)) = 'ADMIN';
    else
      update public.sp_payments set order_id = coalesce(p_order, order_id), payment_id = coalesce(payment_id, p_payment), updated_at = now() where id = p.id;
    end if;
  end if;
end $$;
revoke all on function public.sp_pay_record(uuid, text, text, text, text) from public, anon;
grant execute on function public.sp_pay_record(uuid, text, text, text, text) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('007', 'Editor selection + payment (payment records, private split, price lock, duplicate protection)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/008_project_workflow.sql =====
-- =====================================================================
-- SPHERE — PART 8: PROJECT WORKFLOW + DEADLINES
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 001, 002, 006, 007 first. Adds tables/functions; deletes nothing.
--
--   sp_project_work        the work clock of a paid project: start, deadline,
--                          4-hour grace, late flag, preview, extensions
--   sp_project_extensions  "more time" requests (editor asks, client answers)
--   sp_project_events      full timeline of every project (who did what, when)
--   Deadline = 24 hours per delivery day the editor promised in the bid
--   (no bid days → 24 hours). Grace = 4 hours. Both are settings.
--   sp_work_tick() sends reminders / "deadline passed" / "late" once each.
--   It runs every 10 minutes if pg_cron is available, and also whenever
--   someone opens the app.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings (only added if missing)
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'work_default_hours', '24' where not exists (select 1 from public.sp_settings where key = 'work_default_hours');
insert into public.sp_settings (key, value) select 'work_grace_hours', '4'    where not exists (select 1 from public.sp_settings where key = 'work_grace_hours');
insert into public.sp_settings (key, value) select 'work_fixed_hours', '0'    where not exists (select 1 from public.sp_settings where key = 'work_fixed_hours');
insert into public.sp_settings (key, value) select 'work_reminder_hours', '4' where not exists (select 1 from public.sp_settings where key = 'work_reminder_hours');

-- ---------------------------------------------------------------------
-- 2) Tables
-- ---------------------------------------------------------------------
create table if not exists public.sp_project_work (
  job_id                  uuid primary key,
  client_id               uuid not null,
  editor_id               uuid not null,
  phase                   text not null default 'active',     -- active | preview | completed | cancelled
  started_at              timestamptz not null default now(),
  hours                   int not null,
  due_at                  timestamptz not null,
  grace_hours             int not null default 4,
  extended_hours          int not null default 0,
  pending_extension_hours int,
  preview_link            text,
  preview_note            text,
  preview_at              timestamptz,
  preview_on_time         boolean,
  is_late                 boolean not null default false,
  late_since              timestamptz,
  reminded_at             timestamptz,
  due_notified_at         timestamptz,
  late_notified_at        timestamptz,
  completed_at            timestamptz,
  updated_at              timestamptz not null default now()
);
alter table public.sp_project_work drop constraint if exists sp_work_phase_chk;
alter table public.sp_project_work add  constraint sp_work_phase_chk check (phase in ('active', 'preview', 'completed', 'cancelled'));

create table if not exists public.sp_project_extensions (
  id           uuid primary key default gen_random_uuid(),
  job_id       uuid not null,
  requested_by uuid,
  hours        int not null,
  reason       text,
  status       text not null default 'pending',
  created_at   timestamptz not null default now(),
  decided_at   timestamptz,
  decided_by   uuid
);
alter table public.sp_project_extensions drop constraint if exists sp_ext_chk;
alter table public.sp_project_extensions add  constraint sp_ext_chk check (hours between 1 and 168 and status in ('pending', 'approved', 'declined')
                                                                         and (reason is null or char_length(reason) <= 300));
create unique index if not exists sp_ext_one_pending on public.sp_project_extensions (job_id) where status = 'pending';

create table if not exists public.sp_project_events (
  id       bigserial primary key,
  job_id   uuid not null,
  at       timestamptz not null default now(),
  actor_id uuid,
  kind     text not null,
  title    text not null,
  details  text
);
create index if not exists sp_events_job_idx on public.sp_project_events (job_id, at);

-- only the two people in the project (and admins) can read; nobody writes from the app
alter table public.sp_project_work       enable row level security;
alter table public.sp_project_extensions enable row level security;
alter table public.sp_project_events     enable row level security;
drop policy if exists sp_work_read on public.sp_project_work;
create policy sp_work_read on public.sp_project_work for select to authenticated
  using (client_id = auth.uid() or editor_id = auth.uid() or public.sp_core_has_role('ADMIN'));
drop policy if exists sp_ext_read on public.sp_project_extensions;
create policy sp_ext_read on public.sp_project_extensions for select to authenticated
  using (exists (select 1 from public.sp_jobs j where j.id = job_id and (j.client_id = auth.uid() or j.assigned_editor = auth.uid())) or public.sp_core_has_role('ADMIN'));
drop policy if exists sp_events_read on public.sp_project_events;
create policy sp_events_read on public.sp_project_events for select to authenticated
  using (exists (select 1 from public.sp_jobs j where j.id = job_id and (j.client_id = auth.uid() or j.assigned_editor = auth.uid())) or public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_project_work, public.sp_project_extensions, public.sp_project_events from anon, authenticated;
grant select on public.sp_project_work, public.sp_project_extensions, public.sp_project_events to authenticated;

-- ---------------------------------------------------------------------
-- 3) Small helpers
-- ---------------------------------------------------------------------
create or replace function public.sp_ist(p timestamptz)
returns text language sql immutable as $$
  select to_char(p at time zone 'Asia/Kolkata', 'DD Mon, HH12:MI AM');
$$;

create or replace function public.sp_work_event(p_job uuid, p_actor uuid, p_kind text, p_title text, p_details text default null)
returns void language sql security definer set search_path = public as $$
  insert into public.sp_project_events (job_id, actor_id, kind, title, details) values (p_job, p_actor, p_kind, p_title, p_details);
$$;

create or replace function public.sp_work_notify(p_user uuid, p_title text, p_body text)
returns void language sql security definer set search_path = public as $$
  insert into public.sp_notifications (user_id, title, body) select p_user, p_title, p_body where p_user is not null;
$$;

create or replace function public.sp_work_label(p_job uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(title, ''), category, 'project') from public.sp_jobs where id = p_job;
$$;

-- deadline hours for a project: setting override → editor's bid days × 24 → default 24
create or replace function public.sp_work_hours(p_job uuid, p_editor uuid)
returns int language plpgsql stable security definer set search_path = public as $$
declare fixed int := public.sp_setting_int('work_fixed_hours', 0); d int;
begin
  if fixed > 0 then return fixed; end if;
  select delivery_days into d from public.sp_applications
   where job_id = p_job and editor_id = p_editor order by (status = 'selected') desc limit 1;
  if coalesce(d, 0) > 0 then return d * 24; end if;
  return greatest(1, public.sp_setting_int('work_default_hours', 24));
end $$;

-- start the work clock (used when a project is paid)
create or replace function public.sp_work_start(p_job uuid, p_notify boolean)
returns void language plpgsql security definer set search_path = public as $$
declare j record; hrs int; due timestamptz; label text;
begin
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null or j.assigned_editor is null then return; end if;
  if exists (select 1 from public.sp_project_work where job_id = p_job) then return; end if;
  hrs := public.sp_work_hours(p_job, j.assigned_editor);
  due := now() + make_interval(hours => hrs);
  insert into public.sp_project_work (job_id, client_id, editor_id, started_at, hours, due_at, grace_hours)
  values (p_job, j.client_id, j.assigned_editor, now(), hrs, due, public.sp_setting_int('work_grace_hours', 4));
  label := coalesce(nullif(j.title, ''), j.category, 'project');
  perform public.sp_work_event(p_job, null, 'started', 'Work started', 'Deadline: ' || public.sp_ist(due) || ' (' || hrs || ' hours)');
  if p_notify then
    perform public.sp_work_notify(j.assigned_editor, 'Start now — project is paid ▶️',
      '"' || label || '" is paid. Deadline: ' || public.sp_ist(due) || ' (' || hrs || ' hours). Send the preview before then.');
    perform public.sp_work_notify(j.client_id, 'Your project has started ▶️',
      'The editor is working on "' || label || '". Preview expected by ' || public.sp_ist(due) || '.');
  end if;
end $$;

-- change the deadline (extension approved / time given)
create or replace function public.sp_work_apply_extension(p_job uuid, p_hours int)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare w record; base timestamptz; newdue timestamptz;
begin
  select * into w from public.sp_project_work where job_id = p_job for update;
  base := greatest(w.due_at, now());
  newdue := base + make_interval(hours => p_hours);
  update public.sp_project_work
     set due_at = newdue, extended_hours = extended_hours + p_hours, pending_extension_hours = null,
         is_late = false, late_since = null, reminded_at = null, due_notified_at = null, late_notified_at = null,
         updated_at = now()
   where job_id = p_job;
  return newdue;
end $$;

-- ---------------------------------------------------------------------
-- 4) Timeline + work clock follow the project status (works with the existing app + Edge Functions)
-- ---------------------------------------------------------------------
create or replace function public.sp_work_job_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if TG_OP = 'INSERT' then
    perform public.sp_work_event(NEW.id, NEW.client_id, 'posted', case when NEW.status = 'negotiating' then 'Direct hire sent to an editor' else 'Job posted' end, null);
    return null;
  end if;
  if NEW.status is not distinct from OLD.status then return null; end if;

  if NEW.status = 'negotiating' then
    perform public.sp_work_event(NEW.id, me, 'editor_chosen', 'Editor chosen', null);
  elsif NEW.status = 'payment-pending' then
    perform public.sp_work_event(NEW.id, me, 'price_locked', 'Price locked', '₹' || coalesce(NEW.locked_amount, NEW.budget));
  elsif NEW.status = 'in-progress' then
    perform public.sp_work_start(NEW.id, true);
  elsif NEW.status = 'delivered' then
    update public.sp_project_work set phase = 'completed', completed_at = now(), updated_at = now() where job_id = NEW.id and phase in ('active', 'preview');
    perform public.sp_work_event(NEW.id, me, 'delivered', 'Final video delivered', null);
  elsif NEW.status = 'approved' then
    perform public.sp_work_event(NEW.id, me, 'approved', 'Client approved the work', null);
  elsif NEW.status = 'closed' then
    perform public.sp_work_event(NEW.id, me, 'closed', 'Project completed', null);
  elsif NEW.status = 'refunded' then
    update public.sp_project_work set phase = 'cancelled', updated_at = now() where job_id = NEW.id and phase <> 'completed';
    perform public.sp_work_event(NEW.id, me, 'refunded', 'Project refunded', null);
  elsif NEW.status = 'open' then
    perform public.sp_work_event(NEW.id, me, 'reopened', 'Job open for bids again', null);
  end if;
  return null;
end $$;
drop trigger if exists sp_work_job_trigger on public.sp_jobs;
create trigger sp_work_job_trigger after insert or update of status on public.sp_jobs
  for each row execute function public.sp_work_job_trigger();

create or replace function public.sp_work_pay_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status is not distinct from OLD.status then return null; end if;
  if NEW.status = 'paid' then
    perform public.sp_work_event(NEW.job_id, NEW.client_id, 'paid', 'Payment received — held safely by Sphere', null);
  elsif NEW.status = 'failed' then
    perform public.sp_work_event(NEW.job_id, NEW.client_id, 'payment_failed', 'Payment attempt failed', NEW.failure_reason);
  end if;
  return null;
end $$;
drop trigger if exists sp_work_pay_trigger on public.sp_payments;
create trigger sp_work_pay_trigger after update of status on public.sp_payments
  for each row execute function public.sp_work_pay_trigger();

-- ---------------------------------------------------------------------
-- 5) Reminders, "deadline passed", "late" — each sent once per deadline
-- ---------------------------------------------------------------------
create or replace function public.sp_work_tick()
returns int language plpgsql security definer set search_path = public as $$
declare w record; rem int := public.sp_setting_int('work_reminder_hours', 4); grace_end timestamptz; label text; n int := 0;
begin
  for w in select * from public.sp_project_work where phase = 'active' for update skip locked loop
    grace_end := w.due_at + make_interval(hours => w.grace_hours);
    label := public.sp_work_label(w.job_id);

    if w.reminded_at is null and w.hours > rem and now() >= w.due_at - make_interval(hours => rem) and now() < w.due_at then
      perform public.sp_work_notify(w.editor_id, 'Deadline in ' || rem || ' hours ⏰', 'Send the preview for "' || label || '" before ' || public.sp_ist(w.due_at) || '.');
      perform public.sp_work_event(w.job_id, null, 'reminder', 'Reminder sent to the editor', rem || ' hours left');
      update public.sp_project_work set reminded_at = now() where job_id = w.job_id;
      n := n + 1;
    end if;

    if w.due_notified_at is null and now() >= w.due_at then
      perform public.sp_work_notify(w.editor_id, 'Deadline reached ⚠️',
        'The deadline for "' || label || '" has passed. You have a ' || w.grace_hours || '-hour grace period — send the preview before ' || public.sp_ist(grace_end) || '.');
      perform public.sp_work_notify(w.client_id, 'Deadline passed',
        'The editor of "' || label || '" has a ' || w.grace_hours || '-hour grace period (until ' || public.sp_ist(grace_end) || '). You can also give more time.');
      perform public.sp_work_event(w.job_id, null, 'deadline_passed', 'Deadline passed — grace period started', 'Grace until ' || public.sp_ist(grace_end));
      update public.sp_project_work set due_notified_at = now(), reminded_at = coalesce(reminded_at, now()) where job_id = w.job_id;
      n := n + 1;
    end if;

    if not w.is_late and now() >= grace_end then
      update public.sp_project_work set is_late = true, late_since = grace_end, late_notified_at = now(),
             due_notified_at = coalesce(due_notified_at, now()), reminded_at = coalesce(reminded_at, now()) where job_id = w.job_id;
      perform public.sp_work_notify(w.editor_id, 'Project is late 🔴', '"' || label || '" is late. Send the preview as soon as possible, or ask the client for more time.');
      perform public.sp_work_notify(w.client_id, 'Project is late 🔴', 'The editor missed the deadline for "' || label || '". You can give more time from the project page.');
      perform public.sp_work_event(w.job_id, null, 'late', 'Marked late — grace period over', null);
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.sp_work_tick() from public, anon;
grant execute on function public.sp_work_tick() to authenticated;

-- ---------------------------------------------------------------------
-- 6) Actions (only the right person, only at the right time)
-- ---------------------------------------------------------------------
-- editor: work is ready for preview
create or replace function public.sp_work_submit_preview(p_job uuid, p_link text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; w record; link text := btrim(coalesce(p_link, '')); note text; grace_end timestamptz; first boolean;
begin
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.assigned_editor then raise exception 'Only the editor of this project can send the preview.'; end if;
  if j.status is distinct from 'in-progress' then raise exception 'The preview can be sent while the project is in progress.'; end if;
  perform public.sp_work_start(p_job, false);
  select * into w from public.sp_project_work where job_id = p_job for update;
  if link !~* '^https?://\S+$' or char_length(link) > 500 then raise exception 'Please paste a full link that starts with https://'; end if;
  if (select (public.sp_mod_mask(link)).hard) then
    raise exception 'Please share the preview through Google Drive, YouTube (unlisted), WeTransfer or Dropbox.';
  end if;
  note := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_note, '')))).masked), 500), '');
  grace_end := w.due_at + make_interval(hours => w.grace_hours);
  first := w.preview_at is null;
  update public.sp_project_work
     set preview_link = link, preview_note = note, preview_at = now(), phase = 'preview',
         preview_on_time = case when first then now() <= grace_end else preview_on_time end,
         pending_extension_hours = null, updated_at = now()
   where job_id = p_job;
  update public.sp_project_extensions set status = 'declined', decided_at = now() where job_id = p_job and status = 'pending';
  perform public.sp_work_event(p_job, auth.uid(), case when first then 'preview' else 'preview_updated' end,
    case when first then 'Preview ready' || case when now() <= grace_end then '' else ' (late)' end else 'Preview updated' end, note);
  perform public.sp_work_notify(j.client_id, case when first then 'Preview ready 👀' else 'Preview updated 👀' end,
    'Your editor shared a ' || case when first then '' else 'new ' end || 'preview for "' || public.sp_work_label(p_job) || '". Open the project to watch it.');
  return jsonb_build_object('on_time', now() <= grace_end);
end $$;

-- editor: ask for more time
create or replace function public.sp_work_request_extension(p_job uuid, p_hours int, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare j record; w record; reason text;
begin
  select * into j from public.sp_jobs where id = p_job;
  if auth.uid() is distinct from j.assigned_editor then raise exception 'Only the editor of this project can ask for more time.'; end if;
  select * into w from public.sp_project_work where job_id = p_job for update;
  if w.job_id is null or w.phase <> 'active' then raise exception 'More time can be asked only while the work is in progress.'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 72 then raise exception 'Choose between 1 and 72 hours.'; end if;
  if exists (select 1 from public.sp_project_extensions where job_id = p_job and status = 'pending') then raise exception 'You already asked for more time. Wait for the client to answer.'; end if;
  reason := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_reason, '')))).masked), 300), '');
  insert into public.sp_project_extensions (job_id, requested_by, hours, reason) values (p_job, auth.uid(), p_hours, reason);
  update public.sp_project_work set pending_extension_hours = p_hours, updated_at = now() where job_id = p_job;
  perform public.sp_work_event(p_job, auth.uid(), 'extension_requested', 'Editor asked for ' || p_hours || ' more hours', reason);
  perform public.sp_work_notify(j.client_id, 'Editor asked for more time ⏳',
    'The editor of "' || public.sp_work_label(p_job) || '" asked for ' || p_hours || ' more hours' || coalesce(': ' || reason, '') || '. Open the project to answer.');
end $$;

-- client: answer the editor's request
create or replace function public.sp_work_answer_extension(p_job uuid, p_approve boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; x record; newdue timestamptz;
begin
  select * into j from public.sp_jobs where id = p_job;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can answer.'; end if;
  select * into x from public.sp_project_extensions where job_id = p_job and status = 'pending' for update;
  if x.id is null then raise exception 'There is no request waiting.'; end if;
  update public.sp_project_extensions set status = case when p_approve then 'approved' else 'declined' end,
         decided_at = now(), decided_by = auth.uid() where id = x.id;
  if p_approve then
    newdue := public.sp_work_apply_extension(p_job, x.hours);
    perform public.sp_work_event(p_job, auth.uid(), 'extension_approved', 'Client gave ' || x.hours || ' more hours', 'New deadline: ' || public.sp_ist(newdue));
    perform public.sp_work_notify(x.requested_by, 'More time approved ✅', 'New deadline for "' || public.sp_work_label(p_job) || '": ' || public.sp_ist(newdue) || '.');
  else
    update public.sp_project_work set pending_extension_hours = null, updated_at = now() where job_id = p_job;
    perform public.sp_work_event(p_job, auth.uid(), 'extension_declined', 'Client said no to more time', null);
    perform public.sp_work_notify(x.requested_by, 'More time not approved', 'Please send the preview for "' || public.sp_work_label(p_job) || '" as soon as possible.');
  end if;
  return jsonb_build_object('approved', p_approve, 'due_at', newdue);
end $$;

-- client: give more time without being asked
create or replace function public.sp_work_give_time(p_job uuid, p_hours int, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; w record; newdue timestamptz; note text;
begin
  select * into j from public.sp_jobs where id = p_job;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can give more time.'; end if;
  select * into w from public.sp_project_work where job_id = p_job for update;
  if w.job_id is null or w.phase <> 'active' then raise exception 'More time can be given only while the editor is working.'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 168 then raise exception 'Choose between 1 and 168 hours.'; end if;
  note := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_note, '')))).masked), 300), '');
  update public.sp_project_extensions set status = 'approved', decided_at = now(), decided_by = auth.uid() where job_id = p_job and status = 'pending';
  newdue := public.sp_work_apply_extension(p_job, p_hours);
  perform public.sp_work_event(p_job, auth.uid(), 'extension_given', 'Client gave ' || p_hours || ' more hours', 'New deadline: ' || public.sp_ist(newdue) || coalesce(' — ' || note, ''));
  perform public.sp_work_notify(j.assigned_editor, 'You got more time ⏳', 'New deadline for "' || public.sp_work_label(p_job) || '": ' || public.sp_ist(newdue) || coalesce('. Note: ' || note, '') || '.');
  return jsonb_build_object('due_at', newdue);
end $$;

revoke all on function public.sp_work_submit_preview(uuid, text, text), public.sp_work_request_extension(uuid, int, text),
              public.sp_work_answer_extension(uuid, boolean), public.sp_work_give_time(uuid, int, text) from public, anon;
grant execute on function public.sp_work_submit_preview(uuid, text, text), public.sp_work_request_extension(uuid, int, text),
              public.sp_work_answer_extension(uuid, boolean), public.sp_work_give_time(uuid, int, text) to authenticated;
revoke all on function public.sp_work_start(uuid, boolean), public.sp_work_apply_extension(uuid, int),
              public.sp_work_event(uuid, uuid, text, text, text), public.sp_work_notify(uuid, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 7) Existing projects
--    • every job gets a "Job posted" line in its timeline
--    • projects already in progress start their clock NOW (not from an old date,
--      so nobody is marked late by surprise). No notifications are sent.
-- ---------------------------------------------------------------------
insert into public.sp_project_events (job_id, at, actor_id, kind, title)
select j.id, coalesce(j.created_at, now()), j.client_id, 'posted', 'Job posted'
from public.sp_jobs j
where not exists (select 1 from public.sp_project_events e where e.job_id = j.id);

do $$
declare r record;
begin
  for r in select id from public.sp_jobs where status = 'in-progress' and assigned_editor is not null
           and not exists (select 1 from public.sp_project_work w where w.job_id = sp_jobs.id) loop
    perform public.sp_work_start(r.id, false);
  end loop;
end $$;

insert into public.sp_schema_versions (version, name)
values ('008', 'Project workflow + deadlines (clock, grace, late, extensions, preview, timeline)')
on conflict (version) do update set applied_at = now();

commit;

-- ---------------------------------------------------------------------
-- 8) Every 10 minutes (optional — needs pg_cron; the app also checks on open)
-- ---------------------------------------------------------------------
do $$
begin
  begin
    create extension if not exists pg_cron with schema pg_catalog;
  exception when others then
    raise notice 'pg_cron is not available — deadlines are checked whenever someone opens the app.';
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin
      perform cron.unschedule('sphere-deadlines');
    exception when others then null;
    end;
    perform cron.schedule('sphere-deadlines', '*/10 * * * *', 'select public.sp_work_tick()');
  end if;
exception when others then
  raise notice 'Could not schedule the deadline check: % — the app will still check on open.', sqlerrm;
end $$;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/010_project_files.sql =====
-- =====================================================================
-- SPHERE — PART 10: FILE UPLOAD + WATERMARKED PREVIEW
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 001, 002, 008 first. Adds a private bucket, a table, rules; deletes nothing.
--
--   Storage bucket  sphere-project  (PRIVATE, 50 MB per file — free plan limit)
--     <job id>/client/<file id>.<ext>   files the client shares
--     <job id>/preview/<file id>.<ext>  watermarked previews from the editor
--   Only the project's client, its editor and admins can open these files,
--   and only files reserved through sp_files_begin can be uploaded.
--   sp_project_files  every file / link / preview version of a project
--   Bigger files (over 50 MB, e.g. 1 GB+ raw footage): a Drive / Dropbox /
--   WeTransfer / OneDrive link, visible only to the two people in the project.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings + private bucket
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'file_max_mb', '50'          where not exists (select 1 from public.sp_settings where key = 'file_max_mb');
insert into public.sp_settings (key, value) select 'preview_max_minutes', '10'  where not exists (select 1 from public.sp_settings where key = 'preview_max_minutes');

insert into storage.buckets (id, name, public, file_size_limit)
values ('sphere-project', 'sphere-project', false, 52428800)
on conflict (id) do update set public = false;

-- ---------------------------------------------------------------------
-- 2) Files of a project
-- ---------------------------------------------------------------------
create table if not exists public.sp_project_files (
  id            uuid primary key default gen_random_uuid(),
  job_id        uuid not null,
  uploaded_by   uuid not null,
  kind          text not null,                 -- client_file | preview
  source        text not null,                 -- upload | link
  storage_path  text,
  external_url  text,
  file_name     text,
  mime          text,
  size_bytes    bigint,
  duration_sec  numeric(10,2),
  version       int,                           -- preview v1, v2, …
  status        text not null default 'uploading',   -- uploading | ready | failed | removed
  note          text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
alter table public.sp_project_files drop constraint if exists sp_files_chk;
alter table public.sp_project_files add  constraint sp_files_chk check (
  kind in ('client_file', 'preview') and source in ('upload', 'link')
  and status in ('uploading', 'ready', 'failed', 'removed')
  and (file_name is null or char_length(file_name) <= 120) and (note is null or char_length(note) <= 500)
  and (external_url is null or char_length(external_url) <= 500));
create unique index if not exists sp_files_path_uq on public.sp_project_files (storage_path) where storage_path is not null;
create unique index if not exists sp_files_preview_ver_uq on public.sp_project_files (job_id, version) where kind = 'preview';
create index if not exists sp_files_job_idx on public.sp_project_files (job_id, created_at);

-- is the logged-in user the client or editor of this project (or an admin)?
create or replace function public.sp_files_party(p_job text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.sp_jobs j where j.id::text = p_job
                   and (j.client_id = auth.uid() or j.assigned_editor = auth.uid()))
         or public.sp_core_has_role('ADMIN');
$$;
revoke all on function public.sp_files_party(text) from public, anon;
grant execute on function public.sp_files_party(text) to authenticated;

alter table public.sp_project_files enable row level security;
drop policy if exists sp_files_read on public.sp_project_files;
create policy sp_files_read on public.sp_project_files for select to authenticated using (public.sp_files_party(job_id::text));
revoke insert, update, delete on public.sp_project_files from anon, authenticated;
grant select on public.sp_project_files to authenticated;

-- may the logged-in user upload exactly this object? (it must be reserved by sp_files_begin)
create or replace function public.sp_files_upload_ok(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.sp_project_files f
                  where f.storage_path = p_name and f.uploaded_by = auth.uid() and f.status = 'uploading'
                    and f.created_at > now() - interval '6 hours');
$$;
revoke all on function public.sp_files_upload_ok(text) from public, anon;
grant execute on function public.sp_files_upload_ok(text) to authenticated;

-- ---------------------------------------------------------------------
-- 3) Storage rules for the private bucket
-- ---------------------------------------------------------------------
drop policy if exists sp_project_files_read   on storage.objects;
drop policy if exists sp_project_files_insert on storage.objects;
drop policy if exists sp_project_files_delete on storage.objects;
create policy sp_project_files_read on storage.objects for select to authenticated
  using (bucket_id = 'sphere-project' and public.sp_files_party((storage.foldername(name))[1]));
create policy sp_project_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'sphere-project' and public.sp_files_upload_ok(name));
create policy sp_project_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'sphere-project' and owner = auth.uid());

-- ---------------------------------------------------------------------
-- 4) Helpers
-- ---------------------------------------------------------------------
-- a preview (upload or link) is ready → same effect as Part 8 "Send preview"
create or replace function public.sp_files_mark_preview(p_job uuid, p_label text, p_note text, p_by uuid, p_version int)
returns boolean language plpgsql security definer set search_path = public as $$
declare j record; w record; grace_end timestamptz; first boolean; on_time boolean;
begin
  select * into j from public.sp_jobs where id = p_job;
  perform public.sp_work_start(p_job, false);
  select * into w from public.sp_project_work where job_id = p_job for update;
  grace_end := w.due_at + make_interval(hours => w.grace_hours);
  first := w.preview_at is null;
  on_time := now() <= grace_end;
  update public.sp_project_work
     set preview_link = p_label, preview_note = p_note, preview_at = now(), phase = 'preview',
         preview_on_time = case when first then on_time else preview_on_time end,
         pending_extension_hours = null, updated_at = now()
   where job_id = p_job and phase in ('active', 'preview');
  update public.sp_project_extensions set status = 'declined', decided_at = now() where job_id = p_job and status = 'pending';
  perform public.sp_work_event(p_job, p_by, case when first then 'preview' else 'preview_updated' end,
    'Preview v' || p_version || ' ready' || case when first and not on_time then ' (late)' else '' end, p_note);
  perform public.sp_work_notify(j.client_id, 'Preview v' || p_version || ' ready 👀',
    'Watch the watermarked preview of "' || public.sp_work_label(p_job) || '" inside Sphere.');
  return on_time;
end $$;
revoke all on function public.sp_files_mark_preview(uuid, text, text, uuid, int) from public, anon, authenticated;

-- who may add what to a project, and when
create or replace function public.sp_files_check(p_job uuid, p_kind text)
returns public.sp_jobs language plpgsql stable security definer set search_path = public as $$
declare j record;
begin
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null then raise exception 'Project not found.'; end if;
  if p_kind = 'client_file' then
    if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can add files here.'; end if;
    if j.status in ('closed', 'refunded') then raise exception 'This project is finished.'; end if;
  elsif p_kind = 'preview' then
    if auth.uid() is distinct from j.assigned_editor then raise exception 'Only the editor of this project can send a preview.'; end if;
    if j.status is distinct from 'in-progress' then raise exception 'Previews can be sent while the project is in progress.'; end if;
  else
    raise exception 'Unknown file type.';
  end if;
  return j;
end $$;

-- ---------------------------------------------------------------------
-- 5) Actions
-- ---------------------------------------------------------------------
-- reserve an upload → returns the storage path to upload to
create or replace function public.sp_files_begin(p_job uuid, p_kind text, p_name text, p_mime text, p_size bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  j record; fid uuid := gen_random_uuid(); ext text; path text; ver int;
  max_bytes bigint := public.sp_setting_int('file_max_mb', 50)::bigint * 1048576;
  nm text := left(regexp_replace(coalesce(p_name, 'file'), '[^A-Za-z0-9 ._()-]', '_', 'g'), 120);
begin
  j := public.sp_files_check(p_job, p_kind);
  if coalesce(p_size, 0) <= 0 then raise exception 'The file is empty.'; end if;
  if p_size > least(max_bytes, 52428800) then
    raise exception 'This file is bigger than % MB. Share it as a Google Drive / Dropbox / WeTransfer link instead.', least(max_bytes, 52428800) / 1048576;
  end if;
  if p_kind = 'preview' and coalesce(p_mime, '') !~* '^video/' then raise exception 'The preview must be a video.'; end if;
  if (select count(*) from public.sp_project_files where job_id = p_job and status = 'uploading' and uploaded_by = auth.uid()
        and created_at > now() - interval '6 hours') >= 10 then
    raise exception 'Too many uploads at once. Wait for the current ones to finish.';
  end if;
  ext := lower(coalesce(nullif(substring(nm from '\.([A-Za-z0-9]{1,5})$'), ''), case when p_kind = 'preview' then 'webm' else 'bin' end));
  path := p_job::text || '/' || case when p_kind = 'preview' then 'preview' else 'client' end || '/' || fid::text || '.' || ext;
  if p_kind = 'preview' then
    select coalesce(max(version), 0) + 1 into ver from public.sp_project_files where job_id = p_job and kind = 'preview';
  end if;
  insert into public.sp_project_files (id, job_id, uploaded_by, kind, source, storage_path, file_name, mime, size_bytes, version, status)
  values (fid, p_job, auth.uid(), p_kind, 'upload', path, nm, left(p_mime, 80), p_size, ver, 'uploading');
  return jsonb_build_object('id', fid, 'path', path, 'bucket', 'sphere-project', 'version', ver);
end $$;

-- upload finished (or failed)
create or replace function public.sp_files_finish(p_id uuid, p_ok boolean, p_duration numeric, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f record; obj record; j record; on_time boolean; v_note text;
begin
  select * into f from public.sp_project_files where id = p_id for update;
  if f.id is null or f.uploaded_by is distinct from auth.uid() then raise exception 'Not your upload.'; end if;
  if f.status <> 'uploading' then return jsonb_build_object('status', f.status); end if;
  if not p_ok then
    update public.sp_project_files set status = 'failed', updated_at = now() where id = f.id;
    return jsonb_build_object('status', 'failed');
  end if;
  select * into obj from storage.objects where bucket_id = 'sphere-project' and name = f.storage_path;
  if obj.name is null then raise exception 'The upload did not reach the server. Please try again.'; end if;
  v_note := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_note, '')))).masked), 500), '');
  update public.sp_project_files
     set status = 'ready', note = v_note, updated_at = now(),
         duration_sec = case when p_duration > 0 then p_duration end,
         size_bytes = coalesce(nullif(obj.metadata->>'size', '')::bigint, size_bytes)
   where id = f.id;
  select * into j from public.sp_jobs where id = f.job_id;
  if f.kind = 'preview' then
    on_time := public.sp_files_mark_preview(f.job_id, 'sphere-file:' || f.id, v_note, auth.uid(), f.version);
    return jsonb_build_object('status', 'ready', 'version', f.version, 'on_time', on_time);
  end if;
  perform public.sp_work_event(f.job_id, auth.uid(), 'file_added', 'Client added a file', f.file_name);
  perform public.sp_work_notify(j.assigned_editor, 'New project file 📎', 'The client added "' || f.file_name || '" to "' || public.sp_work_label(f.job_id) || '".');
  return jsonb_build_object('status', 'ready');
end $$;

-- a link for big files (client) or a long preview (editor)
create or replace function public.sp_files_add_link(p_job uuid, p_kind text, p_url text, p_name text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; url text := btrim(coalesce(p_url, '')); v_nm text; v_note text; ver int; fid uuid; on_time boolean;
begin
  j := public.sp_files_check(p_job, p_kind);
  if url !~* '^https://\S+$' or char_length(url) > 500 then raise exception 'Paste the full link (it starts with https://).'; end if;
  if (select (public.sp_mod_mask(url)).hard) then
    raise exception 'Use a Google Drive, YouTube (unlisted), Dropbox, WeTransfer, OneDrive or Mega link.';
  end if;
  v_nm := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_name, '')))).masked), 120), '');
  v_note := nullif(left((select (public.sp_mod_mask(btrim(coalesce(p_note, '')))).masked), 500), '');
  if p_kind = 'preview' then
    select coalesce(max(version), 0) + 1 into ver from public.sp_project_files where job_id = p_job and kind = 'preview';
  end if;
  insert into public.sp_project_files (job_id, uploaded_by, kind, source, external_url, file_name, version, status, note)
  values (p_job, auth.uid(), p_kind, 'link', url, coalesce(v_nm, case when p_kind = 'preview' then 'Preview link' else 'Shared link' end), ver, 'ready', v_note)
  returning id into fid;
  if p_kind = 'preview' then
    on_time := public.sp_files_mark_preview(p_job, url, v_note, auth.uid(), ver);
    return jsonb_build_object('id', fid, 'version', ver, 'on_time', on_time);
  end if;
  perform public.sp_work_event(p_job, auth.uid(), 'file_added', 'Client shared a link', coalesce(v_nm, 'Shared link'));
  perform public.sp_work_notify(j.assigned_editor, 'New project files 📎', 'The client shared a link for "' || public.sp_work_label(p_job) || '".');
  return jsonb_build_object('id', fid);
end $$;

-- remove a file from the list (the app then deletes the stored object)
create or replace function public.sp_files_remove(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f record;
begin
  select * into f from public.sp_project_files where id = p_id for update;
  if f.id is null then raise exception 'Not found.'; end if;
  if f.uploaded_by is distinct from auth.uid() and not public.sp_core_has_role('ADMIN') then raise exception 'Only the person who added this file can remove it.'; end if;
  if f.kind = 'preview' and f.status = 'ready' then raise exception 'Previews stay in the project history.'; end if;
  update public.sp_project_files set status = 'removed', updated_at = now() where id = f.id;
  perform public.sp_work_event(f.job_id, auth.uid(), 'file_removed', 'File removed', f.file_name);
  return jsonb_build_object('path', f.storage_path);
end $$;

revoke all on function public.sp_files_begin(uuid, text, text, text, bigint), public.sp_files_finish(uuid, boolean, numeric, text),
              public.sp_files_add_link(uuid, text, text, text, text), public.sp_files_remove(uuid), public.sp_files_check(uuid, text) from public, anon;
grant execute on function public.sp_files_begin(uuid, text, text, text, bigint), public.sp_files_finish(uuid, boolean, numeric, text),
              public.sp_files_add_link(uuid, text, text, text, text), public.sp_files_remove(uuid) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('010', 'Project files + watermarked previews (private bucket, versions, links for big files)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/011_revisions_changes.sql =====
-- =====================================================================
-- SPHERE — PART 11: REVISIONS + CHANGE REQUESTS
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 001, 002, 007, 008, 010 first. Adds tables/columns/functions; deletes nothing.
--
--   sp_revisions        every revision of a project (#1, #2 …): notes, free / paid,
--                       status awaiting_payment → open → delivered (next preview)
--   sp_change_requests  client asks for new work: details, extra price, extra time,
--                       files/link → editor accepts / rejects → (pays) → applied.
--                       Old deadline / old price are kept on the request.
--   sp_extra_payments   extra money in a project (paid revision, change price).
--                       Paid only by the server (Razorpay Edge Function) or by an
--                       admin confirming a UPI payment. Split is admins-only:
--                       revision fee → 100 % to the editor.
--   sp_project_work     + original_due_at (first deadline) — current deadline stays in due_at
--   sp_jobs             + extra_requirements (accepted changes), extra_amount (paid extras)
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings + new columns
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'revision_hours', '24' where not exists (select 1 from public.sp_settings where key = 'revision_hours');

alter table public.sp_project_work add column if not exists original_due_at timestamptz;
update public.sp_project_work set original_due_at = due_at - make_interval(hours => extended_hours) where original_due_at is null;

alter table public.sp_jobs add column if not exists extra_requirements text;
alter table public.sp_jobs add column if not exists extra_amount numeric(12,2) not null default 0;

-- ---------------------------------------------------------------------
-- 2) Tables
-- ---------------------------------------------------------------------
create table if not exists public.sp_extra_payments (
  id          uuid primary key default gen_random_uuid(),
  job_id      uuid not null,
  client_id   uuid not null,
  editor_id   uuid not null,
  kind        text not null,                 -- revision | change
  ref_id      uuid not null,                 -- sp_revisions.id or sp_change_requests.id
  amount      numeric(12,2) not null,
  status      text not null default 'pending',   -- pending | paid | failed | cancelled
  method      text,                          -- razorpay | upi
  order_id    text,
  payment_id  text,
  utr         text,
  created_at  timestamptz not null default now(),
  paid_at     timestamptz
);
alter table public.sp_extra_payments drop constraint if exists sp_extra_chk;
alter table public.sp_extra_payments add  constraint sp_extra_chk check (kind in ('revision', 'change') and status in ('pending', 'paid', 'failed', 'cancelled') and amount > 0);
create unique index if not exists sp_extra_ref_uq on public.sp_extra_payments (kind, ref_id);

create table if not exists public.sp_extra_splits (
  extra_id      uuid primary key,
  editor_share  numeric(12,2) not null,
  sphere_share  numeric(12,2) not null,
  created_at    timestamptz not null default now()
);

create table if not exists public.sp_revisions (
  id               uuid primary key default gen_random_uuid(),
  job_id           uuid not null,
  number           int not null,
  requested_by     uuid not null,
  notes            text not null,
  preview_version  int,
  is_paid          boolean not null default false,
  fee              numeric(12,2) not null default 0,
  status           text not null default 'open',   -- awaiting_payment | open | delivered | cancelled
  old_due_at       timestamptz,
  new_due_at       timestamptz,
  delivered_version int,
  created_at       timestamptz not null default now(),
  opened_at        timestamptz,
  delivered_at     timestamptz
);
alter table public.sp_revisions drop constraint if exists sp_rev_chk;
alter table public.sp_revisions add  constraint sp_rev_chk check (status in ('awaiting_payment', 'open', 'delivered', 'cancelled') and char_length(notes) between 5 and 2000);
create unique index if not exists sp_rev_num_uq on public.sp_revisions (job_id, number);

create table if not exists public.sp_change_requests (
  id               uuid primary key default gen_random_uuid(),
  job_id           uuid not null,
  requested_by     uuid not null,
  details          text not null,
  extra_price      numeric(12,2) not null default 0,
  extra_hours      int not null default 0,
  link             text,
  file_ids         uuid[] not null default '{}',
  status           text not null default 'pending',  -- pending | rejected | accepted_awaiting_payment | applied | cancelled
  editor_note      text,
  old_due_at       timestamptz,
  new_due_at       timestamptz,
  old_extra_amount numeric(12,2),
  new_extra_amount numeric(12,2),
  old_requirements text,
  created_at       timestamptz not null default now(),
  decided_at       timestamptz,
  applied_at       timestamptz
);
alter table public.sp_change_requests drop constraint if exists sp_cr_chk;
alter table public.sp_change_requests add  constraint sp_cr_chk check (
  status in ('pending', 'rejected', 'accepted_awaiting_payment', 'applied', 'cancelled')
  and extra_price >= 0 and extra_price <= 1000000 and extra_hours between 0 and 336
  and char_length(details) between 10 and 1500 and (link is null or char_length(link) <= 500));

-- read rules: only the two people in the project + admins; nobody writes from the app
alter table public.sp_extra_payments  enable row level security;
alter table public.sp_extra_splits    enable row level security;
alter table public.sp_revisions       enable row level security;
alter table public.sp_change_requests enable row level security;
drop policy if exists sp_extra_read on public.sp_extra_payments;
create policy sp_extra_read on public.sp_extra_payments for select to authenticated using (public.sp_files_party(job_id::text));
drop policy if exists sp_extra_splits_admin on public.sp_extra_splits;
create policy sp_extra_splits_admin on public.sp_extra_splits for select to authenticated using (public.sp_core_has_role('ADMIN'));
drop policy if exists sp_rev_read on public.sp_revisions;
create policy sp_rev_read on public.sp_revisions for select to authenticated using (public.sp_files_party(job_id::text));
drop policy if exists sp_cr_read on public.sp_change_requests;
create policy sp_cr_read on public.sp_change_requests for select to authenticated using (public.sp_files_party(job_id::text));
revoke insert, update, delete on public.sp_extra_payments, public.sp_extra_splits, public.sp_revisions, public.sp_change_requests from anon, authenticated;
grant select on public.sp_extra_payments, public.sp_extra_splits, public.sp_revisions, public.sp_change_requests to authenticated;

-- ---------------------------------------------------------------------
-- 3) Internal helpers
-- ---------------------------------------------------------------------
create or replace function public.sp_clean_text(p text, p_max int)
returns text language sql stable security definer set search_path = public as $$
  select nullif(left((select (public.sp_mod_mask(btrim(coalesce(p, '')))).masked), p_max), '');
$$;

-- move the work clock to a new deadline and put the project back to "editor working"
create or replace function public.sp_work_set_due(p_job uuid, p_due timestamptz)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.sp_work_start(p_job, false);
  update public.sp_project_work
     set original_due_at = coalesce(original_due_at, due_at), due_at = p_due, phase = 'active',
         is_late = false, late_since = null, reminded_at = null, due_notified_at = null, late_notified_at = null,
         pending_extension_hours = null, updated_at = now()
   where job_id = p_job and phase in ('active', 'preview');
end $$;

-- a revision becomes active: editor gets revision_hours to send the next preview
create or replace function public.sp_rev_open(p_rev uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r record; j record; olddue timestamptz; newdue timestamptz; hrs int := greatest(1, public.sp_setting_int('revision_hours', 24));
begin
  select * into r from public.sp_revisions where id = p_rev for update;
  select * into j from public.sp_jobs where id = r.job_id;
  select due_at into olddue from public.sp_project_work where job_id = r.job_id;
  newdue := now() + make_interval(hours => hrs);
  perform public.sp_work_set_due(r.job_id, newdue);
  update public.sp_revisions set status = 'open', opened_at = now(), old_due_at = olddue, new_due_at = newdue where id = r.id;
  perform public.sp_work_event(r.job_id, r.requested_by, 'revision_open', 'Revision #' || r.number || ' started', 'Next preview due ' || public.sp_ist(newdue));
  perform public.sp_work_notify(j.assigned_editor, 'Revision #' || r.number || ' requested 🔁',
    'The client wants changes in "' || public.sp_work_label(r.job_id) || '": ' || left(r.notes, 140) || ' — send the new preview by ' || public.sp_ist(newdue) || '.');
end $$;

-- an accepted change request takes effect (old values kept on the request)
create or replace function public.sp_cr_apply(p_cr uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c record; j record; w record; newdue timestamptz; stamp text;
begin
  select * into c from public.sp_change_requests where id = p_cr for update;
  select * into j from public.sp_jobs where id = c.job_id for update;
  perform public.sp_work_start(c.job_id, false);
  select * into w from public.sp_project_work where job_id = c.job_id;
  stamp := to_char(now() at time zone 'Asia/Kolkata', 'DD Mon YYYY');
  update public.sp_jobs
     set extra_requirements = concat_ws(E'\n\n', nullif(extra_requirements, ''), '[' || stamp || '] ' || c.details),
         extra_amount = coalesce(extra_amount, 0) + c.extra_price
   where id = c.job_id;
  if c.extra_hours > 0 then
    newdue := greatest(w.due_at, now()) + make_interval(hours => c.extra_hours);
  else
    newdue := w.due_at;
  end if;
  perform public.sp_work_set_due(c.job_id, newdue);
  update public.sp_change_requests
     set status = 'applied', applied_at = now(), old_due_at = w.due_at, new_due_at = newdue,
         old_extra_amount = coalesce(j.extra_amount, 0), new_extra_amount = coalesce(j.extra_amount, 0) + c.extra_price,
         old_requirements = j.extra_requirements
   where id = c.id;
  perform public.sp_work_event(c.job_id, null, 'change_applied', 'Change request applied',
    'Deadline ' || public.sp_ist(w.due_at) || ' → ' || public.sp_ist(newdue) || case when c.extra_price > 0 then ' · +₹' || c.extra_price else '' end);
  perform public.sp_work_notify(j.client_id, 'Change applied ✅', 'Your change for "' || public.sp_work_label(c.job_id) || '" is now part of the project. New deadline: ' || public.sp_ist(newdue) || '.');
  perform public.sp_work_notify(j.assigned_editor, 'Change applied ✅', 'Start the new work for "' || public.sp_work_label(c.job_id) || '". New deadline: ' || public.sp_ist(newdue) || '.');
end $$;

-- create the extra payment the client has to make (split stored for admins only)
create or replace function public.sp_extra_create(p_job uuid, p_kind text, p_ref uuid, p_amount numeric)
returns uuid language plpgsql security definer set search_path = public as $$
declare j record; xid uuid; pct numeric; ed numeric;
begin
  select * into j from public.sp_jobs where id = p_job;
  insert into public.sp_extra_payments (job_id, client_id, editor_id, kind, ref_id, amount)
  values (p_job, j.client_id, j.assigned_editor, p_kind, p_ref, p_amount)
  on conflict (kind, ref_id) do update set amount = excluded.amount
  returning id into xid;
  if p_kind = 'revision' then
    ed := p_amount;                                   -- the full revision fee goes to the editor
  else
    pct := coalesce((select nullif(regexp_replace(value::text, '[^0-9.]', '', 'g'), '')::numeric from public.sp_settings where key = 'platform_fee_percent'), 5);
    ed := p_amount - round(p_amount * pct / 100, 2);
  end if;
  insert into public.sp_extra_splits (extra_id, editor_share, sphere_share) values (xid, ed, p_amount - ed)
  on conflict (extra_id) do update set editor_share = excluded.editor_share, sphere_share = excluded.sphere_share;
  return xid;
end $$;

-- the trigger: when a new preview arrives, the open revision is delivered
create or replace function public.sp_rev_on_preview()
returns trigger language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if NEW.phase = 'preview' and (OLD.phase is distinct from 'preview' or NEW.preview_at is distinct from OLD.preview_at) then
    select max(version) into v from public.sp_project_files where job_id = NEW.job_id and kind = 'preview' and status = 'ready';
    update public.sp_revisions set status = 'delivered', delivered_at = now(), delivered_version = v
     where job_id = NEW.job_id and status = 'open';
    if found then
      perform public.sp_work_event(NEW.job_id, NEW.editor_id, 'revision_delivered', 'Revision delivered' || coalesce(' as preview v' || v, ''), null);
    end if;
  end if;
  return null;
end $$;
drop trigger if exists sp_rev_on_preview on public.sp_project_work;
create trigger sp_rev_on_preview after update of phase, preview_at on public.sp_project_work
  for each row execute function public.sp_rev_on_preview();

revoke all on function public.sp_clean_text(text, int), public.sp_work_set_due(uuid, timestamptz), public.sp_rev_open(uuid),
              public.sp_cr_apply(uuid), public.sp_extra_create(uuid, text, uuid, numeric) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4) Revisions (client)
-- ---------------------------------------------------------------------
create or replace function public.sp_rev_request(p_job uuid, p_notes text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; w record; n int; free int := public.sp_setting_int('free_revisions', 3);
        fee numeric := greatest(1, public.sp_setting_int('revision_fee', 50)); notes text; rid uuid; pv int; xid uuid;
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can ask for a revision.'; end if;
  if j.status is distinct from 'in-progress' then raise exception 'Revisions can be asked while the project is in progress.'; end if;
  select * into w from public.sp_project_work where job_id = p_job;
  if w.job_id is null or w.phase <> 'preview' then raise exception 'Ask for a revision after the editor sends a preview.'; end if;
  if exists (select 1 from public.sp_revisions where job_id = p_job and status in ('open', 'awaiting_payment')) then
    raise exception 'A revision is already waiting. Wait for the next preview first.';
  end if;
  notes := public.sp_clean_text(p_notes, 2000);
  if notes is null or char_length(notes) < 5 then raise exception 'Write what should be changed.'; end if;
  select coalesce(max(number), 0) + 1 into n from public.sp_revisions where job_id = p_job and status <> 'cancelled';
  select max(version) into pv from public.sp_project_files where job_id = p_job and kind = 'preview' and status = 'ready';
  insert into public.sp_revisions (job_id, number, requested_by, notes, preview_version, is_paid, fee, status)
  values (p_job, n, auth.uid(), notes, pv, n > free, case when n > free then fee else 0 end,
          case when n > free then 'awaiting_payment' else 'open' end)
  returning id into rid;
  if n > free then
    xid := public.sp_extra_create(p_job, 'revision', rid, fee);
    perform public.sp_work_event(p_job, auth.uid(), 'revision_requested', 'Revision #' || n || ' asked — ₹' || fee || ' to pay', left(notes, 200));
    return jsonb_build_object('id', rid, 'number', n, 'needs_payment', true, 'amount', fee, 'extra_id', xid);
  end if;
  perform public.sp_work_event(p_job, auth.uid(), 'revision_requested', 'Revision #' || n || ' asked (free)', left(notes, 200));
  perform public.sp_rev_open(rid);
  return jsonb_build_object('id', rid, 'number', n, 'needs_payment', false, 'free_left', greatest(0, free - n));
end $$;

create or replace function public.sp_rev_cancel(p_rev uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r record;
begin
  select * into r from public.sp_revisions where id = p_rev for update;
  if r.id is null or r.requested_by is distinct from auth.uid() then raise exception 'Not your revision.'; end if;
  if r.status <> 'awaiting_payment' then raise exception 'Only an unpaid revision can be cancelled.'; end if;
  update public.sp_revisions set status = 'cancelled' where id = r.id;
  update public.sp_extra_payments set status = 'cancelled' where kind = 'revision' and ref_id = r.id and status in ('pending', 'failed');
  perform public.sp_work_event(r.job_id, auth.uid(), 'revision_cancelled', 'Paid revision #' || r.number || ' cancelled', null);
end $$;

-- ---------------------------------------------------------------------
-- 5) Change requests
-- ---------------------------------------------------------------------
create or replace function public.sp_cr_create(p_job uuid, p_details text, p_extra_price numeric, p_extra_hours int, p_link text, p_file_ids uuid[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; details text; link text := nullif(btrim(coalesce(p_link, '')), ''); cid uuid; files uuid[];
begin
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can ask for a change.'; end if;
  if j.status is distinct from 'in-progress' then raise exception 'Changes can be asked while the project is in progress.'; end if;
  if exists (select 1 from public.sp_change_requests where job_id = p_job and status in ('pending', 'accepted_awaiting_payment')) then
    raise exception 'A change request is already waiting. Wait for it to finish first.';
  end if;
  details := public.sp_clean_text(p_details, 1500);
  if details is null or char_length(details) < 10 then raise exception 'Describe the change (at least 10 letters).'; end if;
  if coalesce(p_extra_price, 0) < 0 or coalesce(p_extra_price, 0) > 1000000 then raise exception 'Check the extra price.'; end if;
  if coalesce(p_extra_hours, 0) < 0 or coalesce(p_extra_hours, 0) > 336 then raise exception 'Extra time must be 0–336 hours.'; end if;
  if link is not null and (link !~* '^https://\S+$' or (select (public.sp_mod_mask(link)).hard)) then
    raise exception 'Use a Google Drive, Dropbox, WeTransfer, OneDrive or YouTube link.';
  end if;
  select coalesce(array_agg(id), '{}') into files from public.sp_project_files
   where id = any(coalesce(p_file_ids, '{}')) and job_id = p_job and kind = 'client_file' and status = 'ready';
  insert into public.sp_change_requests (job_id, requested_by, details, extra_price, extra_hours, link, file_ids)
  values (p_job, auth.uid(), details, round(coalesce(p_extra_price, 0), 2), coalesce(p_extra_hours, 0), link, files)
  returning id into cid;
  perform public.sp_work_event(p_job, auth.uid(), 'change_requested', 'Change request sent',
    left(details, 160) || case when p_extra_price > 0 then ' · +₹' || round(p_extra_price, 2) else '' end || case when p_extra_hours > 0 then ' · +' || p_extra_hours || ' h' else '' end);
  perform public.sp_work_notify(j.assigned_editor, 'Change request 📝', 'The client asked for a change in "' || public.sp_work_label(p_job) || '"'
    || case when p_extra_price > 0 then ' and offers ₹' || round(p_extra_price, 2) || ' extra' else '' end || '. Open the project to accept or reject.');
  return jsonb_build_object('id', cid);
end $$;

create or replace function public.sp_cr_answer(p_cr uuid, p_accept boolean, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c record; j record; note text; xid uuid;
begin
  select * into c from public.sp_change_requests where id = p_cr for update;
  if c.id is null then raise exception 'Not found.'; end if;
  select * into j from public.sp_jobs where id = c.job_id;
  if auth.uid() is distinct from j.assigned_editor then raise exception 'Only the editor of this project can answer.'; end if;
  if c.status <> 'pending' then raise exception 'This request was already answered.'; end if;
  note := public.sp_clean_text(p_note, 300);
  if not p_accept then
    update public.sp_change_requests set status = 'rejected', editor_note = note, decided_at = now() where id = c.id;
    perform public.sp_work_event(c.job_id, auth.uid(), 'change_rejected', 'Editor rejected the change', note);
    perform public.sp_work_notify(j.client_id, 'Change request rejected', 'The editor could not take the change for "' || public.sp_work_label(c.job_id) || '"' || coalesce(': ' || note, '.'));
    return jsonb_build_object('status', 'rejected');
  end if;
  update public.sp_change_requests set editor_note = note, decided_at = now() where id = c.id;
  perform public.sp_work_event(c.job_id, auth.uid(), 'change_accepted', 'Editor accepted the change', note);
  if c.extra_price > 0 then
    update public.sp_change_requests set status = 'accepted_awaiting_payment' where id = c.id;
    xid := public.sp_extra_create(c.job_id, 'change', c.id, c.extra_price);
    perform public.sp_work_notify(j.client_id, 'Change accepted — pay ₹' || c.extra_price || ' 💳',
      'The editor accepted your change for "' || public.sp_work_label(c.job_id) || '". Pay ₹' || c.extra_price || ' to start it.');
    return jsonb_build_object('status', 'accepted_awaiting_payment', 'extra_id', xid);
  end if;
  perform public.sp_cr_apply(c.id);
  return jsonb_build_object('status', 'applied');
end $$;

create or replace function public.sp_cr_cancel(p_cr uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c record;
begin
  select * into c from public.sp_change_requests where id = p_cr for update;
  if c.id is null or c.requested_by is distinct from auth.uid() then raise exception 'Not your request.'; end if;
  if c.status not in ('pending', 'accepted_awaiting_payment') then raise exception 'This request can no longer be cancelled.'; end if;
  update public.sp_change_requests set status = 'cancelled', decided_at = coalesce(decided_at, now()) where id = c.id;
  update public.sp_extra_payments set status = 'cancelled' where kind = 'change' and ref_id = c.id and status in ('pending', 'failed');
  perform public.sp_work_event(c.job_id, auth.uid(), 'change_cancelled', 'Client cancelled the change request', null);
end $$;

-- ---------------------------------------------------------------------
-- 6) Extra payments: paid only by the server (Razorpay) or an admin (UPI)
-- ---------------------------------------------------------------------
create or replace function public.sp_extra_mark_paid(p_extra uuid, p_method text, p_payment text, p_order text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb);
  is_server boolean := coalesce(claims->>'role', current_setting('request.jwt.claim.role', true), '') = 'service_role';
  x record;
begin
  if not is_server and not public.sp_core_has_role('ADMIN') then raise exception 'Not allowed.'; end if;
  select * into x from public.sp_extra_payments where id = p_extra for update;
  if x.id is null then raise exception 'Payment not found.'; end if;
  if x.status = 'paid' then return jsonb_build_object('status', 'paid', 'already', true); end if;
  if x.status = 'cancelled' then raise exception 'This payment was cancelled.'; end if;
  update public.sp_extra_payments set status = 'paid', paid_at = now(), method = coalesce(p_method, method),
         payment_id = coalesce(left(p_payment, 80), payment_id), order_id = coalesce(left(p_order, 80), order_id) where id = x.id;
  perform public.sp_work_event(x.job_id, x.client_id, 'extra_paid', 'Paid ₹' || x.amount || case when x.kind = 'revision' then ' for a revision' else ' for a change' end, null);
  if x.kind = 'revision' then
    perform public.sp_rev_open(x.ref_id);
  else
    perform public.sp_cr_apply(x.ref_id);
  end if;
  return jsonb_build_object('status', 'paid');
end $$;

-- UPI fallback: the client types the UPI transaction ID, an admin confirms it
create or replace function public.sp_extra_submit_utr(p_extra uuid, p_utr text)
returns void language plpgsql security definer set search_path = public as $$
declare x record; v_utr text := upper(regexp_replace(coalesce(p_utr, ''), '\s', '', 'g'));
begin
  select * into x from public.sp_extra_payments where id = p_extra for update;
  if x.id is null or x.client_id is distinct from auth.uid() then raise exception 'Not your payment.'; end if;
  if x.status not in ('pending', 'failed') then raise exception 'This payment is already %.', x.status; end if;
  if v_utr !~ '^[A-Z0-9]{10,22}$' then raise exception 'Enter the UPI transaction ID (usually 12 digits).'; end if;
  update public.sp_extra_payments set utr = v_utr, method = 'upi', status = 'pending' where id = x.id;
  insert into public.sp_notifications (user_id, title, body)
  select id, 'Extra payment to check 💳', 'A client says they paid ₹' || x.amount || ' by UPI. Open Admin Panel → Extra payments.'
  from public.profiles where upper(btrim(role)) = 'ADMIN';
end $$;

create or replace function public.sp_extra_admin(p_extra uuid, p_action text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare x record;
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  perform public.sp_admin_check_pin(p_pin := p_pin);
  select * into x from public.sp_extra_payments where id = p_extra;
  if p_action = 'confirm' then
    return public.sp_extra_mark_paid(p_extra, 'upi', x.utr, null);
  elsif p_action = 'reject' then
    update public.sp_extra_payments set status = 'failed', utr = null where id = p_extra and status = 'pending';
    insert into public.sp_notifications (user_id, title, body) values (x.client_id, 'Payment not found ⚠️',
      'We could not find your UPI payment of ₹' || x.amount || '. Please check the transaction ID and try again.');
    return jsonb_build_object('status', 'failed');
  end if;
  raise exception 'Unknown action.';
end $$;

revoke all on function public.sp_rev_request(uuid, text), public.sp_rev_cancel(uuid),
              public.sp_cr_create(uuid, text, numeric, int, text, uuid[]), public.sp_cr_answer(uuid, boolean, text), public.sp_cr_cancel(uuid),
              public.sp_extra_mark_paid(uuid, text, text, text), public.sp_extra_submit_utr(uuid, text), public.sp_extra_admin(uuid, text, text) from public, anon;
grant execute on function public.sp_rev_request(uuid, text), public.sp_rev_cancel(uuid),
              public.sp_cr_create(uuid, text, numeric, int, text, uuid[]), public.sp_cr_answer(uuid, boolean, text), public.sp_cr_cancel(uuid),
              public.sp_extra_mark_paid(uuid, text, text, text), public.sp_extra_submit_utr(uuid, text), public.sp_extra_admin(uuid, text, text) to authenticated;
grant execute on function public.sp_extra_mark_paid(uuid, text, text, text) to service_role;

insert into public.sp_schema_versions (version, name)
values ('011', 'Revisions + change requests (3 free, paid revisions, change requests, extra payments, deadline history)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".
-- Optional: deploy the Edge Function sphere-extra-payment so clients can pay ₹50 / extras by Razorpay.


-- ===== ORIGINAL FILE: supabase/migrations/012_final_disputes.sql =====
-- =====================================================================
-- SPHERE — PART 12: FINAL APPROVAL + DISPUTES + REFUNDS
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 002, 007, 008, 009, 010, 011 first. Adds tables/columns/functions; deletes nothing.
-- The existing Edge Functions release-payout and refund-payment keep doing the money part.
--
--   Editor  "Submit for final approval": final watermarked preview + the clean final
--           file link (hidden from the client until payment is released)
--           → job "delivered", review_state awaiting_client, 10-hour window.
--   Client  Release payment (existing release-payout) → project closed for complaints,
--           final file unlocked, editor payout starts (+ extras payout item)
--      or   I am not satisfied (reason required) → dispute with a full case file.
--   No answer in 10 hours → review_state team_review (Sphere team decides).
--   Sphere team: release to editor / full refund / send back to editor — never AI alone.
--   sp_disputes  one case per review: reason, AI note (advice only), decision, case snapshot
--   sp_refunds   approved → processing → refunded / failed (full refunds)
--   sp_payout_items  editor money still to pay after release (extras from Part 11)
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings + columns
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'final_review_hours', '10' where not exists (select 1 from public.sp_settings where key = 'final_review_hours');

alter table public.sp_jobs add column if not exists review_state text not null default 'none';
alter table public.sp_jobs add column if not exists final_submitted_at timestamptz;
alter table public.sp_jobs add column if not exists decision_due_at timestamptz;
-- (no check constraint: values are set only by the functions below)

-- ---------------------------------------------------------------------
-- 2) Tables
-- ---------------------------------------------------------------------
create table if not exists public.sp_final_files (
  job_id          uuid primary key,
  preview_file_id uuid,
  preview_version int,
  final_link      text not null,
  note            text,
  submitted_by    uuid not null,
  submitted_at    timestamptz not null default now()
);

create table if not exists public.sp_disputes (
  id             uuid primary key default gen_random_uuid(),
  job_id         uuid not null,
  kind           text not null,                 -- dispute (client not satisfied) | no_response (10 h passed)
  opened_by      uuid,
  category       text,                          -- quality | not_as_asked | not_delivered | late | missing | other
  details        text,
  status         text not null default 'open',  -- open | resolved_release | resolved_refund | resolved_redo | withdrawn
  ai_category    text,
  ai_summary     text,
  ai_checked_at  timestamptz,
  decision_note  text,
  decided_by     uuid,
  decided_at     timestamptz,
  snapshot       jsonb not null default '{}'::jsonb,
  created_at     timestamptz not null default now()
);
alter table public.sp_disputes drop constraint if exists sp_disputes_chk;
alter table public.sp_disputes add  constraint sp_disputes_chk check (kind in ('dispute', 'no_response')
  and status in ('open', 'resolved_release', 'resolved_refund', 'resolved_redo', 'withdrawn')
  and (details is null or char_length(details) <= 2000));
create unique index if not exists sp_disputes_one_open on public.sp_disputes (job_id) where status = 'open';

create table if not exists public.sp_refunds (
  id          uuid primary key default gen_random_uuid(),
  job_id      uuid not null,
  dispute_id  uuid,
  amount      numeric(12,2) not null,
  kind        text not null default 'full',
  status      text not null default 'approved',   -- approved | processing | refunded | failed | rejected
  reason      text,
  decided_by  uuid,
  error       text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
alter table public.sp_refunds drop constraint if exists sp_refunds_chk;
alter table public.sp_refunds add  constraint sp_refunds_chk check (kind in ('full') and status in ('approved', 'processing', 'refunded', 'failed', 'rejected'));
create unique index if not exists sp_refunds_one_active on public.sp_refunds (job_id) where status in ('approved', 'processing', 'refunded');

create table if not exists public.sp_payout_items (
  id          uuid primary key default gen_random_uuid(),
  job_id      uuid not null,
  editor_id   uuid not null,
  kind        text not null,                    -- extras (paid revisions / changes)
  amount      numeric(12,2) not null,
  status      text not null default 'pending',  -- pending | paid
  paid_at     timestamptz,
  note        text,
  created_at  timestamptz not null default now()
);
create unique index if not exists sp_payout_items_uq on public.sp_payout_items (job_id, kind);

-- read rules
alter table public.sp_final_files  enable row level security;
alter table public.sp_disputes     enable row level security;
alter table public.sp_refunds      enable row level security;
alter table public.sp_payout_items enable row level security;
drop policy if exists sp_final_read on public.sp_final_files;
create policy sp_final_read on public.sp_final_files for select to authenticated using (
  public.sp_core_has_role('ADMIN')
  or exists (select 1 from public.sp_jobs j where j.id = job_id and
             (j.assigned_editor = auth.uid() or (j.client_id = auth.uid() and j.status in ('approved', 'closed')))));
drop policy if exists sp_disputes_read on public.sp_disputes;
create policy sp_disputes_read on public.sp_disputes for select to authenticated using (public.sp_files_party(job_id::text));
drop policy if exists sp_refunds_read on public.sp_refunds;
create policy sp_refunds_read on public.sp_refunds for select to authenticated using (public.sp_files_party(job_id::text));
drop policy if exists sp_payout_items_read on public.sp_payout_items;
create policy sp_payout_items_read on public.sp_payout_items for select to authenticated using (editor_id = auth.uid() or public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_final_files, public.sp_disputes, public.sp_refunds, public.sp_payout_items from anon, authenticated;
grant select on public.sp_final_files, public.sp_disputes, public.sp_refunds, public.sp_payout_items to authenticated;

-- ---------------------------------------------------------------------
-- 3) Case file: everything about a project in one place (kept on the dispute)
-- ---------------------------------------------------------------------
create or replace function public.sp_case_snapshot(p_job uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'taken_at', now(),
    'job', (select jsonb_build_object('title', j.title, 'category', j.category, 'description', j.description, 'style', j.style_notes,
              'references', j.reference_links, 'length', j.video_length, 'format', j.video_format, 'revisions_expected', j.revisions_expected,
              'accepted_changes', j.extra_requirements, 'budget', j.budget, 'price_paid', j.locked_amount, 'extra_paid', j.extra_amount,
              'posted', j.created_at, 'status', j.status, 'client_id', j.client_id, 'editor_id', j.assigned_editor)
            from public.sp_jobs j where j.id = p_job),
    'work', (select to_jsonb(w) - 'reminded_at' - 'due_notified_at' - 'late_notified_at' from public.sp_project_work w where w.job_id = p_job),
    'final', (select jsonb_build_object('preview_version', f.preview_version, 'note', f.note, 'submitted_at', f.submitted_at) from public.sp_final_files f where f.job_id = p_job),
    'files', coalesce((select jsonb_agg(jsonb_build_object('kind', f.kind, 'name', f.file_name, 'source', f.source, 'version', f.version,
              'size', f.size_bytes, 'status', f.status, 'link', f.external_url, 'path', f.storage_path, 'note', f.note, 'at', f.created_at) order by f.created_at)
              from public.sp_project_files f where f.job_id = p_job), '[]'::jsonb),
    'revisions', coalesce((select jsonb_agg(to_jsonb(r) order by r.number) from public.sp_revisions r where r.job_id = p_job), '[]'::jsonb),
    'changes', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at) from public.sp_change_requests c where c.job_id = p_job), '[]'::jsonb),
    'extras', coalesce((select jsonb_agg(jsonb_build_object('kind', x.kind, 'amount', x.amount, 'status', x.status, 'paid_at', x.paid_at) order by x.created_at)
              from public.sp_extra_payments x where x.job_id = p_job), '[]'::jsonb),
    'payment', (select jsonb_build_object('amount', p.amount, 'status', p.status, 'paid_at', p.paid_at) from public.sp_payments p where p.job_id = p_job),
    'timeline', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'kind', e.kind, 'title', e.title, 'details', e.details) order by e.at)
              from public.sp_project_events e where e.job_id = p_job), '[]'::jsonb),
    'chat', coalesce((select jsonb_agg(x.obj order by x.at) from (
              select m.created_at as at,
                     jsonb_build_object('at', m.created_at, 'from', case when m.sender_id = j.client_id then 'client' else 'editor' end,
                                        'text', m."text", 'media', m.media_type, 'moderation', m.mod_status) as obj
              from public.sp_messages m join public.sp_jobs j on j.id = p_job
              where (m.sender_id = j.client_id and m.receiver_id = j.assigned_editor) or (m.sender_id = j.assigned_editor and m.receiver_id = j.client_id)
              order by m.created_at desc limit 300) x), '[]'::jsonb)
  );
$$;
revoke all on function public.sp_case_snapshot(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4) Money moves come from the Edge Functions → follow them here
-- ---------------------------------------------------------------------
create or replace function public.sp_final_job_before()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status is distinct from OLD.status then
    if NEW.status = 'approved' then
      NEW.review_state := 'released';
      NEW.delivery_link := coalesce(NEW.delivery_link, (select final_link from public.sp_final_files where job_id = NEW.id));
    elsif NEW.status = 'refunded' then
      NEW.review_state := 'refunded';
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists sp_final_job_before on public.sp_jobs;
create trigger sp_final_job_before before update of status on public.sp_jobs
  for each row execute function public.sp_final_job_before();

create or replace function public.sp_final_job_after()
returns trigger language plpgsql security definer set search_path = public as $$
declare extras numeric;
begin
  if NEW.status is not distinct from OLD.status then return null; end if;
  if NEW.status = 'approved' then
    update public.sp_disputes set status = case when kind = 'dispute' and decided_by is null then 'withdrawn' else 'resolved_release' end,
           decided_at = coalesce(decided_at, now()) where job_id = NEW.id and status = 'open';
    select coalesce(sum(s.editor_share), 0) into extras
      from public.sp_extra_payments x join public.sp_extra_splits s on s.extra_id = x.id where x.job_id = NEW.id and x.status = 'paid';
    if extras > 0 then
      insert into public.sp_payout_items (job_id, editor_id, kind, amount, note)
      values (NEW.id, NEW.assigned_editor, 'extras', extras, 'Paid revisions / change requests')
      on conflict (job_id, kind) do nothing;
    end if;
    perform public.sp_work_event(NEW.id, auth.uid(), 'released', 'Payment released — project complete', null);
    perform public.sp_work_notify(NEW.assigned_editor, 'Payment released 🎉', '"' || public.sp_work_label(NEW.id) || '" is approved. Your payout has started.');
  elsif NEW.status = 'refunded' then
    update public.sp_refunds set status = 'refunded', updated_at = now() where job_id = NEW.id and status in ('approved', 'processing');
    update public.sp_disputes set status = 'resolved_refund', decided_at = coalesce(decided_at, now()) where job_id = NEW.id and status = 'open';
    perform public.sp_work_event(NEW.id, auth.uid(), 'refund_done', 'Full refund sent to the client', null);
    perform public.sp_work_notify(NEW.client_id, 'Refund sent 💸', 'Your payment for "' || public.sp_work_label(NEW.id) || '" is refunded. It reaches your account in 5–7 working days.');
    perform public.sp_work_notify(NEW.assigned_editor, 'Project refunded', '"' || public.sp_work_label(NEW.id) || '" was refunded to the client by the Sphere team.');
  end if;
  return null;
end $$;
drop trigger if exists sp_final_job_after on public.sp_jobs;
create trigger sp_final_job_after after update of status on public.sp_jobs
  for each row execute function public.sp_final_job_after();

-- after release, complaints about that project are closed
create or replace function public.sp_final_report_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.job_id is not null and exists (select 1 from public.sp_jobs j where j.id = NEW.job_id and j.status in ('approved', 'closed')) then
    raise exception 'Payment for this project was released, so complaints are closed. For help, contact Sphere support.';
  end if;
  return NEW;
end $$;
drop trigger if exists sp_final_report_guard on public.sp_reports;
create trigger sp_final_report_guard before insert on public.sp_reports
  for each row execute function public.sp_final_report_guard();

-- ---------------------------------------------------------------------
-- 5) Editor: submit for final approval
-- ---------------------------------------------------------------------
create or replace function public.sp_final_submit(p_job uuid, p_preview uuid, p_final_link text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; f record; link text := btrim(coalesce(p_final_link, '')); hrs int := greatest(1, public.sp_setting_int('final_review_hours', 10)); due timestamptz;
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.assigned_editor then raise exception 'Only the editor of this project can submit it.'; end if;
  if j.status is distinct from 'in-progress' then raise exception 'Only a project in progress can be submitted.'; end if;
  if exists (select 1 from public.sp_revisions where job_id = p_job and status in ('open', 'awaiting_payment')) then
    raise exception 'A revision is still open. Send its preview first.';
  end if;
  if exists (select 1 from public.sp_change_requests where job_id = p_job and status in ('pending', 'accepted_awaiting_payment')) then
    raise exception 'A change request is still waiting.';
  end if;
  select * into f from public.sp_project_files where id = p_preview and job_id = p_job and kind = 'preview' and status = 'ready';
  if f.id is null then raise exception 'Choose the final preview (send a watermarked preview first).'; end if;
  if link !~* '^https://\S+$' or char_length(link) > 500 or (select (public.sp_mod_mask(link)).hard) then
    raise exception 'Add the clean final video as a Google Drive, Dropbox, WeTransfer, OneDrive or Mega link.';
  end if;
  insert into public.sp_final_files (job_id, preview_file_id, preview_version, final_link, note, submitted_by)
  values (p_job, f.id, f.version, link, public.sp_clean_text(p_note, 500), auth.uid())
  on conflict (job_id) do update set preview_file_id = excluded.preview_file_id, preview_version = excluded.preview_version,
     final_link = excluded.final_link, note = excluded.note, submitted_at = now();
  due := now() + make_interval(hours => hrs);
  update public.sp_jobs set status = 'delivered', review_state = 'awaiting_client', final_submitted_at = now(), decision_due_at = due where id = p_job;
  perform public.sp_work_event(p_job, auth.uid(), 'final_submitted', 'Final preview v' || f.version || ' submitted for approval', 'Client decides by ' || public.sp_ist(due));
  perform public.sp_work_notify(j.client_id, 'Final video ready — your decision 🎬',
    'Watch the final preview of "' || public.sp_work_label(p_job) || '" and choose Release payment or Not satisfied within ' || hrs || ' hours.');
  return jsonb_build_object('decision_due_at', due, 'version', f.version);
end $$;

-- ---------------------------------------------------------------------
-- 6) Client: not satisfied → dispute (also: editor never delivered)
-- ---------------------------------------------------------------------
create or replace function public.sp_dispute_open(p_job uuid, p_category text, p_details text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; w record; details text; did uuid; cat text := lower(coalesce(p_category, 'other'));
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can open a dispute.'; end if;
  if j.status in ('approved', 'closed') then raise exception 'You already released the payment, so this project is closed.'; end if;
  if j.status = 'refunded' then raise exception 'This project was refunded.'; end if;
  if cat not in ('quality', 'not_as_asked', 'not_delivered', 'late', 'missing', 'other') then cat := 'other'; end if;
  if j.status = 'in-progress' then
    select * into w from public.sp_project_work where job_id = p_job;
    if not (w.job_id is not null and w.phase = 'active' and w.is_late and w.preview_at is null) then
      raise exception 'You can do this after the final preview — or if the editor is late and sent nothing.';
    end if;
    cat := 'not_delivered';
  elsif j.status is distinct from 'delivered' then
    raise exception 'This project is not waiting for your decision.';
  end if;
  if exists (select 1 from public.sp_disputes where job_id = p_job and status = 'open' and kind = 'dispute') then
    raise exception 'A dispute is already open. The Sphere team is reviewing it.';
  end if;
  details := public.sp_clean_text(p_details, 2000);
  if details is null or char_length(details) < 20 then raise exception 'Please explain the problem (at least 20 letters).'; end if;
  -- a "no response" review becomes this dispute
  update public.sp_disputes set status = 'withdrawn' where job_id = p_job and status = 'open' and kind = 'no_response';
  insert into public.sp_disputes (job_id, kind, opened_by, category, details, snapshot)
  values (p_job, 'dispute', auth.uid(), cat, details, public.sp_case_snapshot(p_job))
  returning id into did;
  update public.sp_jobs set review_state = 'disputed' where id = p_job;
  perform public.sp_work_event(p_job, auth.uid(), 'dispute_opened', 'Client is not satisfied — dispute opened', cat || ': ' || left(details, 160));
  perform public.sp_work_notify(j.assigned_editor, 'Client opened a dispute ⚖️',
    'The client is not satisfied with "' || public.sp_work_label(p_job) || '". The Sphere team will review the case and contact you.');
  insert into public.sp_notifications (user_id, title, body)
  select id, 'New dispute ⚖️', 'Project "' || public.sp_work_label(p_job) || '" — ' || cat || '. Open Admin Panel → Reviews & disputes.'
  from public.profiles where upper(btrim(role)) = 'ADMIN';
  return jsonb_build_object('id', did);
end $$;

-- ---------------------------------------------------------------------
-- 7) 10-hour window → Sphere team review
-- ---------------------------------------------------------------------
create or replace function public.sp_final_tick()
returns int language plpgsql security definer set search_path = public as $$
declare j record; n int := 0;
begin
  for j in select * from public.sp_jobs
           where status = 'delivered' and review_state = 'awaiting_client' and decision_due_at is not null and decision_due_at <= now()
           for update skip locked loop
    update public.sp_jobs set review_state = 'team_review' where id = j.id;
    insert into public.sp_disputes (job_id, kind, category, details, snapshot)
    values (j.id, 'no_response', 'other', 'The client did not decide within the review window.', public.sp_case_snapshot(j.id))
    on conflict do nothing;
    perform public.sp_work_event(j.id, null, 'team_review', 'No answer in time — sent to the Sphere team', null);
    perform public.sp_work_notify(j.client_id, 'Sphere team is reviewing ⏳',
      'You did not decide on "' || public.sp_work_label(j.id) || '" in time, so the Sphere team will review it. You can still release the payment or tell us what is wrong.');
    perform public.sp_work_notify(j.assigned_editor, 'Sent to Sphere review', 'The client did not answer in time for "' || public.sp_work_label(j.id) || '". The Sphere team is reviewing it.');
    insert into public.sp_notifications (user_id, title, body)
    select id, 'Project needs review ⏳', '"' || public.sp_work_label(j.id) || '" — the client did not answer in time. Admin Panel → Reviews & disputes.'
    from public.profiles where upper(btrim(role)) = 'ADMIN';
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.sp_final_tick() from public, anon;
grant execute on function public.sp_final_tick() to authenticated;

-- ---------------------------------------------------------------------
-- 8) Sphere team decisions (Admin PIN). Money moves through the Edge Functions.
-- ---------------------------------------------------------------------
create or replace function public.sp_case_decide(p_dispute uuid, p_decision text, p_note text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare d record; j record; note text := btrim(coalesce(p_note, '')); rid uuid; hrs int := greatest(1, public.sp_setting_int('revision_hours', 24));
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  perform public.sp_admin_check_pin(p_pin := p_pin);
  select * into d from public.sp_disputes where id = p_dispute for update;
  if d.id is null then raise exception 'Case not found.'; end if;
  if d.status <> 'open' then raise exception 'This case is already closed.'; end if;
  if char_length(note) < 5 then raise exception 'Write a short decision note.'; end if;
  select * into j from public.sp_jobs where id = d.job_id for update;
  update public.sp_disputes set decision_note = left(note, 1000), decided_by = auth.uid(), decided_at = now() where id = d.id;

  if p_decision = 'release' then
    perform public.sp_work_event(j.id, auth.uid(), 'decision', 'Sphere team: release to the editor', note);
    return jsonb_build_object('next', 'release-payout', 'job_id', j.id);
  elsif p_decision = 'refund' then
    if j.status in ('approved', 'closed', 'refunded') then raise exception 'This project cannot be refunded now.'; end if;
    if not exists (select 1 from public.sp_payments where job_id = j.id and status = 'paid') then raise exception 'There is no paid payment to refund.'; end if;
    insert into public.sp_refunds (job_id, dispute_id, amount, reason, decided_by, status)
    values (j.id, d.id, (select amount from public.sp_payments where job_id = j.id), left(note, 500), auth.uid(), 'approved')
    returning id into rid;
    perform public.sp_work_event(j.id, auth.uid(), 'refund_approved', 'Sphere team approved a full refund', note);
    perform public.sp_work_notify(j.client_id, 'Refund approved ✅', 'The Sphere team approved a full refund for "' || public.sp_work_label(j.id) || '". It is being processed.');
    return jsonb_build_object('next', 'refund-payment', 'job_id', j.id, 'refund_id', rid);
  elsif p_decision = 'redo' then
    update public.sp_jobs set status = 'in-progress', review_state = 'redo', decision_due_at = null where id = j.id;
    update public.sp_project_work set phase = 'active', completed_at = null, due_at = now() + make_interval(hours => hrs),
           is_late = false, late_since = null, reminded_at = null, due_notified_at = null, late_notified_at = null, updated_at = now()
     where job_id = j.id;
    update public.sp_disputes set status = 'resolved_redo' where id = d.id;
    perform public.sp_work_event(j.id, auth.uid(), 'decision', 'Sphere team: editor must fix and resubmit', note);
    perform public.sp_work_notify(j.assigned_editor, 'Fix needed 🔧', 'Sphere team: ' || left(note, 160) || ' — resubmit "' || public.sp_work_label(j.id) || '" within ' || hrs || ' hours.');
    perform public.sp_work_notify(j.client_id, 'Sphere team decision', 'The editor will fix "' || public.sp_work_label(j.id) || '" and send it again.');
    return jsonb_build_object('next', null);
  end if;
  raise exception 'Unknown decision.';
end $$;

-- the refund call to Razorpay started / failed (admin)
create or replace function public.sp_refund_mark(p_refund uuid, p_status text, p_error text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  if p_status not in ('processing', 'failed') then raise exception 'Bad status.'; end if;
  update public.sp_refunds set status = p_status, error = left(p_error, 300), updated_at = now()
   where id = p_refund and status in ('approved', 'processing', 'failed');
end $$;

-- AI may help sort a case; the decision always stays with the Sphere team
create or replace function public.sp_case_ai_note(p_dispute uuid, p_category text, p_summary text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  update public.sp_disputes set ai_category = left(p_category, 40), ai_summary = left(p_summary, 1500), ai_checked_at = now() where id = p_dispute;
end $$;

-- editor extras paid by hand (admin)
create or replace function public.sp_payout_item_paid(p_item uuid, p_note text, p_pin text)
returns void language plpgsql security definer set search_path = public as $$
declare it record;
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  perform public.sp_admin_check_pin(p_pin := p_pin);
  update public.sp_payout_items set status = 'paid', paid_at = now(), note = coalesce(nullif(btrim(p_note), ''), note) where id = p_item and status = 'pending'
  returning * into it;
  if it.id is not null then
    perform public.sp_work_notify(it.editor_id, 'Extra payout sent 💸', '₹' || it.amount || ' for paid revisions / changes on "' || public.sp_work_label(it.job_id) || '" was sent to you.');
  end if;
end $$;

-- can this project be fully refunded right now? (shown to the Sphere team)
create or replace function public.sp_refund_eligibility(p_job uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare j record; p record; reasons text[] := '{}';
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  select * into j from public.sp_jobs where id = p_job;
  select * into p from public.sp_payments where job_id = p_job;
  if p.status is distinct from 'paid' then reasons := reasons || 'Payment is not in "paid" state'; end if;
  if j.status in ('approved', 'closed') then reasons := reasons || 'Payment was already released to the editor'; end if;
  if j.status = 'refunded' then reasons := reasons || 'Already refunded'; end if;
  return jsonb_build_object('eligible', cardinality(reasons) = 0, 'reasons', reasons, 'amount', p.amount);
end $$;

revoke all on function public.sp_final_submit(uuid, uuid, text, text), public.sp_dispute_open(uuid, text, text),
              public.sp_case_decide(uuid, text, text, text), public.sp_refund_mark(uuid, text, text), public.sp_case_ai_note(uuid, text, text),
              public.sp_payout_item_paid(uuid, text, text), public.sp_refund_eligibility(uuid) from public, anon;
grant execute on function public.sp_final_submit(uuid, uuid, text, text), public.sp_dispute_open(uuid, text, text),
              public.sp_case_decide(uuid, text, text, text), public.sp_refund_mark(uuid, text, text), public.sp_case_ai_note(uuid, text, text),
              public.sp_payout_item_paid(uuid, text, text), public.sp_refund_eligibility(uuid) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('012', 'Final approval + disputes + refunds (10-hour window, case files, team decisions)')
on conflict (version) do update set applied_at = now();

commit;

-- every 10 minutes together with the deadline check (if pg_cron is available)
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin perform cron.unschedule('sphere-final-review'); exception when others then null; end;
    perform cron.schedule('sphere-final-review', '*/10 * * * *', 'select public.sp_final_tick()');
  end if;
exception when others then
  raise notice 'Could not schedule the final review check: % — the app checks on open.', sqlerrm;
end $$;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/013_ratings_bonus.sql =====
-- =====================================================================
-- SPHERE — PART 13: RATINGS + PERFORMANCE BONUS + LATE DEDUCTION
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 007, 008, 009, 010, 011, 012 first. Adds tables/functions; deletes nothing.
--
--   sp_project_ratings  client rates the editor −3 … +3 (+ optional feedback), once per project.
--                       Old 1–5 stars are still written (−3→1 … +3→5) so existing screens keep working.
--   sp_delivery_checks  every preview delivery vs the deadline valid at that moment
--                       (extensions + change requests included): hours early / hours late.
--   sp_settlements      one row per project, admins only:
--       pool            = client payment − editor base          (editor base = what the editor gets paid)
--       Sphere          = 50 % of the pool, always
--       bonus pool      = the other 50 %, in 4 equal parts — one part per condition met:
--         1) first delivery ≥ 5 h before the valid deadline
--         2) client rating +3
--         3) released by the client without a dispute, with ≤ 1 revision
--         4) clean outcome: every delivery inside its deadline, no team "fix" decision,
--            no refund, no blocked contact-sharing messages from the editor in this project
--       Late after the 4-hour grace → no bonus at all, and ₹10 per late hour is deducted
--       (late_fee_per_hour), at most the editor base.
--   Settlement is provisional at release and final after the rating (or after
--   rating_window_days without one). Final rows never change again.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Settings
-- ---------------------------------------------------------------------
insert into public.sp_settings (key, value) select 'late_fee_per_hour', '10'   where not exists (select 1 from public.sp_settings where key = 'late_fee_per_hour');
insert into public.sp_settings (key, value) select 'bonus_early_hours', '5'    where not exists (select 1 from public.sp_settings where key = 'bonus_early_hours');
insert into public.sp_settings (key, value) select 'rating_window_days', '7'   where not exists (select 1 from public.sp_settings where key = 'rating_window_days');

alter table public.sp_jobs add column if not exists released_at timestamptz;

-- ---------------------------------------------------------------------
-- 2) Tables
-- ---------------------------------------------------------------------
create table if not exists public.sp_project_ratings (
  id         uuid primary key default gen_random_uuid(),
  job_id     uuid not null,
  editor_id  uuid not null,
  client_id  uuid not null,
  score      int not null,
  feedback   text,
  created_at timestamptz not null default now()
);
create unique index if not exists sp_project_ratings_job_uq on public.sp_project_ratings (job_id);
alter table public.sp_project_ratings drop constraint if exists sp_project_ratings_chk;
alter table public.sp_project_ratings add  constraint sp_project_ratings_chk check (score between -3 and 3 and (feedback is null or char_length(feedback) <= 1000));

create table if not exists public.sp_delivery_checks (
  id           bigserial primary key,
  job_id       uuid not null,
  kind         text not null,              -- main (first preview) | followup (revision / change)
  due_at       timestamptz not null,       -- deadline valid at that moment
  grace_hours  int not null,
  delivered_at timestamptz not null,
  early_hours  numeric(8,2) not null,      -- negative = after the deadline
  late_hours   int not null default 0,     -- started hours after deadline + grace (5-minute tolerance)
  created_at   timestamptz not null default now()
);
alter table public.sp_delivery_checks add column if not exists late_minutes int not null default 0;
create unique index if not exists sp_delivery_checks_uq on public.sp_delivery_checks (job_id, delivered_at);

create table if not exists public.sp_settlements (
  job_id            uuid primary key,
  editor_id         uuid not null,
  client_paid       numeric(12,2) not null,
  editor_base       numeric(12,2) not null,
  pool              numeric(12,2) not null,
  sphere_guaranteed numeric(12,2) not null,
  bonus_pool        numeric(12,2) not null,
  part_value        numeric(12,2) not null,
  c_early           boolean not null default false,
  c_rating          boolean not null default false,
  c_revisions       boolean not null default false,
  c_quality         boolean not null default false,
  conditions_met    int not null default 0,
  late_hours        int not null default 0,
  late_deduction    numeric(12,2) not null default 0,
  bonus_awarded     numeric(12,2) not null default 0,
  sphere_total      numeric(12,2) not null,
  net_adjustment    numeric(12,2) not null default 0,   -- bonus − deduction for the editor
  status            text not null default 'provisional', -- provisional | final
  details           jsonb not null default '{}'::jsonb,
  computed_at       timestamptz not null default now(),
  finalized_at      timestamptz
);

-- read rules
alter table public.sp_project_ratings enable row level security;
alter table public.sp_delivery_checks enable row level security;
alter table public.sp_settlements     enable row level security;
drop policy if exists sp_project_ratings_read on public.sp_project_ratings;
create policy sp_project_ratings_read on public.sp_project_ratings for select to authenticated
  using (client_id = auth.uid() or editor_id = auth.uid() or public.sp_core_has_role('ADMIN'));
drop policy if exists sp_delivery_checks_read on public.sp_delivery_checks;
create policy sp_delivery_checks_read on public.sp_delivery_checks for select to authenticated using (public.sp_files_party(job_id::text));
drop policy if exists sp_settlements_admin on public.sp_settlements;
create policy sp_settlements_admin on public.sp_settlements for select to authenticated using (public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_project_ratings, public.sp_delivery_checks, public.sp_settlements from anon, authenticated;
grant select on public.sp_project_ratings, public.sp_delivery_checks, public.sp_settlements to authenticated;

-- public rating history for editor pages (no client names)
create or replace view public.sp_editor_ratings_public as
  select r.editor_id, r.score, r.feedback, r.created_at, j.category
  from public.sp_project_ratings r left join public.sp_jobs j on j.id = r.job_id;
grant select on public.sp_editor_ratings_public to authenticated;

-- (sp_payout_items from Part 12 also holds kind = bonus (to pay) and kind = deduction (to recover))

-- ---------------------------------------------------------------------
-- 3) Every preview = a delivery check against the deadline valid right then
-- ---------------------------------------------------------------------
create or replace function public.sp_delivery_check_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
declare late_min int; late int;
begin
  if NEW.preview_at is null or NEW.preview_at is not distinct from OLD.preview_at then return null; end if;
  late_min := greatest(0, floor(extract(epoch from (NEW.preview_at - (NEW.due_at + make_interval(hours => NEW.grace_hours)))) / 60.0))::int;
  -- every started hour counts, with 5 minutes tolerance (2 h 3 min = 2 hours, 2 h 10 min = 3 hours)
  late := case when late_min <= 5 then 0 else ceil((late_min - 5) / 60.0)::int end;
  insert into public.sp_delivery_checks (job_id, kind, due_at, grace_hours, delivered_at, early_hours, late_hours, late_minutes)
  values (NEW.job_id,
          case when not exists (select 1 from public.sp_delivery_checks c where c.job_id = NEW.job_id) then 'main' else 'followup' end,
          NEW.due_at, NEW.grace_hours, NEW.preview_at,
          round(extract(epoch from (NEW.due_at - NEW.preview_at)) / 3600.0, 2), late, late_min)
  on conflict (job_id, delivered_at) do nothing;
  return null;
end $$;
drop trigger if exists sp_delivery_check_trigger on public.sp_project_work;
create trigger sp_delivery_check_trigger after update of preview_at on public.sp_project_work
  for each row execute function public.sp_delivery_check_trigger();

-- ---------------------------------------------------------------------
-- 4) The calculation (internal). Final rows are never recalculated.
-- ---------------------------------------------------------------------
create or replace function public.sp_bonus_compute(p_job uuid, p_finalize boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  j record; s record; pay numeric; base numeric; pool numeric; guaranteed numeric; bpool numeric; part numeric;
  pct numeric; fee_per_hour numeric := public.sp_setting_int('late_fee_per_hour', 10);
  early_need numeric := public.sp_setting_int('bonus_early_hours', 5);
  main_early numeric; late_h int; rating int; revs int; disputed boolean; redo boolean; refunded boolean; contact_flags int; any_after_deadline boolean;
  c1 boolean; c2 boolean; c3 boolean; c4 boolean; met int; bonus numeric; deduction numeric;
begin
  select * into s from public.sp_settlements where job_id = p_job;
  if s.job_id is not null and s.status = 'final' then return to_jsonb(s); end if;
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null or j.assigned_editor is null then return null; end if;

  -- money: client payment vs what the editor is paid for the project
  select amount into pay from public.sp_payments where job_id = p_job and status in ('paid', 'refunded');
  pay := coalesce(pay, j.locked_amount, 0);
  pct := coalesce((select nullif(regexp_replace(value::text, '[^0-9.]', '', 'g'), '')::numeric from public.sp_settings where key = 'platform_fee_percent'), 5);
  base := coalesce(nullif(to_jsonb(j)->>'editor_amount', '')::numeric, round(pay * (100 - pct) / 100, 2));
  base := least(base, pay);
  pool := greatest(0, pay - base);
  guaranteed := round(pool / 2, 2);
  bpool := pool - guaranteed;
  part := round(bpool / 4, 2);

  -- delivery performance (deadline valid at each delivery: extensions + change requests included)
  select early_hours into main_early from public.sp_delivery_checks where job_id = p_job and kind = 'main' order by delivered_at limit 1;
  select coalesce(sum(late_hours), 0), coalesce(bool_or(early_hours < 0), false) into late_h, any_after_deadline
    from public.sp_delivery_checks where job_id = p_job;
  select score into rating from public.sp_project_ratings where job_id = p_job;
  select count(*) into revs from public.sp_revisions where job_id = p_job and status <> 'cancelled';
  disputed := exists (select 1 from public.sp_disputes where job_id = p_job and kind = 'dispute');
  redo := exists (select 1 from public.sp_disputes where job_id = p_job and status = 'resolved_redo');
  refunded := j.status = 'refunded';
  select count(*) into contact_flags from public.sp_messages m
   where m.job_id = p_job and m.sender_id = j.assigned_editor and (m.mod_status in ('removed') or m."text" like '%📵%');

  c1 := main_early is not null and main_early >= early_need;
  c2 := coalesce(rating, -99) >= 3;
  c3 := j.status in ('approved', 'closed') and not disputed and revs <= 1;
  c4 := not refunded and not redo and contact_flags = 0 and not any_after_deadline and main_early is not null;
  met := (c1)::int + (c2)::int + (c3)::int + (c4)::int;
  bonus := case when late_h > 0 or refunded then 0 else part * met end;
  deduction := case when refunded then 0 else least(base, late_h * fee_per_hour) end;

  insert into public.sp_settlements as t (job_id, editor_id, client_paid, editor_base, pool, sphere_guaranteed, bonus_pool, part_value,
         c_early, c_rating, c_revisions, c_quality, conditions_met, late_hours, late_deduction, bonus_awarded, sphere_total, net_adjustment,
         status, details, computed_at, finalized_at)
  values (p_job, j.assigned_editor, pay, base, pool, guaranteed, bpool, part, c1, c2, c3, c4, met, late_h, deduction, bonus,
          pool - bonus, bonus - deduction, case when p_finalize then 'final' else 'provisional' end,
          jsonb_build_object('first_delivery_hours_before_deadline', main_early, 'needed_hours_before', early_need, 'rating', rating,
                             'revisions', revs, 'dispute', disputed, 'team_fix', redo, 'refunded', refunded, 'contact_flags', contact_flags,
                             'any_delivery_after_deadline', any_after_deadline, 'late_fee_per_hour', fee_per_hour, 'platform_fee_percent', pct,
                             'late_rule', 'no bonus when late after the grace period'),
          now(), case when p_finalize then now() end)
  on conflict (job_id) do update set
    editor_id = excluded.editor_id, client_paid = excluded.client_paid, editor_base = excluded.editor_base, pool = excluded.pool,
    sphere_guaranteed = excluded.sphere_guaranteed, bonus_pool = excluded.bonus_pool, part_value = excluded.part_value,
    c_early = excluded.c_early, c_rating = excluded.c_rating, c_revisions = excluded.c_revisions, c_quality = excluded.c_quality,
    conditions_met = excluded.conditions_met, late_hours = excluded.late_hours, late_deduction = excluded.late_deduction,
    bonus_awarded = excluded.bonus_awarded, sphere_total = excluded.sphere_total, net_adjustment = excluded.net_adjustment,
    status = excluded.status, details = excluded.details, computed_at = now(), finalized_at = excluded.finalized_at
  where t.status = 'provisional';

  update public.sp_payment_splits set bonus_pool = bpool, updated_at = now() where job_id = p_job;

  if p_finalize then
    if bonus > 0 then
      insert into public.sp_payout_items (job_id, editor_id, kind, amount, note)
      values (p_job, j.assigned_editor, 'bonus', bonus, met || ' of 4 bonus conditions met') on conflict (job_id, kind) do nothing;
    end if;
    if deduction > 0 then
      insert into public.sp_payout_items (job_id, editor_id, kind, amount, note)
      values (p_job, j.assigned_editor, 'deduction', deduction, late_h || ' late hours × ₹' || fee_per_hour || ' — recover from the next payout') on conflict (job_id, kind) do nothing;
    end if;
    perform public.sp_work_event(p_job, null, 'settled',
      'Editor earnings settled: bonus ₹' || bonus || case when deduction > 0 then ', late deduction ₹' || deduction else '' end, null);
  end if;
  select * into s from public.sp_settlements where job_id = p_job;
  return to_jsonb(s);
end $$;
revoke all on function public.sp_bonus_compute(uuid, boolean) from public, anon, authenticated;

-- provisional numbers as soon as the payment is released
create or replace function public.sp_bonus_on_release()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status is distinct from OLD.status and NEW.status = 'approved' then
    update public.sp_jobs set released_at = coalesce(released_at, now()) where id = NEW.id;
    perform public.sp_bonus_compute(NEW.id, false);
  end if;
  return null;
end $$;
drop trigger if exists sp_bonus_on_release on public.sp_jobs;
create trigger sp_bonus_on_release after update of status on public.sp_jobs
  for each row execute function public.sp_bonus_on_release();

-- ---------------------------------------------------------------------
-- 5) Client rating (−3 … +3), once, after release
-- ---------------------------------------------------------------------
create or replace function public.sp_rating_submit(p_job uuid, p_score int, p_feedback text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; fb text; days int := greatest(1, public.sp_setting_int('rating_window_days', 7));
begin
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if auth.uid() is distinct from j.client_id then raise exception 'Only the client of this project can rate it.'; end if;
  if j.status not in ('approved', 'closed') then raise exception 'You can rate after releasing the payment.'; end if;
  if p_score is null or p_score < -3 or p_score > 3 then raise exception 'Choose a rating from −3 to +3.'; end if;
  if exists (select 1 from public.sp_project_ratings where job_id = p_job) then raise exception 'You have already rated this project.'; end if;
  if coalesce(j.released_at, now()) < now() - make_interval(days => days) then raise exception 'The time to rate this project has ended.'; end if;
  fb := public.sp_clean_text(p_feedback, 1000);
  insert into public.sp_project_ratings (job_id, editor_id, client_id, score, feedback) values (p_job, j.assigned_editor, j.client_id, p_score, fb);
  -- keep the old 1–5 stars in step for existing screens (−3→1, 0→3, +3→5)
  if not exists (select 1 from public.sp_ratings where job_id = p_job) then
    insert into public.sp_ratings (job_id, editor_id, client_id, stars, review)
    values (p_job, j.assigned_editor, j.client_id, greatest(1, least(5, round((p_score + 3) * 4.0 / 6 + 1)::int)), fb);
  end if;
  update public.sp_jobs set status = 'closed' where id = p_job and status = 'approved';
  perform public.sp_work_event(p_job, auth.uid(), 'rated', 'Client rated the editor ' || case when p_score > 0 then '+' else '' end || p_score, fb);
  perform public.sp_bonus_compute(p_job, true);
  return jsonb_build_object('score', p_score);
end $$;
revoke all on function public.sp_rating_submit(uuid, int, text) from public, anon;
grant execute on function public.sp_rating_submit(uuid, int, text) to authenticated;

-- not rated in time → settle without the rating condition
create or replace function public.sp_bonus_tick()
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; days int := greatest(1, public.sp_setting_int('rating_window_days', 7));
begin
  for r in select s.job_id from public.sp_settlements s join public.sp_jobs j on j.id = s.job_id
           where s.status = 'provisional' and coalesce(j.released_at, s.computed_at) < now() - make_interval(days => days) loop
    perform public.sp_bonus_compute(r.job_id, true);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.sp_bonus_tick() from public, anon;
grant execute on function public.sp_bonus_tick() to authenticated;

-- ---------------------------------------------------------------------
-- 6) What the editor sees (never the Sphere side of the split)
-- ---------------------------------------------------------------------
create or replace function public.sp_settlement_mine(p_job uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s record; x numeric;
begin
  select * into s from public.sp_settlements where job_id = p_job;
  if s.job_id is null then return null; end if;
  if s.editor_id is distinct from auth.uid() and not public.sp_core_has_role('ADMIN') then return null; end if;
  select coalesce(sum(sp.editor_share), 0) into x from public.sp_extra_payments e join public.sp_extra_splits sp on sp.extra_id = e.id
   where e.job_id = p_job and e.status = 'paid';
  return jsonb_build_object('status', s.status, 'base', s.editor_base, 'extras', x, 'bonus_max', s.bonus_pool, 'part', s.part_value,
    'early', s.c_early, 'rating', s.c_rating, 'revisions', s.c_revisions, 'quality', s.c_quality, 'met', s.conditions_met,
    'late_hours', s.late_hours, 'late_deduction', s.late_deduction, 'bonus', s.bonus_awarded,
    'total', s.editor_base + x + s.bonus_awarded - s.late_deduction, 'details', s.details - 'platform_fee_percent');
end $$;

create or replace function public.sp_editor_earnings_summary()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('projects', count(*), 'base', coalesce(sum(editor_base), 0), 'bonus', coalesce(sum(bonus_awarded), 0),
                            'deductions', coalesce(sum(late_deduction), 0), 'conditions_met', coalesce(sum(conditions_met), 0))
  from public.sp_settlements where editor_id = auth.uid();
$$;
revoke all on function public.sp_settlement_mine(uuid), public.sp_editor_earnings_summary() from public, anon;
grant execute on function public.sp_settlement_mine(uuid), public.sp_editor_earnings_summary() to authenticated;

insert into public.sp_schema_versions (version, name)
values ('013', 'Ratings −3…+3 + performance bonus + late deduction (auditable settlements)')
on conflict (version) do update set applied_at = now();

commit;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin perform cron.unschedule('sphere-bonus'); exception when others then null; end;
    perform cron.schedule('sphere-bonus', '17 * * * *', 'select public.sp_bonus_tick()');
  end if;
exception when others then
  raise notice 'Could not schedule the bonus check: % — the app checks on open.', sqlerrm;
end $$;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/014_admin_panel.sql =====
-- =====================================================================
-- SPHERE — PART 14: ADMIN PANEL (backend)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 001–013 first. Adds an audit log, admin-only functions and two job columns.
--
--   sp_admin_audit     who did what, to which project / user, when, old → new, reason.
--                      Filled AUTOMATICALLY by triggers on the tables admins change
--                      (verification, suspensions, disputes, refunds, held messages,
--                      extra payments, payouts, project status / flags, settings, reports),
--                      so every existing admin button is logged too.
--   sp_admin_*         read functions for the panel — every one checks ADMIN on the server.
--   sp_admin_*_action  changes — ADMIN + Admin PIN + reason, then audited.
--   sp_jobs.admin_flag none | suspicious | cleared  (+ admin_note)
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Audit log
-- ---------------------------------------------------------------------
create table if not exists public.sp_admin_audit (
  id           bigserial primary key,
  at           timestamptz not null default now(),
  actor_id     uuid,                    -- the admin (null = system / payment function)
  action       text not null,
  target_type  text not null,           -- user | project | dispute | refund | message | payment | payout | setting | report
  target_id    text,
  job_id       uuid,
  user_id      uuid,
  old_status   text,
  new_status   text,
  reason       text,
  details      jsonb not null default '{}'::jsonb
);
create index if not exists sp_admin_audit_at_idx on public.sp_admin_audit (at desc);
create index if not exists sp_admin_audit_job_idx on public.sp_admin_audit (job_id, at desc);
create index if not exists sp_admin_audit_user_idx on public.sp_admin_audit (user_id, at desc);
alter table public.sp_admin_audit enable row level security;
drop policy if exists sp_admin_audit_read on public.sp_admin_audit;
create policy sp_admin_audit_read on public.sp_admin_audit for select to authenticated using (public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_admin_audit from anon, authenticated;
grant select on public.sp_admin_audit to authenticated;

alter table public.sp_jobs add column if not exists admin_flag text not null default 'none';
alter table public.sp_jobs add column if not exists admin_note text;

-- admin review cases opened by hand
alter table public.sp_disputes drop constraint if exists sp_disputes_chk;
alter table public.sp_disputes add  constraint sp_disputes_chk check (kind in ('dispute', 'no_response', 'admin_review')
  and status in ('open', 'resolved_release', 'resolved_refund', 'resolved_redo', 'withdrawn')
  and (details is null or char_length(details) <= 2000));

-- who is acting right now: an admin, the system (Edge Functions / SQL Editor), or a normal user
create or replace function public.sp_audit_actor()
returns text language sql stable security definer set search_path = public as $$
  select case when auth.uid() is not null and public.sp_core_has_role('ADMIN') then 'admin'
              when auth.uid() is null then 'system' else 'user' end;
$$;

create or replace function public.sp_audit_write(p_action text, p_type text, p_target text, p_job uuid, p_user uuid,
                                                 p_old text, p_new text, p_reason text, p_details jsonb)
returns void language sql security definer set search_path = public as $$
  insert into public.sp_admin_audit (actor_id, action, target_type, target_id, job_id, user_id, old_status, new_status, reason, details)
  values (auth.uid(), p_action, p_type, p_target, p_job, p_user, p_old, p_new,
          left(coalesce(nullif(p_reason, ''), nullif(current_setting('sphere.audit_reason', true), '')), 1000), coalesce(p_details, '{}'::jsonb));
$$;
revoke all on function public.sp_audit_actor(), public.sp_audit_write(text, text, text, uuid, uuid, text, text, text, jsonb) from public, anon, authenticated;

-- one trigger function for every table admins change; logs only admin / system changes
create or replace function public.sp_audit_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text := public.sp_audit_actor(); o jsonb := case when TG_OP = 'UPDATE' then to_jsonb(OLD) else '{}'::jsonb end; n jsonb := to_jsonb(NEW);
begin
  if who = 'user' then return null; end if;
  if TG_TABLE_NAME = 'profiles' then
    if (o->>'is_verified') is distinct from (n->>'is_verified') or (o->>'verification_status') is distinct from (n->>'verification_status') then
      perform public.sp_audit_write('verification', 'user', n->>'id', null, (n->>'id')::uuid,
        coalesce(o->>'verification_status', o->>'is_verified'), coalesce(n->>'verification_status', n->>'is_verified'), n->>'verification_note', '{}');
    end if;
    if (o->>'verification_fee_status') is distinct from (n->>'verification_fee_status') then
      perform public.sp_audit_write('verification_fee', 'user', n->>'id', null, (n->>'id')::uuid, o->>'verification_fee_status', n->>'verification_fee_status', null, '{}');
    end if;
    if (o->>'role') is distinct from (n->>'role') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('role', 'user', n->>'id', null, (n->>'id')::uuid, o->>'role', n->>'role', null, '{}');
    end if;
  elsif TG_TABLE_NAME = 'sp_mod_flags' then
    if (o->>'is_suspended') is distinct from (n->>'is_suspended') then
      perform public.sp_audit_write(case when (n->>'is_suspended')::boolean then 'suspend' else 'reactivate' end, 'user', n->>'user_id', null, (n->>'user_id')::uuid,
        case when coalesce((o->>'is_suspended')::boolean, false) then 'suspended' else 'active' end, case when (n->>'is_suspended')::boolean then 'suspended' else 'active' end, null, '{}');
    end if;
    if (o->>'strike_count') is distinct from (n->>'strike_count') and (n->>'strike_count')::int = 0 and who = 'admin' then
      perform public.sp_audit_write('clear_strikes', 'user', n->>'user_id', null, (n->>'user_id')::uuid, o->>'strike_count', '0', null, '{}');
    end if;
    if (o->>'warned_at') is distinct from (n->>'warned_at') and n->>'warned_at' is not null then
      perform public.sp_audit_write('warn', 'user', n->>'user_id', null, (n->>'user_id')::uuid, null, 'warned', null, '{}');
    end if;
  elsif TG_TABLE_NAME = 'sp_disputes' then
    if TG_OP = 'INSERT' or (o->>'status') is distinct from (n->>'status') or (o->>'decision_note') is distinct from (n->>'decision_note') then
      perform public.sp_audit_write(case when TG_OP = 'INSERT' then 'case_opened' else 'case_decision' end, 'dispute', n->>'id', (n->>'job_id')::uuid, null,
        o->>'status', n->>'status', coalesce(n->>'decision_note', n->>'details'), jsonb_build_object('kind', n->>'kind'));
    end if;
  elsif TG_TABLE_NAME = 'sp_refunds' then
    if TG_OP = 'INSERT' or (o->>'status') is distinct from (n->>'status') then
      perform public.sp_audit_write('refund', 'refund', n->>'id', (n->>'job_id')::uuid, null, o->>'status', n->>'status', coalesce(n->>'error', n->>'reason'), jsonb_build_object('amount', n->>'amount'));
    end if;
  elsif TG_TABLE_NAME = 'sp_msg_holds' then
    if (o->>'status') is distinct from (n->>'status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('message_review', 'message', n->>'message_id', (n->>'job_id')::uuid, (n->>'sender_id')::uuid,
        o->>'status', n->>'status', null, jsonb_build_object('ai_verdict', n->>'ai_verdict', 'by_ai', n->>'reviewed_by' is null));
    end if;
  elsif TG_TABLE_NAME = 'sp_extra_payments' then
    if (o->>'status') is distinct from (n->>'status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('extra_payment', 'payment', n->>'id', (n->>'job_id')::uuid, (n->>'client_id')::uuid,
        o->>'status', n->>'status', null, jsonb_build_object('amount', n->>'amount', 'method', n->>'method', 'kind', n->>'kind'));
    end if;
  elsif TG_TABLE_NAME = 'sp_payout_items' then
    if (o->>'status') is distinct from (n->>'status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('payout', 'payout', n->>'id', (n->>'job_id')::uuid, (n->>'editor_id')::uuid,
        o->>'status', n->>'status', n->>'note', jsonb_build_object('amount', n->>'amount', 'kind', n->>'kind'));
    end if;
  elsif TG_TABLE_NAME = 'sp_jobs' then
    if (o->>'status') is distinct from (n->>'status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('project_status', 'project', n->>'id', (n->>'id')::uuid, null, o->>'status', n->>'status', null,
        jsonb_build_object('payout_status', n->>'payout_status'));
    end if;
    if (o->>'admin_flag') is distinct from (n->>'admin_flag') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('project_flag', 'project', n->>'id', (n->>'id')::uuid, null, o->>'admin_flag', n->>'admin_flag', n->>'admin_note', '{}');
    end if;
    if (o->>'payout_status') is distinct from (n->>'payout_status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('project_payout', 'project', n->>'id', (n->>'id')::uuid, (n->>'assigned_editor')::uuid, o->>'payout_status', n->>'payout_status', null, '{}');
    end if;
  elsif TG_TABLE_NAME = 'sp_settings' then
    if (o->>'value') is distinct from (n->>'value') then
      perform public.sp_audit_write('setting', 'setting', n->>'key', null, null, o->>'value', n->>'value', null, '{}');
    end if;
  elsif TG_TABLE_NAME = 'sp_reports' then
    if (o->>'status') is distinct from (n->>'status') and TG_OP = 'UPDATE' then
      perform public.sp_audit_write('report', 'report', n->>'id', (n->>'job_id')::uuid, (n->>'reporter_id')::uuid, o->>'status', n->>'status', n->>'admin_note', '{}');
    end if;
  end if;
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['profiles', 'sp_mod_flags', 'sp_disputes', 'sp_refunds', 'sp_msg_holds', 'sp_extra_payments', 'sp_payout_items', 'sp_jobs', 'sp_settings', 'sp_reports'] loop
    execute format('drop trigger if exists zz_sp_audit on public.%I', t);
    execute format('create trigger zz_sp_audit after insert or update on public.%I for each row execute function public.sp_audit_trigger()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 2) Guards
-- ---------------------------------------------------------------------
create or replace function public.sp_admin_only()
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
end $$;

create or replace function public.sp_admin_with_pin(p_pin text, p_reason text, p_need_reason boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  perform public.sp_admin_check_pin(p_pin := p_pin);
  if p_need_reason and char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'Write a reason (at least 5 letters).'; end if;
  perform set_config('sphere.audit_reason', left(btrim(coalesce(p_reason, '')), 1000), true);
end $$;
revoke all on function public.sp_admin_only(), public.sp_admin_with_pin(text, text, boolean) from public, anon, authenticated;

-- project health: dispute 🔴 / suspicious ⚠️ / normal ✅ (+ why)
create or replace function public.sp_admin_health(p_job uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare j record; reasons text[] := '{}'; lim int := public.sp_setting_int('strike_limit', 3); kind text := 'normal';
begin
  select * into j from public.sp_jobs where id = p_job;
  if exists (select 1 from public.sp_disputes where job_id = p_job and status = 'open') or j.review_state in ('disputed', 'team_review')
     or exists (select 1 from public.sp_refunds where job_id = p_job and status in ('approved', 'processing', 'failed')) then
    kind := 'dispute'; reasons := array_append(reasons, 'Open case / refund'::text);
  end if;
  if j.admin_flag = 'suspicious' then reasons := array_append(reasons, 'Flagged by an admin'::text); end if;
  if exists (select 1 from public.sp_msg_holds where job_id = p_job and status in ('pending', 'removed')) then reasons := array_append(reasons, 'Held / removed chat messages'::text); end if;
  if exists (select 1 from public.sp_messages where job_id = p_job and "text" like '%📵%') then reasons := array_append(reasons, 'Contact details hidden in chat'::text); end if;
  if exists (select 1 from public.sp_mod_flags f where f.user_id in (j.client_id, j.assigned_editor) and (f.is_suspended or f.strike_count >= lim)) then
    reasons := array_append(reasons, 'A person in this project has strikes / is suspended'::text);
  end if;
  if exists (select 1 from public.sp_reports r where r.job_id = p_job and r.status = 'open') then reasons := array_append(reasons, 'Open report'::text); end if;
  if kind <> 'dispute' and cardinality(reasons) > 0 and coalesce(j.admin_flag, 'none') <> 'cleared' then kind := 'suspicious'; end if;
  if kind <> 'dispute' and j.admin_flag = 'suspicious' then kind := 'suspicious'; end if;
  return jsonb_build_object('kind', kind, 'reasons', reasons);
end $$;
revoke all on function public.sp_admin_health(uuid) from public, anon, authenticated;

-- fix from Part 12: refund eligibility reasons (text array append)
create or replace function public.sp_refund_eligibility(p_job uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare j record; p record; reasons text[] := '{}';
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  select * into j from public.sp_jobs where id = p_job;
  select * into p from public.sp_payments where job_id = p_job;
  if p.status is distinct from 'paid' then reasons := array_append(reasons, 'Payment is not in "paid" state'::text); end if;
  if j.status in ('approved', 'closed') then reasons := array_append(reasons, 'Payment was already released to the editor'::text); end if;
  if j.status = 'refunded' then reasons := array_append(reasons, 'Already refunded'::text); end if;
  return jsonb_build_object('eligible', cardinality(reasons) = 0, 'reasons', reasons, 'amount', p.amount);
end $$;

-- ---------------------------------------------------------------------
-- 3) Overview
-- ---------------------------------------------------------------------
create or replace function public.sp_admin_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare pct numeric; vfee numeric := public.sp_setting_int('verify_fee', 29); proj numeric; extras numeric; vcount int; r jsonb;
begin
  perform public.sp_admin_only();
  pct := coalesce((select nullif(regexp_replace(value::text, '[^0-9.]', '', 'g'), '')::numeric from public.sp_settings where key = 'platform_fee_percent'), 5);
  select coalesce(sum(coalesce(s.sphere_total, ps.platform_fee, round(coalesce(j.locked_amount, 0) * pct / 100, 2))), 0) into proj
    from public.sp_jobs j left join public.sp_settlements s on s.job_id = j.id left join public.sp_payment_splits ps on ps.job_id = j.id
   where j.status in ('approved', 'closed');
  select coalesce(sum(x.sphere_share), 0) into extras from public.sp_extra_splits x join public.sp_extra_payments e on e.id = x.extra_id where e.status = 'paid';
  select count(*) into vcount from public.profiles where verification_fee_status = 'confirmed';
  r := jsonb_build_object(
    'users',            (select count(*) from public.profiles),
    'clients',          (select count(*) from public.profiles where upper(btrim(role)) = 'CLIENT'),
    'editors',          (select count(*) from public.profiles where upper(btrim(role)) = 'EDITOR'),
    'verified_editors', (select count(*) from public.profiles where upper(btrim(role)) = 'EDITOR' and is_verified),
    'admins',           (select count(*) from public.profiles where upper(btrim(role)) = 'ADMIN'),
    'suspended',        (select count(*) from public.sp_mod_flags where is_suspended),
    'open_jobs',        (select count(*) from public.sp_jobs where status = 'open'),
    'active_projects',  (select count(*) from public.sp_jobs where status in ('negotiating', 'payment-pending', 'in-progress', 'delivered')),
    'completed',        (select count(*) from public.sp_jobs where status in ('approved', 'closed')),
    'refunded_projects',(select count(*) from public.sp_jobs where status = 'refunded'),
    'pending_payments', (select count(*) from public.sp_jobs where status = 'payment-pending'),
    'pending_refunds',  (select count(*) from public.sp_refunds where status in ('approved', 'processing', 'failed')),
    'paid_volume',      (select coalesce(sum(amount), 0) from public.sp_payments where status = 'paid'),
    'revenue',          jsonb_build_object('projects', proj, 'extras', extras, 'verification', vcount * vfee, 'total', proj + extras + vcount * vfee),
    'pending', jsonb_build_object(
       'disputes',      (select count(*) from public.sp_disputes where status = 'open'),
       'held_messages', (select count(*) from public.sp_msg_holds where status = 'pending'),
       'verifications', (select count(*) from public.profiles where upper(btrim(role)) = 'EDITOR' and not coalesce(is_verified, false)
                           and (verification_status = 'pending' or verification_fee_status = 'submitted')),
       'upi_extras',    (select count(*) from public.sp_extra_payments where status = 'pending' and utr is not null),
       'payouts',       (select count(*) from public.sp_payout_items where status = 'pending')
                      + (select count(*) from public.sp_jobs where status in ('approved', 'closed') and payout_status in ('manual', 'failed')),
       'refunds',       (select count(*) from public.sp_refunds where status in ('approved', 'failed')),
       'reports',       (select count(*) from public.sp_reports where status = 'open'),
       'suspicious_users', (select count(*) from public.sp_mod_flags where strike_count >= public.sp_setting_int('strike_limit', 3) and not is_suspended))
  );
  return r;
end $$;

-- ---------------------------------------------------------------------
-- 4) Projects
-- ---------------------------------------------------------------------
create or replace function public.sp_admin_projects(p_filter text, p_search text, p_limit int, p_offset int)
returns table (id uuid, title text, category text, status text, review_state text, client_name text, editor_name text,
               amount numeric, payment_status text, created_at timestamptz, health text, reasons text[])
language plpgsql stable security definer set search_path = public as $$
declare q text := '%' || lower(btrim(coalesce(p_search, ''))) || '%';
begin
  perform public.sp_admin_only();
  return query
  select x.id, x.title, x.category, x.status, x.review_state, x.client_name, x.editor_name, x.amount, x.payment_status, x.created_at,
         x.h->>'kind', array(select jsonb_array_elements_text(x.h->'reasons'))
  from (
    select j.id, coalesce(nullif(j.title, ''), j.category) as title, j.category, j.status, j.review_state,
           c.full_name as client_name, e.full_name as editor_name, coalesce(j.locked_amount, j.budget) as amount,
           p.status as payment_status, j.created_at, public.sp_admin_health(j.id) as h
    from public.sp_jobs j
    left join public.profiles c on c.id = j.client_id
    left join public.profiles e on e.id = j.assigned_editor
    left join public.sp_payments p on p.job_id = j.id
    where p_search is null or btrim(p_search) = ''
       or lower(coalesce(j.title, '') || ' ' || coalesce(j.category, '') || ' ' || coalesce(j.description, '') || ' ' ||
                coalesce(c.full_name, '') || ' ' || coalesce(e.full_name, '') || ' ' || replace(j.id::text, '-', '')) like q
  ) x
  where coalesce(p_filter, 'all') = 'all' or x.h->>'kind' = p_filter
  order by x.created_at desc
  limit least(greatest(coalesce(p_limit, 30), 1), 100) offset greatest(coalesce(p_offset, 0), 0);
end $$;

create or replace function public.sp_admin_project_detail(p_job uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare j record;
begin
  perform public.sp_admin_only();
  select * into j from public.sp_jobs where id = p_job;
  if j.id is null then raise exception 'Project not found.'; end if;
  return jsonb_build_object(
    'case', public.sp_case_snapshot(p_job),
    'health', public.sp_admin_health(p_job),
    'job', jsonb_build_object('id', j.id, 'status', j.status, 'review_state', j.review_state, 'admin_flag', j.admin_flag, 'admin_note', j.admin_note,
             'payout_status', j.payout_status, 'decision_due_at', j.decision_due_at, 'released_at', j.released_at, 'deadline', j.deadline),
    'people', (select jsonb_object_agg(p.id, jsonb_build_object('name', p.full_name, 'role', p.role, 'verified', p.is_verified))
                 from public.profiles p where p.id in (j.client_id, j.assigned_editor)),
    'final', (select to_jsonb(f) from public.sp_final_files f where f.job_id = p_job),
    'rating', (select to_jsonb(r) from public.sp_project_ratings r where r.job_id = p_job),
    'settlement', (select to_jsonb(s) from public.sp_settlements s where s.job_id = p_job),
    'split', (select to_jsonb(s) from public.sp_payment_splits s where s.job_id = p_job),
    'deliveries', coalesce((select jsonb_agg(to_jsonb(d) order by d.delivered_at) from public.sp_delivery_checks d where d.job_id = p_job), '[]'::jsonb),
    'extensions', coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at) from public.sp_project_extensions x where x.job_id = p_job), '[]'::jsonb),
    'disputes', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'kind', d.kind, 'category', d.category, 'details', d.details, 'status', d.status,
                  'decision_note', d.decision_note, 'created_at', d.created_at, 'decided_at', d.decided_at, 'ai_summary', d.ai_summary) order by d.created_at)
                  from public.sp_disputes d where d.job_id = p_job), '[]'::jsonb),
    'refunds', coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at) from public.sp_refunds r where r.job_id = p_job), '[]'::jsonb),
    'payouts', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from public.sp_payout_items p where p.job_id = p_job), '[]'::jsonb),
    'holds', coalesce((select jsonb_agg(jsonb_build_object('status', h.status, 'reason', h.reason, 'ai_verdict', h.ai_verdict, 'created_at', h.created_at) order by h.created_at)
                  from public.sp_msg_holds h where h.job_id = p_job), '[]'::jsonb),
    'audit', coalesce((select jsonb_agg(jsonb_build_object('at', a.at, 'action', a.action, 'old', a.old_status, 'new', a.new_status, 'reason', a.reason,
                  'by', coalesce((select full_name from public.profiles where id = a.actor_id), 'System')) order by a.at desc)
                  from (select * from public.sp_admin_audit where job_id = p_job order by at desc limit 50) a), '[]'::jsonb)
  );
end $$;

create or replace function public.sp_admin_project_action(p_job uuid, p_action text, p_reason text, p_hours int, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j record; did uuid; newdue timestamptz;
begin
  perform public.sp_admin_with_pin(p_pin, p_reason, true);
  select * into j from public.sp_jobs where id = p_job for update;
  if j.id is null then raise exception 'Project not found.'; end if;
  if p_action = 'flag' then
    update public.sp_jobs set admin_flag = 'suspicious', admin_note = left(btrim(p_reason), 500) where id = p_job;
  elsif p_action = 'clear' then
    update public.sp_jobs set admin_flag = 'cleared', admin_note = left(btrim(p_reason), 500) where id = p_job;
  elsif p_action = 'open_review' then
    if exists (select 1 from public.sp_disputes where job_id = p_job and status = 'open') then raise exception 'A case is already open for this project.'; end if;
    if j.status not in ('in-progress', 'delivered') then raise exception 'Only a paid project in progress or delivered can get a review case.'; end if;
    insert into public.sp_disputes (job_id, kind, opened_by, category, details, snapshot)
    values (p_job, 'admin_review', auth.uid(), 'other', left(btrim(p_reason), 2000), public.sp_case_snapshot(p_job)) returning id into did;
    update public.sp_jobs set review_state = 'team_review' where id = p_job and status = 'delivered';
    perform public.sp_work_event(p_job, auth.uid(), 'team_review', 'Sphere team opened a review', left(btrim(p_reason), 200));
    return jsonb_build_object('dispute_id', did);
  elsif p_action = 'add_time' then
    if coalesce(p_hours, 0) < 1 or p_hours > 168 then raise exception 'Choose 1–168 hours.'; end if;
    if not exists (select 1 from public.sp_project_work where job_id = p_job and phase = 'active') then raise exception 'The editor is not working on this project right now.'; end if;
    newdue := public.sp_work_apply_extension(p_job, p_hours);
    perform public.sp_audit_write('add_time', 'project', p_job::text, p_job, j.assigned_editor, null, public.sp_ist(newdue), p_reason, jsonb_build_object('hours', p_hours));
    perform public.sp_work_event(p_job, auth.uid(), 'extension_given', 'Sphere team gave ' || p_hours || ' more hours', 'New deadline: ' || public.sp_ist(newdue));
    perform public.sp_work_notify(j.assigned_editor, 'More time from Sphere ⏳', 'New deadline for "' || public.sp_work_label(p_job) || '": ' || public.sp_ist(newdue) || '.');
    return jsonb_build_object('due_at', newdue);
  elsif p_action = 'close_unpaid' then
    if j.status not in ('open', 'negotiating', 'payment-pending') then raise exception 'Only a project that is not paid yet can be closed.'; end if;
    if exists (select 1 from public.sp_payments where job_id = p_job and status = 'paid') then raise exception 'This project has a payment.'; end if;
    update public.sp_jobs set status = 'closed', admin_note = left(btrim(p_reason), 500) where id = p_job;
    perform public.sp_work_notify(j.client_id, 'Job closed by Sphere', '"' || public.sp_work_label(p_job) || '" was closed by the Sphere team: ' || left(btrim(p_reason), 160));
  else
    raise exception 'Unknown action.';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 5) Users
-- ---------------------------------------------------------------------
create or replace function public.sp_admin_users(p_search text, p_role text, p_limit int)
returns table (id uuid, name text, email text, phone text, role text, verified boolean, verification_status text,
               suspended boolean, strikes int, projects bigint, rating_avg numeric, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare q text := '%' || lower(btrim(coalesce(p_search, ''))) || '%';
begin
  perform public.sp_admin_only();
  return query
  select p.id, p.full_name, p.email, p.phone, upper(btrim(p.role)), coalesce(p.is_verified, false), p.verification_status,
         coalesce(f.is_suspended, false), coalesce(f.strike_count, 0),
         (select count(*) from public.sp_jobs j where j.client_id = p.id or j.assigned_editor = p.id),
         (select round(avg(r.score), 1) from public.sp_project_ratings r where r.editor_id = p.id),
         (to_jsonb(p)->>'created_at')::timestamptz
  from public.profiles p left join public.sp_mod_flags f on f.user_id = p.id
  where (coalesce(p_role, 'all') = 'all' or upper(btrim(p.role)) = upper(p_role))
    and (btrim(coalesce(p_search, '')) = '' or lower(coalesce(p.full_name, '') || ' ' || coalesce(p.email, '') || ' ' || coalesce(p.phone, '')) like q)
  order by coalesce(f.is_suspended, false) desc, coalesce(f.strike_count, 0) desc, p.full_name
  limit least(greatest(coalesce(p_limit, 50), 1), 200);
end $$;

create or replace function public.sp_admin_user_detail(p_user uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  perform public.sp_admin_only();
  select * into p from public.profiles where id = p_user;
  if p.id is null then raise exception 'User not found.'; end if;
  return jsonb_build_object(
    'profile', jsonb_build_object('id', p.id, 'name', p.full_name, 'email', p.email, 'phone', p.phone, 'role', upper(btrim(p.role)),
                 'verified', p.is_verified, 'verification_status', p.verification_status, 'verification_note', p.verification_note,
                 'verification_code', p.verification_code, 'categories', p.categories, 'availability', p.availability, 'created_at', to_jsonb(p)->>'created_at'),
    'flags', (select to_jsonb(f) from public.sp_mod_flags f where f.user_id = p_user),
    'strikes', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'at', s.created_at, 'source', s.source, 'kind', s.kind, 'cleared', s.cleared,
                 'text', (select (public.sp_mod_mask(s.original_text)).masked)) order by s.created_at desc)
                 from (select * from public.sp_mod_strikes where user_id = p_user order by created_at desc limit 20) s), '[]'::jsonb),
    'projects', coalesce((select jsonb_agg(jsonb_build_object('id', j.id, 'title', coalesce(nullif(j.title, ''), j.category), 'status', j.status,
                 'as', case when j.client_id = p_user then 'client' else 'editor' end, 'amount', coalesce(j.locked_amount, j.budget), 'created_at', j.created_at) order by j.created_at desc)
                 from (select * from public.sp_jobs where client_id = p_user or assigned_editor = p_user order by created_at desc limit 50) j), '[]'::jsonb),
    'ratings_received', coalesce((select jsonb_agg(jsonb_build_object('score', r.score, 'feedback', r.feedback, 'at', r.created_at) order by r.created_at desc)
                 from public.sp_project_ratings r where r.editor_id = p_user), '[]'::jsonb),
    'ratings_given', coalesce((select jsonb_agg(jsonb_build_object('score', r.score, 'at', r.created_at) order by r.created_at desc)
                 from public.sp_project_ratings r where r.client_id = p_user), '[]'::jsonb),
    'earnings', (select jsonb_build_object('projects', count(*), 'base', coalesce(sum(editor_base), 0), 'bonus', coalesce(sum(bonus_awarded), 0),
                 'deductions', coalesce(sum(late_deduction), 0)) from public.sp_settlements where editor_id = p_user),
    'spent', (select coalesce(sum(amount), 0) from public.sp_payments where client_id = p_user and status = 'paid'),
    'audit', coalesce((select jsonb_agg(jsonb_build_object('at', a.at, 'action', a.action, 'old', a.old_status, 'new', a.new_status, 'reason', a.reason,
                 'by', coalesce((select full_name from public.profiles where id = a.actor_id), 'System')) order by a.at desc)
                 from (select * from public.sp_admin_audit where user_id = p_user order by at desc limit 30) a), '[]'::jsonb)
  );
end $$;

create or replace function public.sp_admin_user_action(p_user uuid, p_action text, p_reason text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.sp_admin_with_pin(p_pin, p_reason, p_action in ('suspend', 'reactivate', 'warn'));
  if p_user = auth.uid() then raise exception 'You cannot change your own account here.'; end if;
  insert into public.sp_mod_flags (user_id) values (p_user) on conflict (user_id) do nothing;
  if p_action = 'suspend' then
    update public.sp_mod_flags set is_suspended = true, updated_at = now() where user_id = p_user;
    insert into public.sp_notifications (user_id, title, body) values (p_user, 'Account suspended ⛔', 'Reason: ' || left(btrim(p_reason), 200) || '. Contact Sphere support to talk about it.');
  elsif p_action = 'reactivate' then
    update public.sp_mod_flags set is_suspended = false, updated_at = now() where user_id = p_user;
    insert into public.sp_notifications (user_id, title, body) values (p_user, 'Account active again ✅', 'Your Sphere account is active again.');
  elsif p_action = 'warn' then
    update public.sp_mod_flags set warned_at = now(), updated_at = now() where user_id = p_user;
    insert into public.sp_notifications (user_id, title, body) values (p_user, 'Warning from Sphere ⚠️', left(btrim(p_reason), 300));
  elsif p_action = 'clear_strikes' then
    update public.sp_mod_flags set strike_count = 0, updated_at = now() where user_id = p_user;
    update public.sp_mod_strikes set cleared = true where user_id = p_user and not cleared;
  else
    raise exception 'Unknown action.';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 6) Verification, moderation, payments, audit (read)
-- ---------------------------------------------------------------------
create or replace function public.sp_admin_verifications()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'phone', p.phone, 'email', p.email,
           'categories', p.categories, 'languages', p.languages, 'skills', p.skills, 'experience', p.experience_years, 'price', p.price_range,
           'sample', p.sample_video_url, 'portfolio', p.portfolio_url, 'bio', p.bio,
           'status', coalesce(p.verification_status, 'pending'), 'note', p.verification_note,
           'fee_status', coalesce(p.verification_fee_status, 'unpaid'), 'fee_ref', p.verification_fee_ref, 'fee_at', p.verification_fee_at,
           'works', (select count(*) from public.sp_jobs j where j.assigned_editor = p.id and j.status in ('in-progress', 'delivered', 'approved', 'closed')))
         order by (p.verification_fee_status = 'submitted') desc, p.verification_fee_at nulls last)
         from public.profiles p
         where upper(btrim(p.role)) = 'EDITOR' and not coalesce(p.is_verified, false)
           and coalesce(p.verification_status, 'pending') in ('pending', 'rejected')), '[]'::jsonb);
end $$;

create or replace function public.sp_admin_moderation()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return jsonb_build_object(
    'hidden', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'user_id', s.user_id, 'name', p.full_name, 'source', s.source, 'kind', s.kind, 'at', s.created_at,
                  'text', (select (public.sp_mod_mask(s.original_text)).masked)) order by s.created_at desc)
                  from (select * from public.sp_mod_strikes order by created_at desc limit 40) s left join public.profiles p on p.id = s.user_id), '[]'::jsonb),
    'reviewed', coalesce((select jsonb_agg(jsonb_build_object('status', h.status, 'at', h.reviewed_at, 'by_ai', h.reviewed_by is null, 'ai_verdict', h.ai_verdict,
                  'name', p.full_name, 'text', left(h.original_text, 160)) order by h.reviewed_at desc)
                  from (select * from public.sp_msg_holds where status <> 'pending' order by reviewed_at desc nulls last limit 30) h left join public.profiles p on p.id = h.sender_id), '[]'::jsonb),
    'flagged_users', coalesce((select jsonb_agg(jsonb_build_object('id', f.user_id, 'name', p.full_name, 'role', p.role, 'strikes', f.strike_count, 'suspended', f.is_suspended,
                  'warned_at', f.warned_at) order by f.is_suspended desc, f.strike_count desc)
                  from public.sp_mod_flags f join public.profiles p on p.id = f.user_id where f.strike_count > 0 or f.is_suspended), '[]'::jsonb));
end $$;

-- show the original of one hidden message (logged)
create or replace function public.sp_admin_reveal(p_strike bigint, p_reason text, p_pin text)
returns text language plpgsql security definer set search_path = public as $$
declare s record;
begin
  perform public.sp_admin_with_pin(p_pin, p_reason, true);
  select * into s from public.sp_mod_strikes where id = p_strike;
  if s.id is null then raise exception 'Not found.'; end if;
  perform public.sp_audit_write('reveal_hidden_text', 'message', p_strike::text, null, s.user_id, null, null, p_reason, '{}');
  return s.original_text;
end $$;

create or replace function public.sp_admin_payments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return jsonb_build_object(
    'by_status', coalesce((select jsonb_object_agg(status, n) from (select status, count(*) n from public.sp_payments group by 1) x), '{}'::jsonb),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('job_id', p.job_id, 'title', coalesce(nullif(j.title, ''), j.category), 'amount', p.amount, 'status', p.status,
                  'paid_at', p.paid_at, 'job_status', j.status, 'payout_status', j.payout_status) order by p.updated_at desc)
                  from (select * from public.sp_payments order by updated_at desc limit 40) p left join public.sp_jobs j on j.id = p.job_id), '[]'::jsonb),
    'manual_payouts', coalesce((select jsonb_agg(jsonb_build_object('job_id', j.id, 'title', coalesce(nullif(j.title, ''), j.category), 'editor', e.full_name,
                  'amount', coalesce(j.editor_amount, s.editor_payout), 'payout_status', j.payout_status) order by j.created_at)
                  from public.sp_jobs j left join public.profiles e on e.id = j.assigned_editor left join public.sp_payment_splits s on s.job_id = j.id
                  where j.status in ('approved', 'closed') and j.payout_status in ('manual', 'failed')), '[]'::jsonb),
    'payout_items', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'job_id', i.job_id, 'kind', i.kind, 'amount', i.amount, 'status', i.status, 'note', i.note,
                  'editor', e.full_name, 'created_at', i.created_at) order by i.created_at desc)
                  from (select * from public.sp_payout_items order by created_at desc limit 50) i left join public.profiles e on e.id = i.editor_id), '[]'::jsonb),
    'refunds', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'job_id', r.job_id, 'title', coalesce(nullif(j.title, ''), j.category), 'amount', r.amount,
                  'status', r.status, 'reason', r.reason, 'error', r.error, 'created_at', r.created_at) order by r.created_at desc)
                  from public.sp_refunds r left join public.sp_jobs j on j.id = r.job_id), '[]'::jsonb),
    'settlements', coalesce((select jsonb_agg(jsonb_build_object('job_id', s.job_id, 'title', coalesce(nullif(j.title, ''), j.category), 'editor', e.full_name,
                  'paid', s.client_paid, 'base', s.editor_base, 'pool', s.pool, 'sphere', s.sphere_total, 'bonus', s.bonus_awarded, 'met', s.conditions_met,
                  'late_hours', s.late_hours, 'deduction', s.late_deduction, 'status', s.status) order by s.computed_at desc)
                  from (select * from public.sp_settlements order by computed_at desc limit 40) s left join public.sp_jobs j on j.id = s.job_id
                  left join public.profiles e on e.id = s.editor_id), '[]'::jsonb),
    'totals', (select jsonb_build_object('bonus', coalesce(sum(bonus_awarded), 0), 'deductions', coalesce(sum(late_deduction), 0),
                  'sphere', coalesce(sum(sphere_total), 0), 'base', coalesce(sum(editor_base), 0)) from public.sp_settlements));
end $$;

create or replace function public.sp_admin_audit_list(p_limit int, p_action text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return coalesce((select jsonb_agg(jsonb_build_object('at', a.at, 'by', coalesce(p.full_name, 'System'), 'action', a.action, 'type', a.target_type,
           'job_id', a.job_id, 'project', coalesce(nullif(j.title, ''), j.category), 'user', u.full_name, 'old', a.old_status, 'new', a.new_status,
           'reason', a.reason) order by a.at desc)
         from (select * from public.sp_admin_audit where coalesce(p_action, '') = '' or action = p_action order by at desc limit least(greatest(coalesce(p_limit, 100), 1), 300)) a
         left join public.profiles p on p.id = a.actor_id left join public.sp_jobs j on j.id = a.job_id left join public.profiles u on u.id = a.user_id), '[]'::jsonb);
end $$;

revoke all on function public.sp_admin_overview(), public.sp_admin_projects(text, text, int, int), public.sp_admin_project_detail(uuid),
              public.sp_admin_project_action(uuid, text, text, int, text), public.sp_admin_users(text, text, int), public.sp_admin_user_detail(uuid),
              public.sp_admin_user_action(uuid, text, text, text), public.sp_admin_verifications(), public.sp_admin_moderation(),
              public.sp_admin_reveal(bigint, text, text), public.sp_admin_payments(), public.sp_admin_audit_list(int, text) from public, anon;
grant execute on function public.sp_admin_overview(), public.sp_admin_projects(text, text, int, int), public.sp_admin_project_detail(uuid),
              public.sp_admin_project_action(uuid, text, text, int, text), public.sp_admin_users(text, text, int), public.sp_admin_user_detail(uuid),
              public.sp_admin_user_action(uuid, text, text, text), public.sp_admin_verifications(), public.sp_admin_moderation(),
              public.sp_admin_reveal(bigint, text, text), public.sp_admin_payments(), public.sp_admin_audit_list(int, text) to authenticated;

-- every sp_admin_* function (also older ones like sp_admin_check_pin): never callable without login
do $$
declare r record; auth_ok boolean;
begin
  for r in select p.oid, p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'sp_admin_%' loop
    auth_ok := has_function_privilege('authenticated', r.oid, 'execute');
    execute format('revoke execute on function %s from public, anon', r.sig);
    if auth_ok then execute format('grant execute on function %s to authenticated', r.sig); end if;
  end loop;
end $$;

insert into public.sp_schema_versions (version, name)
values ('014', 'Admin panel (audit log, admin-only overview / projects / users / payments / moderation)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: 009_chat_moderation.sql =====
-- =====================================================================
-- SPHERE — PART 9: CHAT + AI MODERATION
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again.
-- Needs 001, 002, 008 first. Adds columns/tables/functions; deletes nothing.
--
--   sp_messages    + job_id (project chat), mod_status (ok / held / released / removed)
--   sp_msg_holds   messages held for review: original text, reason, AI verdict
--                  (admins only — the receiver never sees a held message)
--   Contact check now also hides UPI IDs, bank account / card numbers, IFSC codes,
--   and holds messages with warning words (WhatsApp, Telegram, UPI, "call me",
--   Zoom, "pay outside" …) until AI or an admin checks them.
--   sp_chat_review     admin: release / remove a held message (Admin PIN)
--   sp_chat_ai_verdict the sphere-moderate Edge Function (or an admin) stores the AI result;
--                      "safe" from the server releases the message automatically
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Messages belong to a project (optional) + moderation status
-- ---------------------------------------------------------------------
alter table public.sp_messages add column if not exists job_id uuid;
alter table public.sp_messages add column if not exists mod_status text default 'ok';
alter table public.sp_messages add column if not exists mod_reason text;
alter table public.sp_messages alter column mod_status set default 'ok';
alter table public.sp_messages drop constraint if exists sp_msg_mod_chk;
-- (no check constraint on purpose: older rows may carry other values and must stay editable)
create index if not exists sp_messages_job_idx on public.sp_messages (job_id, created_at) where job_id is not null;

create table if not exists public.sp_msg_holds (
  id             uuid primary key default gen_random_uuid(),
  message_id     text not null,
  job_id         uuid,
  sender_id      uuid not null,
  receiver_id    uuid,
  original_text  text not null,
  reason         text,
  status         text not null default 'pending',     -- pending / released / removed
  ai_verdict     text,                                 -- safe / off_platform / unsure
  ai_confidence  numeric(4,3),
  ai_reason      text,
  ai_checked_at  timestamptz,
  reviewed_by    uuid,
  reviewed_at    timestamptz,
  created_at     timestamptz not null default now()
);
create unique index if not exists sp_msg_holds_msg_uq on public.sp_msg_holds (message_id);
create index if not exists sp_msg_holds_pending_idx on public.sp_msg_holds (created_at) where status = 'pending';
alter table public.sp_msg_holds drop constraint if exists sp_msg_holds_chk;
alter table public.sp_msg_holds add  constraint sp_msg_holds_chk check (status in ('pending', 'released', 'removed'));
alter table public.sp_msg_holds enable row level security;
drop policy if exists sp_msg_holds_admin on public.sp_msg_holds;
create policy sp_msg_holds_admin on public.sp_msg_holds for select to authenticated using (public.sp_core_has_role('ADMIN'));
revoke insert, update, delete on public.sp_msg_holds from anon, authenticated;
grant select on public.sp_msg_holds to authenticated;

-- ---------------------------------------------------------------------
-- 2) Contact checker v3: + UPI IDs, account / card numbers, IFSC, more warning words
-- ---------------------------------------------------------------------
do $do$
begin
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
  soft_re   text := '\m(whats ?app|watsapp|whatsap|wtsp|insta id|insta pe|insta par|insta handle|instagram id|instagram pe|instagram par|instagram handle|dm me|dm karo|telegram|snapchat|signal app|discord|skype|zoom call|zoom pe|google meet|gmeet|imo|g ?pay|google pay|paytm|phone ?pe|upi id|upi pe|upi number|upi kar|account number|acc no|a/c no|ifsc|bank details|bank account|pay outside|outside payment|direct payment|direct pay|direct paisa|paisa direct|pay cash|cash payment|cash dena|cash de|call me|call kar|call karo|call karna|number do|number de|number bhej|number bhejo|mera number|mera no|apna number|apna no|contact number|personal number|mobile number|mail me|email me|my mail|contact me outside|outside the app|outside sphere|bahar deal|bahar baat)\M';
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

  -- UPI IDs (name@okaxis, 98xxxxxxxx@ybl …) — before phone numbers so the whole ID goes
  if t ~ '[A-Za-z0-9._-]{2,}@[A-Za-z]{2,20}\M' then t := regexp_replace(t, '[A-Za-z0-9._-]{2,}@[A-Za-z]{2,20}\M', '📵', 'g'); hard := true; end if;

  -- phone numbers (10 digits starting 6-9, any spacing, digits or words)
  if t ~* phone_re then t := regexp_replace(t, phone_re, '📵', 'gi'); hard := true; end if;

  -- bank account / card numbers, IFSC codes
  if t ~ '\m[0-9]{4}([ -][0-9]{4}){3}\M' then t := regexp_replace(t, '\m[0-9]{4}([ -][0-9]{4}){3}\M', '📵', 'g'); hard := true; end if;
  if t ~ '\m[0-9]{11,18}\M' then t := regexp_replace(t, '\m[0-9]{11,18}\M', '📵', 'g'); hard := true; end if;
  if t ~ '\m[A-Z]{4}0[A-Z0-9]{6}\M' then t := regexp_replace(t, '\m[A-Z]{4}0[A-Z0-9]{6}\M', '📵', 'g'); hard := true; end if;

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
end $do$;

-- ---------------------------------------------------------------------
-- 3) Project chat: only the client and the chosen editor of that project
-- ---------------------------------------------------------------------
create or replace function public.sp_chat_project_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare jp record;
begin
  if NEW.job_id is null then return NEW; end if;
  select client_id, assigned_editor into jp from public.sp_jobs where id::text = NEW.job_id::text;
  if jp.client_id is null
     or not ((NEW.sender_id = jp.client_id and NEW.receiver_id = jp.assigned_editor)
          or (NEW.sender_id = jp.assigned_editor and NEW.receiver_id = jp.client_id)) then
    raise exception 'This chat belongs to another project.';
  end if;
  return NEW;
end $$;
drop trigger if exists sp_chat_project_guard on public.sp_messages;
create trigger sp_chat_project_guard before insert on public.sp_messages
  for each row execute function public.sp_chat_project_guard();

-- ---------------------------------------------------------------------
-- 4) Hold suspicious messages (runs after the number-hiding trigger zz_sp_mod_guard)
-- ---------------------------------------------------------------------
create or replace function public.sp_chat_hold()
returns trigger language plpgsql security definer set search_path = public as $$
declare r record; skip_admin boolean;
begin
  if NEW."text" is null or btrim(NEW."text") = '' then return NEW; end if;
  if current_setting('sphere.no_strike', true) = '1' then return NEW; end if;
  skip_admin := public.sp_mod_is_admin(NEW.sender_id) and public.sp_setting_int('mod_skip_admins', 0) = 1;
  if skip_admin then return NEW; end if;
  select * into r from public.sp_mod_mask(NEW."text");
  if r.soft then
    insert into public.sp_msg_holds (message_id, job_id, sender_id, receiver_id, original_text, reason)
    values (NEW.id::text, NEW.job_id, NEW.sender_id, NEW.receiver_id, NEW."text", 'Warning words (possible outside contact or payment)')
    on conflict (message_id) do nothing;
    NEW."text" := '⏳ This message is being checked by Sphere';
    NEW.mod_status := 'held';
    NEW.mod_reason := 'Possible outside contact or payment';
  end if;
  return NEW;
end $$;
drop trigger if exists zzz_sp_chat_hold on public.sp_messages;
create trigger zzz_sp_chat_hold before insert on public.sp_messages
  for each row execute function public.sp_chat_hold();

-- tell admins (once per message)
create or replace function public.sp_chat_hold_after()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.mod_status = 'held' then
    insert into public.sp_notifications (user_id, title, body)
    select id, 'Message held for review 🛡️', 'A chat message is waiting in Admin Panel → Messages to review.'
    from public.profiles where upper(btrim(role)) = 'ADMIN'
      and not exists (select 1 from public.sp_msg_holds h where h.status = 'pending' and h.created_at > now() - interval '30 minutes' and h.message_id <> NEW.id::text);
  end if;
  return null;
end $$;
drop trigger if exists sp_chat_hold_after on public.sp_messages;
create trigger sp_chat_hold_after after insert on public.sp_messages
  for each row execute function public.sp_chat_hold_after();

-- ---------------------------------------------------------------------
-- 5) Release / remove a held message
-- ---------------------------------------------------------------------
drop function if exists public.sp_chat_apply(uuid, text, uuid);
drop function if exists public.sp_chat_review(uuid, text, text);
drop function if exists public.sp_chat_ai_verdict(uuid, text, numeric, text);
create or replace function public.sp_chat_apply(p_hold uuid, p_action text, p_by uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare h record;
begin
  select * into h from public.sp_msg_holds where id = p_hold for update;
  if h.id is null then raise exception 'Not found.'; end if;
  if h.status <> 'pending' then return jsonb_build_object('status', h.status); end if;
  perform set_config('sphere.no_strike', '1', true);     -- releasing must not add a new strike
  if p_action = 'release' then
    update public.sp_messages set "text" = h.original_text, mod_status = 'released', mod_reason = null where id::text = h.message_id;
    update public.sp_msg_holds set status = 'released', reviewed_by = p_by, reviewed_at = now() where id = h.id;
    -- it was innocent: take back the warning-word strike for this message
    update public.sp_mod_strikes set cleared = true
     where id = (select id from public.sp_mod_strikes where user_id = h.sender_id and source = 'chat' and kind = 'keyword'
                   and not cleared and original_text = h.original_text order by created_at desc limit 1);
    if found then
      update public.sp_mod_flags set strike_count = greatest(0, strike_count - 1), updated_at = now() where user_id = h.sender_id;
    end if;
  elsif p_action = 'remove' then
    update public.sp_messages set "text" = '🚫 Message removed by Sphere — sharing contact or payment details is not allowed', mod_status = 'removed'
     where id::text = h.message_id;
    update public.sp_msg_holds set status = 'removed', reviewed_by = p_by, reviewed_at = now() where id = h.id;
    insert into public.sp_notifications (user_id, title, body) values (h.sender_id, 'Message removed ⚠️',
      'Your message was removed because it tried to move the talk or payment outside Sphere. Repeating this can get your account suspended or deleted.');
  else
    raise exception 'Unknown action.';
  end if;
  perform set_config('sphere.no_strike', '', true);
  return jsonb_build_object('status', case when p_action = 'release' then 'released' else 'removed' end);
end $$;
revoke all on function public.sp_chat_apply(uuid, text, uuid) from public, anon, authenticated;

create or replace function public.sp_chat_review(p_hold uuid, p_action text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.sp_core_has_role('ADMIN') then raise exception 'Admins only'; end if;
  perform public.sp_admin_check_pin(p_pin := p_pin);
  return public.sp_chat_apply(p_hold, p_action, auth.uid());
end $$;
revoke all on function public.sp_chat_review(uuid, text, text) from public, anon;
grant execute on function public.sp_chat_review(uuid, text, text) to authenticated;

-- AI result: from the sphere-moderate Edge Function (service role) or an admin.
-- Only the server may auto-release ("safe" with confidence ≥ 0.8).
create or replace function public.sp_chat_ai_verdict(p_hold uuid, p_verdict text, p_confidence numeric, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb);
  is_server boolean := coalesce(claims->>'role', current_setting('request.jwt.claim.role', true), '') = 'service_role';
  v text := lower(coalesce(p_verdict, 'unsure'));
  h record;
begin
  if not is_server and not public.sp_core_has_role('ADMIN') then raise exception 'Not allowed.'; end if;
  if v not in ('safe', 'off_platform', 'unsure') then v := 'unsure'; end if;
  select * into h from public.sp_msg_holds where id = p_hold for update;
  if h.id is null then raise exception 'Not found.'; end if;
  update public.sp_msg_holds set ai_verdict = v, ai_confidence = least(1, greatest(0, coalesce(p_confidence, 0))),
         ai_reason = left(p_reason, 300), ai_checked_at = now() where id = h.id;
  if is_server and h.status = 'pending' and v = 'safe' and coalesce(p_confidence, 0) >= 0.8 then
    perform public.sp_chat_apply(h.id, 'release', null);
    return jsonb_build_object('released', true);
  end if;
  return jsonb_build_object('released', false);
end $$;
revoke all on function public.sp_chat_ai_verdict(uuid, text, numeric, text) from public, anon;
grant execute on function public.sp_chat_ai_verdict(uuid, text, numeric, text) to authenticated, service_role;

insert into public.sp_schema_versions (version, name)
values ('009', 'Chat + AI moderation (project chat, held messages, UPI / bank details, admin review)')
on conflict (version) do update set applied_at = now();

commit;

-- Done. You should see "Success. No rows returned".
-- Optional: deploy the sphere-moderate Edge Function so AI checks held messages automatically.


-- ===== BATCH 2: MIGRATIONS 031–035 =====

-- ===== ORIGINAL FILE: supabase/migrations/031_block_enforced.sql =====
-- =====================================================================
-- SPHERE — BLOCK IS ENFORCED BY THE SERVER (Part 21)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again. Deletes NO data.
--
-- Until now a block only hid the message box in the app; a blocked person could still send a
-- message through the API. Now the database refuses any new message between two people when
-- either has blocked the other. Messages from the Sphere team (admins) are not stopped, so
-- support, disputes and refunds keep working. Old messages are not touched.
-- =====================================================================
begin;

create or replace function public.sp_messages_block_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.sender_id is null or NEW.receiver_id is null then return NEW; end if;
  if exists (select 1 from public.profiles p where p.id = NEW.sender_id and upper(btrim(coalesce(p.role, ''))) = 'ADMIN') then
    return NEW;   -- Sphere team
  end if;
  if exists (select 1 from public.sp_blocks b
             where (b.blocker_id = NEW.sender_id and b.blocked_id = NEW.receiver_id)
                or (b.blocker_id = NEW.receiver_id and b.blocked_id = NEW.sender_id)) then
    raise exception 'Message not sent: one of you has blocked the other.' using errcode = 'P0001';
  end if;
  return NEW;
end $$;
revoke all on function public.sp_messages_block_check() from public, anon, authenticated;

drop trigger if exists a0_sp_messages_block_check on public.sp_messages;
create trigger a0_sp_messages_block_check before insert on public.sp_messages
for each row execute function public.sp_messages_block_check();

insert into public.sp_schema_versions (version, name)
values ('031', 'Blocking enforced by the server: no new messages between blocked users (Sphere team exempt)')
on conflict (version) do update set applied_at = now();

commit;
-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/032_block_contact.sql =====
-- =====================================================================
-- SPHERE — BLOCK ALSO PROTECTS THE PHONE NUMBER (Part 22)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again. Deletes NO data.
--
-- Before: a person who was blocked could still unlock (free or ₹5) and see the blocker's phone
-- number, and a number unlocked earlier stayed visible after a block. Now, while either person
-- has blocked the other: the number is not shown, cannot be unlocked, and no ₹5 payment can
-- start (nothing is charged, no free access is used). Unblocking restores the normal rules.
-- Grants and payments already in the database are NOT changed.
-- =====================================================================
begin;

create or replace function public.sp_is_blocked_pair(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.sp_blocks
                 where (blocker_id = a and blocked_id = b) or (blocker_id = b and blocked_id = a));
$$;
revoke all on function public.sp_is_blocked_pair(uuid, uuid) from public, anon, authenticated;

create or replace function public.sp_contact_status(p_target uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); why text; ok boolean; pend record;
begin
  if me is null then raise exception 'Please log in.'; end if;
  if public.sp_is_blocked_pair(me, p_target) then        -- Part 22: a block hides the number, even if it was unlocked before
    return jsonb_build_object('eligible', false, 'reason', 'This contact is not available.', 'unlocked', false, 'phone', null, 'blocked', true,
      'free_total', coalesce((public.sp_mon_cfg('contact_access')->>'free')::int, 7), 'free_left', public.sp_contact_free_left(me),
      'price', coalesce((public.sp_mon_cfg('contact_access')->>'price')::numeric, 5), 'pending_fee', null);
  end if;
  why := public.sp_contact_check(me, p_target);
  ok := exists (select 1 from public.sp_contact_grants where viewer_id = me and target_id = p_target);
  select id, status, utr into pend from public.sp_fee_payments where user_id = me and target_user = p_target and kind = 'contact_unlock' and status = 'pending' limit 1;
  return jsonb_build_object(
    'eligible', why is null, 'reason', why, 'unlocked', ok,
    'phone', case when ok then (select phone from public.profiles where id = p_target) end,
    'free_total', coalesce((public.sp_mon_cfg('contact_access')->>'free')::int, 7),
    'free_left', public.sp_contact_free_left(me),
    'price', coalesce((public.sp_mon_cfg('contact_access')->>'price')::numeric, 5),
    'pending_fee', case when pend.id is null then null else jsonb_build_object('id', pend.id, 'utr', pend.utr) end);
end $$;

create or replace function public.sp_contact_unlock(p_target uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); why text; left_n int;
begin
  if me is null then raise exception 'Please log in.'; end if;
  if public.sp_is_blocked_pair(me, p_target) then raise exception 'This contact is not available.'; end if;   -- Part 22: blocked → no unlock, nothing charged
  perform pg_advisory_xact_lock(hashtext('sp_contact:' || me::text));      -- one unlock at a time per user
  if exists (select 1 from public.sp_contact_grants where viewer_id = me and target_id = p_target) then
    return jsonb_build_object('unlocked', true, 'consumed', false, 'phone', (select phone from public.profiles where id = p_target), 'free_left', public.sp_contact_free_left(me));
  end if;
  why := public.sp_contact_check(me, p_target);
  if why is not null then raise exception '%', why; end if;
  left_n := public.sp_contact_free_left(me);
  if left_n <= 0 then
    return jsonb_build_object('unlocked', false, 'needs_payment', true, 'free_left', 0,
                              'price', coalesce((public.sp_mon_cfg('contact_access')->>'price')::numeric, 5));
  end if;
  insert into public.sp_contact_grants (viewer_id, target_id, source) values (me, p_target, 'free') on conflict do nothing;
  return jsonb_build_object('unlocked', true, 'consumed', true, 'source', 'free', 'phone', (select phone from public.profiles where id = p_target), 'free_left', left_n - 1);
end $$;

create or replace function public.sp_contact_pay_start(p_target uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); why text; fid uuid; price numeric := coalesce((public.sp_mon_cfg('contact_access')->>'price')::numeric, 5);
begin
  if me is null then raise exception 'Please log in.'; end if;
  if public.sp_is_blocked_pair(me, p_target) then raise exception 'This contact is not available.'; end if;   -- Part 22: blocked → no unlock, nothing charged
  perform pg_advisory_xact_lock(hashtext('sp_contact:' || me::text));
  if exists (select 1 from public.sp_contact_grants where viewer_id = me and target_id = p_target) then raise exception 'This contact is already unlocked.'; end if;
  why := public.sp_contact_check(me, p_target);
  if why is not null then raise exception '%', why; end if;
  if public.sp_contact_free_left(me) > 0 then raise exception 'You still have free contact accesses — no payment needed.'; end if;
  select id into fid from public.sp_fee_payments where user_id = me and target_user = p_target and kind = 'contact_unlock' and status = 'pending';
  if fid is null then
    insert into public.sp_fee_payments (user_id, kind, amount, target_user) values (me, 'contact_unlock', price, p_target) returning id into fid;
  end if;
  return jsonb_build_object('id', fid, 'amount', price, 'kind', 'contact_unlock');
end $$;

revoke all on function public.sp_contact_status(uuid), public.sp_contact_unlock(uuid), public.sp_contact_pay_start(uuid) from public, anon;
grant execute on function public.sp_contact_status(uuid), public.sp_contact_unlock(uuid), public.sp_contact_pay_start(uuid) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('032', 'Block also protects the phone number: no contact unlock or display between blocked users')
on conflict (version) do update set applied_at = now();

commit;
-- Done. You should see "Success. No rows returned".


-- ===== ORIGINAL FILE: supabase/migrations/033_contact_pending_per_editor.sql =====
-- =====================================================================
-- SPHERE — FIX: a pending ₹5 for one editor blocked ₹5 for every other editor (Part 33)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again. Deletes NO data.
--
-- "sp_fee_one_pending" allowed only ONE pending fee per user and kind. For contact access (₹5 per
-- profile) that meant: one unfinished ₹5 payment stopped the user from paying for any other profile.
-- Contact access already has its own rule "one pending per user + profile" (sp_fee_contact_one_pending).
-- This keeps the one-pending rule for all other fees (₹29, ₹199, Pro) and lets each profile have its own.
-- =====================================================================
begin;
drop index if exists public.sp_fee_one_pending;
create unique index sp_fee_one_pending on public.sp_fee_payments (user_id, kind)
  where status = 'pending' and kind <> 'contact_unlock';
insert into public.sp_schema_versions (version, name)
values ('033', 'One pending ₹5 contact payment per profile (not per user)')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/034_chat_reply_last_seen.sql =====
-- =====================================================================
-- SPHERE — CHAT: reply to a message + "last seen" (Chat upgrade, part 1)
-- Run in: Supabase → SQL Editor → + → paste → Run.  Safe to run again. Deletes NO data.
--
-- 1) sp_messages.reply_to — a reply can only point to a message between the SAME two people,
--    and it can never be changed afterwards.
-- 2) sp_presence — when each person was last active + their "show my last seen" choice.
--    Nobody can read or write the table directly. Last seen is shown only to someone you already
--    chat with, never while either has blocked the other, and only if BOTH share it (like WhatsApp).
-- =====================================================================
begin;

alter table public.sp_messages add column if not exists reply_to uuid references public.sp_messages(id) on delete set null;

create or replace function public.sp_messages_reply_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if TG_OP = 'UPDATE' then
    if NEW.reply_to is distinct from OLD.reply_to then raise exception 'A reply cannot be changed.'; end if;
    return NEW;
  end if;
  if NEW.reply_to is null then return NEW; end if;
  select sender_id, receiver_id into r from public.sp_messages where id = NEW.reply_to;
  if not found or not ((r.sender_id = NEW.sender_id and r.receiver_id = NEW.receiver_id)
                    or (r.sender_id = NEW.receiver_id and r.receiver_id = NEW.sender_id)) then
    raise exception 'You can only reply to a message in this chat.';
  end if;
  return NEW;
end $$;
revoke all on function public.sp_messages_reply_guard() from public, anon, authenticated;
drop trigger if exists a0_sp_messages_reply_guard on public.sp_messages;
create trigger a0_sp_messages_reply_guard before insert or update of reply_to on public.sp_messages
for each row execute function public.sp_messages_reply_guard();

create table if not exists public.sp_presence (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  last_seen_at timestamptz,
  show_last_seen boolean not null default true
);
alter table public.sp_presence enable row level security;
revoke all on public.sp_presence from anon, authenticated;

create or replace function public.sp_seen_ping()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return; end if;
  insert into public.sp_presence (user_id, last_seen_at) values (auth.uid(), now())
  on conflict (user_id) do update set last_seen_at = now()
    where public.sp_presence.last_seen_at is null or public.sp_presence.last_seen_at < now() - interval '45 seconds';
end $$;

create or replace function public.sp_set_show_last_seen(p_show boolean)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please log in.'; end if;
  insert into public.sp_presence (user_id, show_last_seen) values (auth.uid(), coalesce(p_show, true))
  on conflict (user_id) do update set show_last_seen = coalesce(p_show, true);
  return coalesce(p_show, true);
end $$;

create or replace function public.sp_my_show_last_seen()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select show_last_seen from public.sp_presence where user_id = auth.uid()), true);
$$;

create or replace function public.sp_last_seen(p_other uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); mine boolean; theirs boolean; t timestamptz;
begin
  if me is null or p_other is null or p_other = me then return jsonb_build_object('visible', false); end if;
  if not exists (select 1 from public.sp_messages where (sender_id = me and receiver_id = p_other) or (sender_id = p_other and receiver_id = me)) then
    return jsonb_build_object('visible', false);
  end if;
  if public.sp_is_blocked_pair(me, p_other) then return jsonb_build_object('visible', false); end if;
  select coalesce((select show_last_seen from public.sp_presence where user_id = me), true) into mine;
  select coalesce(show_last_seen, true), last_seen_at into theirs, t from public.sp_presence where user_id = p_other;
  if not mine or not coalesce(theirs, true) or t is null then return jsonb_build_object('visible', false); end if;
  return jsonb_build_object('visible', true, 'last_seen_at', t);
end $$;

revoke all on function public.sp_seen_ping(), public.sp_set_show_last_seen(boolean), public.sp_my_show_last_seen(), public.sp_last_seen(uuid) from public, anon;
grant execute on function public.sp_seen_ping(), public.sp_set_show_last_seen(boolean), public.sp_my_show_last_seen(), public.sp_last_seen(uuid) to authenticated;

insert into public.sp_schema_versions (version, name)
values ('034', 'Chat: reply to a message (same chat only) + private last seen')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/035_chat_delete_for_me.sql =====
-- =====================================================================
-- SPHERE — CHAT: "Delete for me" (hide a message only on your own screen)
-- Safe to run again. Deletes NO data: the message stays for the other person and for the Sphere team
-- (chats are evidence in disputes), it is only hidden for the person who chose "Delete for me".
-- =====================================================================
begin;
create table if not exists public.sp_msg_hidden (
  user_id uuid not null references public.profiles(id) on delete cascade,
  message_id uuid not null references public.sp_messages(id) on delete cascade,
  hidden_at timestamptz not null default now(),
  primary key (user_id, message_id)
);
alter table public.sp_msg_hidden enable row level security;
revoke all on public.sp_msg_hidden from anon, authenticated;
grant select, insert, delete on public.sp_msg_hidden to authenticated;
drop policy if exists sp_msg_hidden_own_select on public.sp_msg_hidden;
drop policy if exists sp_msg_hidden_own_insert on public.sp_msg_hidden;
drop policy if exists sp_msg_hidden_own_delete on public.sp_msg_hidden;
create policy sp_msg_hidden_own_select on public.sp_msg_hidden for select to authenticated using (user_id = auth.uid());
create policy sp_msg_hidden_own_insert on public.sp_msg_hidden for insert to authenticated
  with check (user_id = auth.uid() and exists (select 1 from public.sp_messages m where m.id = message_id and (m.sender_id = auth.uid() or m.receiver_id = auth.uid())));
create policy sp_msg_hidden_own_delete on public.sp_msg_hidden for delete to authenticated using (user_id = auth.uid());
insert into public.sp_schema_versions (version, name) values ('035', 'Chat: delete a message for me (hide on my screen only)')
on conflict (version) do update set applied_at = now();
commit;


-- ===== BATCH 2: MIGRATIONS 036–040 =====

-- ===== ORIGINAL FILE: supabase/migrations/036_admin_editor_review.sql =====
-- =====================================================================
-- SPHERE — ADMIN: who verified / rejected each editor + a private admin note about the editor
-- Safe to run again. Deletes NO data.
-- • sp_editor_admin_notes: a short note (max 500 characters) about an editor. Only admins can read or
--   write it, through the functions below; the editor never sees it.
-- • sp_admin_editor_review(ids): for admins — verified editors (or the given editors) with who verified
--   them and when, the last 5 approve / reject decisions (admin name, time, reason) and the note.
-- • sp_admin_set_editor_note(editor, note, pin): admin + Admin PIN; every change is in the audit log.
-- =====================================================================
begin;
create table if not exists public.sp_editor_admin_notes (
  editor_id uuid primary key references public.profiles(id) on delete cascade,
  note text not null check (char_length(note) between 1 and 500),
  updated_by uuid references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now()
);
alter table public.sp_editor_admin_notes enable row level security;
revoke all on public.sp_editor_admin_notes from anon, authenticated;

create or replace function public.sp_admin_editor_review(p_ids uuid[] default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return coalesce((select jsonb_agg(x order by (x->>'verified_at') desc nulls last, x->>'name') from (
    select jsonb_build_object(
      'id', p.id, 'name', p.full_name, 'is_verified', coalesce(p.is_verified, false), 'status', p.verification_status,
      'verified_at', p.verified_at,
      'verified_by_name', (select a.full_name from public.profiles a where a.id = p.verified_by),
      'note', n.note, 'note_by', (select a.full_name from public.profiles a where a.id = n.updated_by), 'note_at', n.updated_at,
      'history', coalesce((select jsonb_agg(jsonb_build_object('at', h.at, 'by', h.by_name, 'decision', h.new_status, 'reason', h.reason) order by h.at desc)
                  from (select au.at, au.new_status, au.reason, (select a.full_name from public.profiles a where a.id = au.actor_id) as by_name
                          from public.sp_admin_audit au
                         where au.target_type = 'user' and au.action = 'verification' and au.target_id = p.id::text
                         order by au.at desc limit 5) h), '[]'::jsonb)) as x
    from public.profiles p
    left join public.sp_editor_admin_notes n on n.editor_id = p.id
    where upper(btrim(p.role)) = 'EDITOR'
      and ((p_ids is null and coalesce(p.is_verified, false)) or p.id = any(p_ids))
  ) s), '[]'::jsonb);
end $$;

create or replace function public.sp_admin_set_editor_note(p_editor uuid, p_note text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := left(btrim(coalesce(p_note, '')), 500);
begin
  perform public.sp_admin_only();
  perform public.sp_admin_check_pin(p_pin);
  if not exists (select 1 from public.profiles where id = p_editor and upper(btrim(role)) = 'EDITOR') then raise exception 'Editor not found'; end if;
  if v = '' then
    delete from public.sp_editor_admin_notes where editor_id = p_editor;
  else
    insert into public.sp_editor_admin_notes (editor_id, note, updated_by, updated_at) values (p_editor, v, auth.uid(), now())
    on conflict (editor_id) do update set note = excluded.note, updated_by = excluded.updated_by, updated_at = now();
  end if;
  perform public.sp_audit_write('editor_note', 'user', p_editor::text, null, p_editor, null, null, left(v, 200), jsonb_build_object('cleared', v = ''));
  return jsonb_build_object('note', nullif(v, ''), 'at', now());
end $$;

revoke all on function public.sp_admin_editor_review(uuid[]), public.sp_admin_set_editor_note(uuid, text, text) from public, anon;
grant execute on function public.sp_admin_editor_review(uuid[]), public.sp_admin_set_editor_note(uuid, text, text) to authenticated;
insert into public.sp_schema_versions (version, name) values ('036', 'Admin: who verified / rejected each editor + private admin note')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/037_web_push.sql =====
-- =====================================================================
-- SPHERE — PHONE PUSH NOTIFICATIONS (Web Push for the installed app / Chrome)
-- Safe to run again. Deletes NO data.
-- • sp_push_subs: one row per phone/browser that allowed notifications. Nobody reads or writes it directly.
-- • sphere_private.push_config: the server's VAPID keys (made by the sphere-push function, never sent to phones
--   except the PUBLIC key) and a random secret that only the database and the function know.
-- • After a notification is saved with push_status 'pending' (the person allowed push and the category is on),
--   the database asks the sphere-push function to deliver it. If that call fails, nothing else is affected,
--   and a sweep every 2 minutes retries what is still pending.
-- =====================================================================
begin;
create extension if not exists pg_net;

create table if not exists public.sp_push_subs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  endpoint text not null unique check (char_length(endpoint) between 20 and 1000),
  p256dh text not null check (char_length(p256dh) between 80 and 100),
  auth text not null check (char_length(auth) between 16 and 32),
  user_agent text,
  created_at timestamptz not null default now(),
  last_ok_at timestamptz
);
create index if not exists sp_push_subs_user_idx on public.sp_push_subs (user_id);
alter table public.sp_push_subs enable row level security;
revoke all on public.sp_push_subs from anon, authenticated;

create schema if not exists sphere_private;
create table if not exists sphere_private.push_config (
  id int primary key check (id = 1),
  vapid_public text,
  vapid_private jsonb,
  trigger_secret text not null,
  subject text not null default 'https://sphere-live.onrender.com'
);
insert into sphere_private.push_config (id, trigger_secret) values (1, encode(extensions.gen_random_bytes(32), 'hex')) on conflict (id) do nothing;
revoke all on sphere_private.push_config from public, anon, authenticated;

-- for the sphere-push function only (service role)
create or replace function public.sp_push_internal_config()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('vapid_public', vapid_public, 'vapid_private', vapid_private, 'trigger_secret', trigger_secret, 'subject', subject)
  from sphere_private.push_config where id = 1 $$;
create or replace function public.sp_push_internal_set_keys(p_public text, p_private jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  update sphere_private.push_config set vapid_public = p_public, vapid_private = p_private where id = 1 and vapid_public is null;   -- first one wins
  return public.sp_push_internal_config();
end $$;
revoke all on function public.sp_push_internal_config(), public.sp_push_internal_set_keys(text, jsonb) from public, anon, authenticated;
grant execute on function public.sp_push_internal_config(), public.sp_push_internal_set_keys(text, jsonb) to service_role;

-- for the app
create or replace function public.sp_push_public_key()
returns text language sql stable security definer set search_path = public as $$ select vapid_public from sphere_private.push_config where id = 1 $$;

create or replace function public.sp_push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_ua text)
returns boolean language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Please log in.'; end if;
  if p_endpoint !~ '^https://(fcm\.googleapis\.com|[a-z0-9.-]+\.push\.services\.mozilla\.com|[a-z0-9.-]+\.notify\.windows\.com|web\.push\.apple\.com)/' then
    raise exception 'This browser''s push service is not supported.';
  end if;
  insert into public.sp_push_subs (user_id, endpoint, p256dh, auth, user_agent)
  values (me, p_endpoint, p_p256dh, p_auth, left(coalesce(p_ua, ''), 200))
  on conflict (endpoint) do update set user_id = me, p256dh = excluded.p256dh, auth = excluded.auth, user_agent = excluded.user_agent;
  delete from public.sp_push_subs where id in (select id from public.sp_push_subs where user_id = me order by created_at desc offset 10);   -- max 10 devices
  insert into public.sp_notification_prefs (user_id, prefs, updated_at) values (me, '{"push": true}'::jsonb, now())
  on conflict (user_id) do update set prefs = coalesce(public.sp_notification_prefs.prefs, '{}'::jsonb) || '{"push": true}'::jsonb, updated_at = now();
  return true;
end $$;

create or replace function public.sp_push_unsubscribe(p_endpoint text)
returns boolean language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return false; end if;
  delete from public.sp_push_subs where endpoint = p_endpoint and user_id = me;
  if not exists (select 1 from public.sp_push_subs where user_id = me) then
    update public.sp_notification_prefs set prefs = coalesce(prefs, '{}'::jsonb) || '{"push": false}'::jsonb, updated_at = now() where user_id = me;
  end if;
  return true;
end $$;

create or replace function public.sp_push_test()
returns boolean language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'Please log in.'; end if;
  if exists (select 1 from public.sp_notifications where user_id = me and title = '🔔 Sphere test' and created_at > now() - interval '20 seconds') then
    raise exception 'Please wait a few seconds before sending another test.';
  end if;
  insert into public.sp_notifications (user_id, title, body, category)
  values (me, '🔔 Sphere test', 'Phone notifications work · ' || to_char(now() at time zone 'Asia/Kolkata', 'HH12:MI:SS AM'), 'general');
  return true;
end $$;

revoke all on function public.sp_push_public_key(), public.sp_push_subscribe(text, text, text, text), public.sp_push_unsubscribe(text), public.sp_push_test() from public, anon;
grant execute on function public.sp_push_public_key(), public.sp_push_subscribe(text, text, text, text), public.sp_push_unsubscribe(text), public.sp_push_test() to authenticated;

-- ask the function to deliver a pending notification (never blocks the notification itself)
create or replace function sphere_private.sp_push_kick()
returns trigger language plpgsql security definer set search_path = public as $$
declare s text;
begin
  if NEW.push_status = 'pending' then
    begin
      select trigger_secret into s from sphere_private.push_config where id = 1;
      perform net.http_post(
        url := 'https://mljifvndqzmpwzpdsisb.supabase.co/functions/v1/sphere-push',
        body := jsonb_build_object('id', NEW.id),
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-sphere-push', s),
        timeout_milliseconds := 8000);
    exception when others then null;
    end;
  end if;
  return null;
end $$;
drop trigger if exists zz_sp_push_kick on public.sp_notifications;
create trigger zz_sp_push_kick after insert on public.sp_notifications for each row execute function sphere_private.sp_push_kick();

create or replace function sphere_private.sp_push_sweep()
returns void language plpgsql security definer set search_path = public as $$
declare s text;
begin
  if exists (select 1 from public.sp_notifications where push_status in ('pending', 'sending') and created_at < now() - interval '1 minute' and created_at > now() - interval '1 day') then
    -- a delivery that got stuck while "sending" for 5+ minutes is retried
    update public.sp_notifications set push_status = 'pending' where push_status = 'sending' and created_at < now() - interval '5 minutes' and created_at > now() - interval '1 day';
    select trigger_secret into s from sphere_private.push_config where id = 1;
    perform net.http_post(url := 'https://mljifvndqzmpwzpdsisb.supabase.co/functions/v1/sphere-push', body := '{"sweep": true}'::jsonb,
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-sphere-push', s), timeout_milliseconds := 20000);
  end if;
end $$;
revoke all on function sphere_private.sp_push_kick(), sphere_private.sp_push_sweep() from public, anon, authenticated;

do $$ begin
  if exists (select 1 from pg_namespace where nspname = 'cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'sphere-push-sweep';
    perform cron.schedule('sphere-push-sweep', '*/2 * * * *', 'select sphere_private.sp_push_sweep()');
  end if;
end $$;

insert into public.sp_schema_versions (version, name) values ('037', 'Phone push notifications (Web Push): devices, server keys, delivery trigger + retry')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/038_open_bidding.sql =====
-- =====================================================================
-- SPHERE — OPEN BIDDING: every editor can bid; clients see who is verified ✔ and who is not
-- Owner decision (21 Oct 2026): no limit of paid works before verification, and editors whose
-- verification was rejected can bid too. Still blocked: not an editor, suspended, "Away", own job,
-- closed / expired job. Premium jobs keep their own rule (verified Pro editors only, separate trigger).
-- The admin switch bids_verified_only (Settings) still works if the team ever needs it.
-- Safe to run again. Deletes NO data.
-- =====================================================================
begin;
create or replace function public.sp_bid_eligibility(p_editor uuid default auth.uid(), p_job uuid default null::uuid)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $function$
declare p record; j record;
begin
  select id, upper(btrim(role)) as role, is_verified, verification_status, availability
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
  if public.sp_setting_int('bids_verified_only', 0) = 1 then
    return jsonb_build_object('ok', false, 'code', 'verified_only', 'message', 'Only verified ✔ editors can bid right now. Get verified to start bidding.');
  end if;
  return jsonb_build_object('ok', true, 'code', 'unverified', 'verified', false);   -- clients see "Not verified" on the bid
end $function$;
insert into public.sp_schema_versions (version, name) values ('038', 'Open bidding: every editor can bid; clients see verified / not verified')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/039_admin_only_roles.sql =====
-- =====================================================================
-- SPHERE — ONE ROLE PER ACCOUNT: users cannot switch Client ↔ Editor themselves; only an admin can
-- Owner decision (21 Oct 2026). Choosing the role the first time (sign-up) still works.
-- • sp_protect_profile: the "Client → Become an Editor" path is removed.
-- • sp_admin_set_role(user, role, pin): admin + Admin PIN, Client or Editor only, never your own role and
--   never an admin's; written to the audit log; the person gets a notification.
-- Safe to run again. Deletes NO data.
-- =====================================================================
begin;
create or replace function public.sp_protect_profile()
returns trigger language plpgsql set search_path to 'public' as $function$
begin
  -- SQL Editor / server functions: no restriction
  if current_user not in ('authenticated', 'anon') then return new; end if;
  if public.is_admin() then
    -- admins change verification and roles only through the PIN functions (sp_verify_editor, sp_admin_set_role)
    if tg_op = 'UPDATE' then
      new.role := old.role; new.verification_note := old.verification_note; new.is_verified := old.is_verified;
      new.verification_code := old.verification_code; new.verified_by := old.verified_by; new.verified_at := old.verified_at;
    end if;
    return new;
  end if;
  if tg_op = 'INSERT' then
    if upper(coalesce(new.role, '')) not in ('CLIENT', 'EDITOR') then raise exception 'Invalid role'; end if;
    new.role := upper(new.role); new.is_verified := false; new.verification_code := null; new.razorpay_account_id := null;
    new.verified_by := null; new.verified_at := null; new.verification_note := null;
    return new;
  end if;
  new.id := old.id; new.razorpay_account_id := old.razorpay_account_id;
  if (coalesce(old.role, '') = '' or coalesce(old.phone, '') = '') and upper(coalesce(new.role, '')) in ('CLIENT', 'EDITOR') then
    new.role := upper(new.role);              -- choosing the role the first time (sign-up)
  else
    new.role := old.role;                     -- afterwards only an admin can change it (sp_admin_set_role)
  end if;
  new.is_verified := old.is_verified; new.verification_code := old.verification_code; new.verified_by := old.verified_by;
  new.verified_at := old.verified_at; new.verification_note := old.verification_note;
  return new;
end $function$;

create or replace function public.sp_admin_set_role(p_user uuid, p_role text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text := upper(btrim(coalesce(p_role, ''))); cur text;
begin
  perform public.sp_admin_only();
  perform public.sp_admin_check_pin(p_pin);
  if r not in ('CLIENT', 'EDITOR') then raise exception 'Role must be Client or Editor.'; end if;
  if p_user = auth.uid() then raise exception 'You cannot change your own role.'; end if;
  select upper(btrim(coalesce(role, ''))) into cur from public.profiles where id = p_user for update;
  if not found then raise exception 'User not found'; end if;
  if cur = 'ADMIN' then raise exception 'An admin''s role can only be changed by the Sphere team in the database.'; end if;
  if cur = r then return jsonb_build_object('role', r, 'changed', false); end if;
  update public.profiles set role = r where id = p_user;
  perform public.sp_audit_write('role', 'user', p_user::text, null, p_user, cur, r, null, '{}'::jsonb);
  insert into public.sp_notifications (user_id, title, body, category)
  values (p_user, 'Your account type changed', 'The Sphere team changed your account to ' || initcap(r) || '. Open Sphere again to see the new screens.', 'admin');
  return jsonb_build_object('role', r, 'changed', true);
end $$;
revoke all on function public.sp_admin_set_role(uuid, text, text) from public, anon;
grant execute on function public.sp_admin_set_role(uuid, text, text) to authenticated;
insert into public.sp_schema_versions (version, name) values ('039', 'One role per account: only an admin can switch Client / Editor')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/040_client_cancel_job.sql =====
-- =====================================================================
-- SPHERE — CLIENT CAN CANCEL A PROJECT BEFORE PAYING (owner request, 21 Oct 2026)
-- Only the client who posted it, only while it is Open / Agreeing on price / Payment needed, and only if no
-- payment was made. After payment the dispute / refund process applies. Editors involved get a notification.
-- Safe to run again. Deletes NO data (the job stays, with status 'cancelled').
-- =====================================================================
begin;
create or replace function public.sp_client_cancel_job(p_job uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); j record; n int := 0;
begin
  if me is null then raise exception 'Please log in.'; end if;
  select id, client_id, status, title, category, assigned_editor, razorpay_payment_id into j from public.sp_jobs where id = p_job for update;
  if not found then raise exception 'Project not found.'; end if;
  if j.client_id is distinct from me then raise exception 'This is not your project.'; end if;
  if j.status = 'cancelled' then return jsonb_build_object('ok', true, 'already', true); end if;
  if j.status not in ('open', 'negotiating', 'payment-pending') or j.razorpay_payment_id is not null then
    raise exception 'This project can no longer be cancelled — the work or payment has started. If something is wrong, open a dispute from the project.';
  end if;
  update public.sp_jobs set status = 'cancelled' where id = p_job;
  insert into public.sp_notifications (user_id, title, body, category, job_id)
  select distinct x.e, 'Project cancelled', 'The client cancelled "' || coalesce(nullif(j.title, ''), j.category, 'a project') || '".', 'general', p_job
  from (select j.assigned_editor as e union select a.editor_id from public.sp_applications a where a.job_id = p_job) x
  where x.e is not null and x.e <> me;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'notified', n);
end $$;
revoke all on function public.sp_client_cancel_job(uuid) from public, anon;
grant execute on function public.sp_client_cancel_job(uuid) to authenticated;
insert into public.sp_schema_versions (version, name) values ('040', 'Client can cancel a project before paying')
on conflict (version) do update set applied_at = now();
commit;


-- ===== BATCH 2: MIGRATIONS 041–045 =====

-- ===== ORIGINAL FILE: supabase/migrations/041_editor_device_and_safe_views.sql =====
-- =====================================================================
-- SPHERE — (a) SECURITY: public views are read-only; (b) editors say where they edit (Mobile / PC / Both)
-- (a) The public views are owned by postgres, so writing through them skipped row security: before this
--     fix a logged-in user could DELETE another verified editor's profile through sp_public_profiles.
-- (b) profiles.edit_device: the editor fills it in the application; "Verified PC" lists only PC editors.
-- Safe to run again. Deletes NO data.
-- =====================================================================
begin;
revoke insert, update, delete, truncate, references, trigger on public.sp_public_profiles from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger on public.sp_editor_public_extra from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger on public.sp_editor_ratings_public from anon, authenticated;
revoke insert, update, delete, truncate, references, trigger on public.sp_pro_public from anon, authenticated;

alter table public.profiles add column if not exists edit_device text check (edit_device in ('mobile', 'pc', 'both'));
grant select (edit_device), update (edit_device) on public.profiles to authenticated;

create or replace view public.sp_public_profiles as
 select id, role, full_name, skills, categories, experience_years, price_range, sample_video_url, verification_code,
        is_verified, created_at, portfolio_url, avatar_url, verified_by, verified_at, languages, bio, availability,
        edit_device
   from public.profiles p
  where upper(btrim(coalesce(role, ''::text))) = 'EDITOR'::text and coalesce(is_verified, false);
revoke insert, update, delete, truncate, references, trigger on public.sp_public_profiles from anon, authenticated;

insert into public.sp_schema_versions (version, name) values ('041', 'Read-only public views; editors choose Mobile / PC / Both; Verified PC = PC editors')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/042_otp_login.sql =====
-- =====================================================================
-- SPHERE — PHONE OTP LOGIN (prepared, OFF until the WhatsApp / SMS provider is ready)
-- • sp_settings.otp_login = '0'  → the app keeps today's login. Set '1' on launch day.
-- • Supabase makes the OTP; the sphere-otp function (Supabase "Send SMS" hook) delivers it:
--   WhatsApp first, SMS if the person asks ("Send by SMS") or WhatsApp fails.
-- • Numbers are stored only as SHA-256 hashes here. Max 5 OTPs per number per hour.
-- Safe to run again. Deletes NO data.
-- =====================================================================
begin;
insert into public.sp_settings (key, value) values ('otp_login', '0') on conflict (key) do nothing;
create schema if not exists sphere_private;
create table if not exists sphere_private.otp_prefs (phone_hash text primary key, channel text not null check (channel in ('sms', 'whatsapp')), until timestamptz not null);
create table if not exists sphere_private.otp_log (id bigserial primary key, phone_hash text not null, channel text, ok boolean, at timestamptz not null default now());
create index if not exists otp_log_phone_at on sphere_private.otp_log (phone_hash, at);
revoke all on sphere_private.otp_prefs, sphere_private.otp_log from public, anon, authenticated;

create or replace function sphere_private.sp_phone_hash(p_phone text) returns text language sql immutable set search_path = public as $$
  select encode(extensions.digest(right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10), 'sha256'), 'hex') $$;

-- the app (before login) asks for the next OTP by SMS instead of WhatsApp
create or replace function public.sp_otp_prefer(p_phone text, p_channel text) returns boolean
language plpgsql security definer set search_path = public as $$
declare d text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
begin
  if d !~ '^[6-9][0-9]{9}$' then raise exception 'Enter a valid 10-digit Indian mobile number.'; end if;
  if p_channel not in ('sms', 'whatsapp') then raise exception 'Unknown channel'; end if;
  insert into sphere_private.otp_prefs (phone_hash, channel, until) values (sphere_private.sp_phone_hash(d), p_channel, now() + interval '3 minutes')
  on conflict (phone_hash) do update set channel = excluded.channel, until = excluded.until;
  return true;
end $$;
revoke all on function public.sp_otp_prefer(text, text) from public;
grant execute on function public.sp_otp_prefer(text, text) to anon, authenticated;

-- for the sphere-otp function only: may we send, and on which channel?
create or replace function public.sp_otp_hook_check(p_phone text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare h text := sphere_private.sp_phone_hash(p_phone); n int; ch text;
begin
  select count(*) into n from sphere_private.otp_log where phone_hash = h and at > now() - interval '1 hour';
  if n >= 5 then return jsonb_build_object('allowed', false, 'reason', 'Too many OTP requests for this number. Please try again in an hour.'); end if;
  select channel into ch from sphere_private.otp_prefs where phone_hash = h and until > now();
  return jsonb_build_object('allowed', true, 'channel', coalesce(ch, 'whatsapp'));
end $$;
create or replace function public.sp_otp_hook_log(p_phone text, p_channel text, p_ok boolean) returns void
language sql security definer set search_path = public as $$
  insert into sphere_private.otp_log (phone_hash, channel, ok) values (sphere_private.sp_phone_hash(p_phone), p_channel, p_ok) $$;
revoke all on function public.sp_otp_hook_check(text), public.sp_otp_hook_log(text, text, boolean) from public, anon, authenticated;
grant execute on function public.sp_otp_hook_check(text), public.sp_otp_hook_log(text, text, boolean) to service_role;

insert into public.sp_schema_versions (version, name) values ('042', 'Phone OTP login prepared (OFF): channel preference, rate limit, hashed log')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/043_premium_paused_when_suspended.sql =====
-- SPHERE 043 — a suspended client has no Premium benefits or badge while suspended (subscription dates unchanged)
begin;
create or replace function public.sp_is_premium_client(p_user uuid)
returns boolean language sql stable security definer set search_path to 'public' as $function$
  select exists (select 1 from public.sp_subscriptions s join public.profiles p on p.id = s.user_id
                  where s.user_id = p_user and s.plan = 'client_premium' and s.status = 'active' and s.current_period_end > now()
                    and upper(btrim(coalesce(p.role, ''))) = 'CLIENT')
     and not exists (select 1 from public.sp_mod_flags f where f.user_id = p_user and f.is_suspended);
$function$;
insert into public.sp_schema_versions (version, name) values ('043', 'Premium is paused while a client is suspended')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/044_editor_details_lock.sql =====
-- =====================================================================
-- SPHERE 044 — details checked on the verification call are locked; changes only via a ₹29 update request
-- • Admin (PIN) sets experience, price, categories, languages, skills, Mobile/PC: sp_admin_set_editor_details
-- • A verified editor (or one whose details the admin set while the review is pending) cannot change them.
--   Exception: Mobile/PC may be chosen once if it was never set.
-- • Update request: the editor writes what to change (sp_detail_request_draft) and pays ₹29 (fee kind
--   'details_update'); the request appears in Admin → Verification; the admin calls and sets the details.
-- Safe to run again. Deletes NO data.
-- =====================================================================
begin;
alter table public.profiles add column if not exists details_locked_at timestamptz;

do $$ declare c text; begin
  for c in select conname from pg_constraint where conrelid = 'public.sp_fee_payments'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%kind%' loop
    execute format('alter table public.sp_fee_payments drop constraint %I', c);
  end loop;
end $$;
alter table public.sp_fee_payments add constraint sp_fee_payments_kind_status_check check (
  kind = any (array['verification', 'pro', 'client_premium', 'contact_unlock', 'details_update'])
  and status = any (array['pending', 'paid', 'failed', 'cancelled']) and amount > 0);

create table if not exists public.sp_detail_requests (
  id uuid primary key default gen_random_uuid(),
  editor_id uuid not null references public.profiles(id) on delete cascade,
  fee_id uuid references public.sp_fee_payments(id),
  note text,
  status text not null default 'open' check (status in ('open', 'done', 'cancelled')),
  created_at timestamptz not null default now(), done_at timestamptz, done_by uuid);
create unique index if not exists sp_detail_requests_fee on public.sp_detail_requests (fee_id) where fee_id is not null;
create index if not exists sp_detail_requests_open on public.sp_detail_requests (status, created_at);
alter table public.sp_detail_requests enable row level security;
revoke all on public.sp_detail_requests from anon, authenticated;
grant select on public.sp_detail_requests to authenticated;
drop policy if exists sp_detail_requests_own on public.sp_detail_requests;
create policy sp_detail_requests_own on public.sp_detail_requests for select to authenticated using (editor_id = auth.uid());

create table if not exists sphere_private.detail_request_drafts (user_id uuid primary key, note text not null, at timestamptz not null default now());
revoke all on sphere_private.detail_request_drafts from public, anon, authenticated;

create or replace function public.sp_detail_request_draft(p_note text) returns boolean
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); n text := left(btrim(coalesce(p_note, '')), 500);
begin
  if me is null then raise exception 'Please log in.'; end if;
  if not exists (select 1 from public.profiles where id = me and upper(btrim(role)) = 'EDITOR' and coalesce(is_verified, false)) then
    raise exception 'Update requests are for verified editors.';
  end if;
  if length(n) < 5 then raise exception 'Please write what you want to change.'; end if;
  insert into sphere_private.detail_request_drafts (user_id, note, at) values (me, n, now())
  on conflict (user_id) do update set note = excluded.note, at = now();
  return true;
end $$;
revoke all on function public.sp_detail_request_draft(text) from public, anon;
grant execute on function public.sp_detail_request_draft(text) to authenticated;

-- the lock (runs after the other profile guards)
create or replace function sphere_private.sp_editor_details_lock() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user not in ('authenticated', 'anon') then return new; end if;     -- server functions / SQL editor
  if (coalesce(old.is_verified, false) or (old.details_locked_at is not null and old.verification_status = 'pending')) and (
       new.experience_years is distinct from old.experience_years or new.price_range is distinct from old.price_range
    or new.categories is distinct from old.categories or new.languages is distinct from old.languages
    or new.skills is distinct from old.skills
    or (new.edit_device is distinct from old.edit_device and old.edit_device is not null)) then
    raise exception 'These details were checked by Sphere and are locked. To change them, send an update request (₹29) from your Editor Application page.';
  end if;
  return new;
end $$;
drop trigger if exists zz_sp_editor_details_lock on public.profiles;
create trigger zz_sp_editor_details_lock before update on public.profiles for each row execute function sphere_private.sp_editor_details_lock();

-- admin sets the checked details (PIN, audit, editor notified, request closed)
create or replace function public.sp_admin_set_editor_details(p_user uuid, p_details jsonb, p_pin text, p_request uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o record; e int; pr text; c text[]; l text[]; sk text[]; d text;
begin
  perform public.sp_admin_only();
  perform public.sp_admin_check_pin(p_pin);
  select * into o from public.profiles where id = p_user for update;
  if not found or upper(btrim(coalesce(o.role, ''))) <> 'EDITOR' then raise exception 'Editor not found.'; end if;
  e  := case when p_details ? 'experience_years' then nullif(p_details->>'experience_years', '')::int else o.experience_years end;
  if e is not null and (e < 0 or e > 50) then raise exception 'Experience must be between 0 and 50 years.'; end if;
  pr := case when p_details ? 'price_range' then nullif(left(btrim(p_details->>'price_range'), 40), '') else o.price_range end;
  c  := case when p_details ? 'categories' then array(select left(btrim(x), 40) from jsonb_array_elements_text(p_details->'categories') x where btrim(x) <> '') else o.categories end;
  l  := case when p_details ? 'languages' then array(select left(btrim(x), 30) from jsonb_array_elements_text(p_details->'languages') x where btrim(x) <> '') else o.languages end;
  sk := case when p_details ? 'skills' then array(select left(btrim(x), 40) from jsonb_array_elements_text(p_details->'skills') x where btrim(x) <> '' limit 20) else o.skills end;
  d  := case when p_details ? 'edit_device' then nullif(p_details->>'edit_device', '') else o.edit_device end;
  if coalesce(array_length(c, 1), 0) = 0 then raise exception 'Choose at least one category.'; end if;
  if coalesce(array_length(l, 1), 0) = 0 then raise exception 'Choose at least one language.'; end if;
  if d is not null and d not in ('mobile', 'pc', 'both') then raise exception 'Device must be Mobile, PC or Both.'; end if;
  update public.profiles set experience_years = e, price_range = pr, categories = c, languages = l, skills = sk, edit_device = d, details_locked_at = now()
   where id = p_user;
  perform public.sp_audit_write('editor_details', 'user', p_user::text, null, p_user, null, null, 'Details checked by Sphere',
    jsonb_build_object('old', jsonb_build_object('experience_years', o.experience_years, 'price_range', o.price_range, 'categories', o.categories, 'languages', o.languages, 'skills', o.skills, 'edit_device', o.edit_device),
                       'new', jsonb_build_object('experience_years', e, 'price_range', pr, 'categories', c, 'languages', l, 'skills', sk, 'edit_device', d)));
  if p_request is not null then
    update public.sp_detail_requests set status = 'done', done_at = now(), done_by = auth.uid() where id = p_request and editor_id = p_user and status = 'open';
  end if;
  insert into public.sp_notifications (user_id, title, body, category)
  values (p_user, 'Your profile details were updated ✏️', 'The Sphere team checked and updated your experience / price / categories. You can see them in your Editor Application.', 'verification');
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.sp_admin_set_editor_details(uuid, jsonb, text, uuid) from public, anon;
grant execute on function public.sp_admin_set_editor_details(uuid, jsonb, text, uuid) to authenticated;

create or replace function public.sp_admin_detail_requests() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.sp_admin_only();
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'editor_id', r.editor_id, 'name', p.full_name, 'note', r.note, 'at', r.created_at) order by r.created_at)
    from public.sp_detail_requests r join public.profiles p on p.id = r.editor_id where r.status = 'open'), '[]'::jsonb);
end $$;
revoke all on function public.sp_admin_detail_requests() from public, anon;
grant execute on function public.sp_admin_detail_requests() to authenticated;

-- fee: add the 'details_update' kind to sp_fee_start and sp_fee_apply (inserted before their final branches; checked)
do $$
declare src text; nsrc text;
begin
  src := pg_get_functiondef('public.sp_fee_start(text)'::regprocedure);
  if position('details_update' in src) = 0 then
    nsrc := regexp_replace(src, '(\s)else(\s+)raise exception ''Unknown payment\.'';',
      E'\\1elsif p_kind = ''details_update'' then\n    if not coalesce(p.is_verified, false) then raise exception ''Update requests are for verified editors. Before verification you can still edit your application.''; end if;\n    if exists (select 1 from public.sp_detail_requests where editor_id = me and status = ''open'') then raise exception ''You already have an update request with the Sphere team. They will call you.''; end if;\n    if not exists (select 1 from sphere_private.detail_request_drafts where user_id = me) then raise exception ''Please write what you want to change first.''; end if;\n    price := coalesce((public.sp_mon_cfg(''verification'')->>''price'')::numeric, 29);\n  else\\2raise exception ''Unknown payment.'';');
    if nsrc = src then raise exception '044: could not extend sp_fee_start'; end if;
    execute nsrc;
  end if;
  src := pg_get_functiondef('public.sp_fee_apply(uuid)'::regprocedure);
  if position('details_update' in src) = 0 then
    nsrc := regexp_replace(src, 'elsif f\.kind = ''contact_unlock'' then',
      E'elsif f.kind = ''details_update'' then\ninsert into public.sp_detail_requests (editor_id, fee_id, note)\nselect f.user_id, f.id, (select note from sphere_private.detail_request_drafts where user_id = f.user_id)\nwhere not exists (select 1 from public.sp_detail_requests where fee_id = f.id);\ndelete from sphere_private.detail_request_drafts where user_id = f.user_id;\nperform public.sp_ed_notify_admins(''Details update request ✏️'',\ncoalesce(nullif((select full_name from public.profiles where id = f.user_id), ''''), ''An editor'') || '' paid ₹'' || f.amount || '' to update their checked details. Admin Panel → Verification → Update requests.'');\ninsert into public.sp_notifications (user_id, title, body) values (f.user_id, ''Update request received ✅'',\n''The Sphere team will call you, check the changes and update your details.'');\nelsif f.kind = ''contact_unlock'' then');
    if nsrc = src then raise exception '044: could not extend sp_fee_apply'; end if;
    execute nsrc;
  end if;
end $$;

insert into public.sp_schema_versions (version, name) values ('044', 'Checked editor details are locked; admin edits them; ₹29 update requests')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/045_fixed_search_path_helpers.sql =====
-- SPHERE 045 — security hygiene: helper functions get a fixed search_path (Supabase advisor 0011). Behaviour unchanged.
begin;
alter function public.sp_ist(timestamp with time zone) set search_path = public, extensions;
alter function public.sp_ledger_lock() set search_path = public, extensions;
alter function public.sp_mask_log_text(text, integer) set search_path = public, extensions;
alter function public.sp_mod_numeric_only(text) set search_path = public, extensions;
alter function public.sp_mod_re(text) set search_path = public, extensions;
alter function public.sp_notif_guess(text) set search_path = public, extensions;
alter function public.sp_notif_link(text, uuid, text, text, boolean) set search_path = public, extensions;
alter function public.sp_notif_mandatory() set search_path = public, extensions;
alter function public.sp_notif_optional() set search_path = public, extensions;
alter function public.sp_pay_status_of(text, text) set search_path = public, extensions;
alter function public.sp_profile_private_cols() set search_path = public, extensions;
alter function public.sp_today_ist() set search_path = public, extensions;
insert into public.sp_schema_versions (version, name) values ('045', 'Fixed search_path on 12 helper functions (advisor hygiene)') on conflict (version) do update set applied_at = now();
commit;


-- ===== BATCH 2: MIGRATIONS 046–050 =====

-- ===== ORIGINAL FILE: supabase/migrations/046_index_hygiene.sql =====
-- SPHERE 046 — performance hygiene (advisors 0001 / 0009). No data or rules change.
begin;
drop index if exists public.sp_app_job_editor_uq;        -- same as sp_applications_job_id_editor_id_key (unique constraint, kept)
drop index if exists public.sp_msgs_pair_created_idx;    -- same as sp_messages_pair_idx
drop index if exists public.sp_notif_user_idx;           -- same as sp_notifications_user_idx
create index if not exists sp_blocks_blocked_idx on public.sp_blocks (blocked_id);
create index if not exists sp_chat_clears_other_idx on public.sp_chat_clears (other_id);
create index if not exists sp_contact_grants_fee_idx on public.sp_contact_grants (fee_id);
create index if not exists sp_contact_grants_target_idx on public.sp_contact_grants (target_id);
create index if not exists sp_detail_requests_editor_idx on public.sp_detail_requests (editor_id);
create index if not exists sp_editor_admin_notes_by_idx on public.sp_editor_admin_notes (updated_by);
create index if not exists sp_fee_payments_target_idx on public.sp_fee_payments (target_user);
create index if not exists sp_messages_reply_to_idx on public.sp_messages (reply_to);
create index if not exists sp_msg_hidden_message_idx on public.sp_msg_hidden (message_id);
create index if not exists sp_ratings_client_idx on public.sp_ratings (client_id);
create index if not exists sp_reports_against_idx on public.sp_reports (against_id);
create index if not exists sp_reports_job_idx on public.sp_reports (job_id);
create index if not exists sp_reports_reporter_idx on public.sp_reports (reporter_id);
create index if not exists sp_saved_editor_idx on public.sp_saved (editor_id);
insert into public.sp_schema_versions (version, name) values ('046', 'Index hygiene: 3 duplicate indexes removed, 14 foreign-key indexes added') on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/047_payout_messages.sql =====
-- SPHERE 047 — manual payouts: the admins get "Pay the editor ₹X" when a project is approved;
-- the editor is not told "your payout has started" (they already got "Sphere will send you ₹X soon").
-- (Applied to production 23 Oct 2026; full function in the database — see sp_final_job_after.)
insert into public.sp_schema_versions (version, name) values ('047', 'Manual payouts: admins get "Pay the editor ₹X"; no misleading "payout started" to the editor')
on conflict (version) do update set applied_at = now();


-- ===== ORIGINAL FILE: supabase/migrations/048_security_permission_hardening.sql =====
-- Cross-platform audit 2026-10-28: restrict dangerous PostgreSQL grants.
-- These privileges bypass or undermine row-level protection. No app client needs
-- TRUNCATE, TRIGGER, REFERENCES or MAINTAIN on user-facing tables.
-- Preserve normal SELECT/INSERT/UPDATE/DELETE and service_role access.
DO $$
DECLARE t record;
BEGIN
  FOR t IN
    SELECT n.nspname, c.relname
      FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
     WHERE n.nspname='public' AND c.relkind IN ('r','p')
  LOOP
    EXECUTE format(
      'REVOKE TRUNCATE, TRIGGER, REFERENCES, MAINTAIN ON TABLE %I.%I FROM anon, authenticated',
      t.nspname, t.relname
    );
  END LOOP;
END $$;

-- The old policy gave every logged-in user unrestricted access to every
-- profile row (including phone/email). RLS already has sphere_profiles_read
-- covering own profile, admins and project/chat participants, plus an explicit
-- sanitized sp_public_profiles view for the editor directory.
DROP POLICY IF EXISTS sp17_prof_read ON public.profiles;


-- ===== ORIGINAL FILE: supabase/migrations/049_premium_jobs_bid_rls_cleanup.sql =====
-- 2026-10-28 security audit: remove obsolete permissive RLS policies.
-- sp17_jobs_read and sp17r_jobs_read still grant parties/admins access
-- and allow open work only to the correct editor audience.
-- The sp_jobs_select policy below otherwise bypassed premium audience filtering.
DROP POLICY IF EXISTS sp_jobs_select ON public.sp_jobs;

-- The legacy ALL + DELETE policies allowed an editor to remove a selected bid,
-- defeating the newer sp204r_apps_delete restriction. Preserve newer
-- specific SELECT/INSERT/UPDATE policies and sp204r_apps_delete for removals.
DROP POLICY IF EXISTS sp17_apps_write ON public.sp_applications;
DROP POLICY IF EXISTS sp17r_apps_delete ON public.sp_applications;
DROP POLICY IF EXISTS sp_applications_delete ON public.sp_applications;


-- ===== ORIGINAL FILE: supabase/migrations/050_notification_client_identity_guard.sql =====
-- Sphere security audit: reject notification sender impersonation from public clients.
-- Signed-in browsers / APKs may create user-facing notifications but must not
-- impersonate another user or mark them as privileged/administrative.
-- The trusted service role / server-side functions retain existing behavior.
CREATE OR REPLACE FUNCTION public.sp_notif_before()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  r public.sp_notifications;
  from_app boolean := current_user IN ('authenticated','anon');
BEGIN
  IF from_app THEN
    NEW.sender_id := auth.uid();
    NEW.audience := 'user';
    NEW.important := false;
    NEW.link := NULL;
    NEW.dedupe_key := NULL;
    NEW.is_read := false;
    NEW.read_at := NULL;
    NEW.push_status := 'none';
    NEW.email_status := 'none';
    NEW.title := left(coalesce(NEW.title,''), 80);
    NEW.body := left(coalesce(NEW.body,''), 300);
    IF NEW.category IN ('admin','security') THEN NEW.category := NULL; END IF;
  END IF;

  -- Preserve old best-effort behavior for notification processing errors,
  -- but privileged user-supplied fields have already been sanitized.
  BEGIN
    r := sphere_private.sp_notif_process(NEW, from_app);
  EXCEPTION WHEN OTHERS THEN
    RETURN NEW;
  END;
  RETURN r;
END
$function$;


-- ===== BATCH 2: MIGRATIONS 051–052 =====

-- ===== ORIGINAL FILE: supabase/migrations/051_admin_verification_recent_activity.sql =====
begin;
-- Mirror of the admin-only verification RPC deployed to Sphere on 2026-10-29.
CREATE OR REPLACE FUNCTION public.sp_admin_verifications()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.sp_admin_only();
  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'id', p.id, 'name', p.full_name, 'phone', p.phone, 'email', p.email,
        'categories', p.categories, 'languages', p.languages, 'skills', p.skills,
        'experience', p.experience_years, 'price', p.price_range,
        'sample', p.sample_video_url, 'portfolio', p.portfolio_url, 'bio', p.bio,
        'status', coalesce(p.verification_status, 'pending'), 'note', p.verification_note,
        'fee_status', coalesce(p.verification_fee_status, 'unpaid'),
        'fee_ref', p.verification_fee_ref, 'fee_at', p.verification_fee_at,
        'avatar', p.avatar_url, 'proof_video', p.proof_video_url,
        'proof_at', p.proof_video_at, 'joined', p.created_at,
        'last_login', au.last_sign_in_at, 'last_seen', pres.last_seen_at,
        'last_activity', greatest(
          p.proof_video_at, p.verification_fee_at, au.last_sign_in_at,
          pres.last_seen_at, p.created_at
        ),
        'works', (select count(*) from public.sp_jobs j
                 where j.assigned_editor = p.id
                   and j.status in ('in-progress', 'delivered', 'approved', 'closed'))
      )
      order by greatest(
        p.proof_video_at, p.verification_fee_at, au.last_sign_in_at,
        pres.last_seen_at, p.created_at
      ) desc nulls last, p.id
    )
    from public.profiles p
    left join auth.users au on au.id = p.id
    left join public.sp_presence pres on pres.user_id = p.id
    where upper(btrim(p.role)) = 'EDITOR'
      and not coalesce(p.is_verified, false)
      and coalesce(p.verification_status, 'pending') in ('pending', 'rejected')
  ), '[]'::jsonb);
end $function$;

revoke all on function public.sp_admin_verifications() from public, anon;
grant execute on function public.sp_admin_verifications() to authenticated;
insert into public.sp_schema_versions(version,name)
values ('051','Admin verification queue: latest login, activity and video sorting')
on conflict (version) do update set applied_at = now();
commit;


-- ===== ORIGINAL FILE: supabase/migrations/052_first_50_editors_free_verification.sql =====
begin;
-- First 50 editor signups keep their number, even after the public banner closes.
create table if not exists public.sp_editor_offer_slots (
  editor_id uuid primary key references public.profiles(id) on delete cascade,
  slot integer not null unique check (slot between 1 and 50),
  assigned_at timestamptz not null default now()
);
create table if not exists public.sp_editor_offer_state (
  singleton boolean primary key default true check (singleton),
  slots_claimed integer not null default 0 check (slots_claimed between 0 and 50)
);
insert into public.sp_editor_offer_state(singleton, slots_claimed) values(true,0)
on conflict(singleton) do nothing;
-- Deterministic registration order for existing editors. Historical paid transactions stay unchanged.
with ranked as (
  select id, row_number() over(order by created_at asc, id asc) as rn
  from public.profiles where upper(btrim(role)) = 'EDITOR'
)
insert into public.sp_editor_offer_slots(editor_id,slot)
select id,rn from ranked where rn <= 50
on conflict(editor_id) do nothing;
update public.sp_editor_offer_state
set slots_claimed = greatest(slots_claimed, (select coalesce(max(slot),0) from public.sp_editor_offer_slots))
where singleton;

revoke all on public.sp_editor_offer_slots, public.sp_editor_offer_state from public,anon,authenticated;
alter table public.sp_editor_offer_slots enable row level security;
alter table public.sp_editor_offer_state enable row level security;

create or replace function public.sp_editor_offer_assign()
returns trigger language plpgsql security definer set search_path='' as $offer$
declare newslot integer;
begin
  if upper(btrim(coalesce(new.role,''))) <> 'EDITOR' then return new; end if;
  if exists (select 1 from public.sp_editor_offer_slots where editor_id=new.id) then return new; end if;
  update public.sp_editor_offer_state set slots_claimed=slots_claimed+1
     where singleton and slots_claimed < 50
     returning slots_claimed into newslot;
  if newslot is not null then
    insert into public.sp_editor_offer_slots(editor_id,slot) values(new.id,newslot)
    on conflict (editor_id) do nothing;
  end if;
  return new;
end $offer$;
drop trigger if exists sp_editor_offer_signup on public.profiles;
create trigger sp_editor_offer_signup after insert or update of role on public.profiles
for each row execute function public.sp_editor_offer_assign();

alter table public.profiles add column if not exists proof_screenshot_path text;
alter table public.profiles add column if not exists proof_screenshot_at timestamptz;

-- Private screenshots (not accessible to other editors).
insert into storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
values ('sphere-editor-proof','sphere-editor-proof',false,4194304,array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public=false,file_size_limit=4194304,allowed_mime_types=array['image/jpeg','image/png','image/webp'];
drop policy if exists sp_editor_proof_insert_guard on storage.objects;
create policy sp_editor_proof_insert_guard on storage.objects as restrictive for insert to authenticated
with check (
  bucket_id <> 'sphere-editor-proof'
  or ((storage.foldername(name))[1] = (select auth.uid())::text
      and exists (select 1 from public.profiles p where p.id=auth.uid() and upper(btrim(p.role))='EDITOR'))
);
drop policy if exists sp_editor_proof_read_guard on storage.objects;
create policy sp_editor_proof_read_guard on storage.objects as restrictive for select to authenticated
using (
  bucket_id <> 'sphere-editor-proof'
  or ((storage.foldername(name))[1] = (select auth.uid())::text or public.is_admin())
);
drop policy if exists sp_editor_proof_delete_guard on storage.objects;
create policy sp_editor_proof_delete_guard on storage.objects as restrictive for delete to authenticated
using (bucket_id <> 'sphere-editor-proof' or (storage.foldername(name))[1] = (select auth.uid())::text);

create or replace function public.sp_editor_offer_status()
returns jsonb language plpgsql stable security definer set search_path='' as $offer$
declare me uuid:=auth.uid(); r integer; cnt integer; roleval text;
begin
  if me is null then return jsonb_build_object('is_editor',false,'is_free',false,'show_banner',false); end if;
  select upper(btrim(role)) into roleval from public.profiles where id=me;
  select slot into r from public.sp_editor_offer_slots where editor_id=me;
  select slots_claimed into cnt from public.sp_editor_offer_state where singleton;
  cnt:=coalesce(cnt,50);
  return jsonb_build_object(
    'is_editor',roleval='EDITOR','editor_rank',r,'is_free',roleval='EDITOR' and r is not null,
    'show_banner',roleval='EDITOR' and cnt<50,
    'limit',50,'claimed',cnt,'remaining',greatest(50-cnt,0)
  );
end $offer$;
revoke all on function public.sp_editor_offer_status() from public,anon;
grant execute on function public.sp_editor_offer_status() to authenticated;

create or replace function public.sp_submit_proof_screenshot(p_path text)
returns timestamptz language plpgsql security definer set search_path='' as $offer$
declare me uuid:=auth.uid(); t timestamptz:=now(); v text:=btrim(coalesce(p_path,''));
begin
  if me is null then raise exception 'Please sign in'; end if;
  if not exists(select 1 from public.sp_editor_offer_slots where editor_id=me) then
    raise exception 'Free screenshot submission is reserved for the first 50 editors';
  end if;
  if length(v)>260 or v !~ ('^'||me::text||'/[a-zA-Z0-9_.-]+\\.(png|jpg|jpeg|webp)$') then
    raise exception 'Invalid screenshot path';
  end if;
  if not exists(select 1 from storage.objects where bucket_id='sphere-editor-proof' and name=v) then
    raise exception 'Upload the screenshot first';
  end if;
  update public.profiles set proof_screenshot_path=v, proof_screenshot_at=t where id=me;
  return t;
end $offer$;
revoke all on function public.sp_submit_proof_screenshot(text) from public,anon;
grant execute on function public.sp_submit_proof_screenshot(text) to authenticated;

create or replace function public.sp_claim_free_verification()
returns jsonb language plpgsql security definer set search_path='' as $offer$
declare me uuid:=auth.uid(); p record; r integer;
begin
  if me is null then raise exception 'Please log in'; end if;
  select slot into r from public.sp_editor_offer_slots where editor_id=me;
  if r is null then return jsonb_build_object('free',false); end if;
  select * into p from public.profiles where id=me for update;
  if p.is_verified then return jsonb_build_object('free',true,'verified',true,'rank',r); end if;
  if coalesce(p.proof_video_url,'')='' or coalesce(p.proof_screenshot_path,'')='' then
    return jsonb_build_object('free',true,'ready',false,'rank',r);
  end if;
  if p.verification_fee_status='confirmed'
    or exists(select 1 from public.sp_fee_payments where user_id=me and kind='verification' and status='paid')
  then return jsonb_build_object('free',true,'already_paid',true,'rank',r); end if;
  if p.verification_fee_status is distinct from 'waived' then
    update public.profiles set verification_fee_status='waived',verification_fee_at=now(),
      verification_status='pending' where id=me;
    insert into public.sp_notifications (user_id,title,body)
    values (me,'First 50 verification is FREE 🎉','Promo video and screenshot submitted. No ₹29 payment is needed; our team will review your application.');
  end if;
  return jsonb_build_object('free',true,'ready',true,'rank',r);
end $offer$;
revoke all on function public.sp_claim_free_verification() from public,anon;
grant execute on function public.sp_claim_free_verification() to authenticated;

-- Existing payments for others remain unchanged. Eligible editors cannot be charged even using an outdated app.
CREATE OR REPLACE FUNCTION public.sp_fee_start(p_kind text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me uuid := auth.uid(); p record; s record; f record; price numeric; renew int; fid uuid;
begin
  if me is null then raise exception 'Please log in.'; end if;
  if p_kind = 'verification' and exists (select 1 from public.sp_editor_offer_slots where editor_id = me) then
    raise exception 'Your first-50 editor verification is FREE. Send your promo video and timeline screenshot in Verification status instead of paying.';
  end if;
  select * into p from public.profiles where id = me;
  if p_kind = 'client_premium' then
    if upper(btrim(coalesce(p.role, ''))) <> 'CLIENT' then raise exception 'Sphere Premium is for client accounts.'; end if;
  elsif upper(btrim(coalesce(p.role, ''))) <> 'EDITOR' then
    raise exception 'Only editor accounts can buy this. Clients are never charged for it.';
  end if;
  if p_kind = 'client_premium' then
    select * into s from public.sp_subscriptions where user_id = me;
    renew := coalesce((public.sp_mon_cfg('client_premium')->>'renew_days')::int, 3);
    if s.plan = 'client_premium' and s.status = 'active' and s.current_period_end > now() + make_interval(days => renew) then
      raise exception 'Premium is already active until %. You can renew in the last % days.', to_char(s.current_period_end at time zone 'Asia/Kolkata', 'DD Mon YYYY'), renew;
    end if;
    price := coalesce((public.sp_mon_cfg('client_premium')->>'price')::numeric, 199);
  elsif p_kind = 'verification' then
    if coalesce(p.is_verified, false) then raise exception 'You are already verified.'; end if;
    if exists (select 1 from public.sp_fee_payments where user_id = me and kind = 'verification' and status = 'paid')
       or p.verification_fee_status = 'confirmed' then
      raise exception 'You already paid the verification fee — it is one-time. The Sphere team will review you.';
    end if;
    price := coalesce((public.sp_mon_cfg('verification')->>'price')::numeric, 29);
  elsif p_kind = 'pro' then
    select * into s from public.sp_subscriptions where user_id = me;
    renew := coalesce((public.sp_mon_cfg('pro')->>'renew_days')::int, 3);
    if s.status = 'active' and s.current_period_end > now() + make_interval(days => renew) then
      raise exception 'Pro is already active until %. You can renew in the last % days.', to_char(s.current_period_end at time zone 'Asia/Kolkata', 'DD Mon YYYY'), renew;
    end if;
    price := coalesce((public.sp_mon_cfg('pro')->>'price')::numeric, 199);
  elsif p_kind = 'details_update' then
    if not coalesce(p.is_verified, false) then raise exception 'Update requests are for verified editors. Before verification you can still edit your application.'; end if;
    if exists (select 1 from public.sp_detail_requests where editor_id = me and status = 'open') then raise exception 'You already have an update request with the Sphere team. They will call you.'; end if;
    if not exists (select 1 from sphere_private.detail_request_drafts where user_id = me) then raise exception 'Please write what you want to change first.'; end if;
    price := coalesce((public.sp_mon_cfg('verification')->>'price')::numeric, 29);
  else
    raise exception 'Unknown payment.';
  end if;
  select * into f from public.sp_fee_payments where user_id = me and kind = p_kind and status = 'pending';
  if f.id is not null then
    update public.sp_fee_payments set amount = price where id = f.id and utr is null and order_id is null;
    fid := f.id;
  else
    insert into public.sp_fee_payments (user_id, kind, amount) values (me, p_kind, price) returning id into fid;
  end if;
  if p_kind = 'client_premium' then
    insert into public.sp_subscriptions (user_id, plan, status) values (me, 'client_premium', 'pending')
    on conflict (user_id) do update set plan = 'client_premium',
      status = case when public.sp_subscriptions.status = 'active' and public.sp_subscriptions.current_period_end > now() then 'active' else 'pending' end, updated_at = now();
  end if;
  if p_kind = 'pro' then
    insert into public.sp_subscriptions (user_id, status) values (me, 'pending')
    on conflict (user_id) do update set status = case when public.sp_subscriptions.status = 'active' and public.sp_subscriptions.current_period_end > now()
                                                      then 'active' else 'pending' end, updated_at = now();
  end if;
  return jsonb_build_object('id', fid, 'amount', price, 'kind', p_kind);
end $function$;

-- Manual approval still checks the submitted material.
CREATE OR REPLACE FUNCTION public.sp_verify_editor(p_editor uuid, p_category text, p_pin text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v_code text; tries int := 0;
begin
if not public.is_admin() then raise exception 'Only admin can verify editors'; end if;
perform public.sp_admin_check_pin(p_pin);
if not exists (select 1 from public.profiles where id = p_editor and upper(role) = 'EDITOR') then raise exception 'Editor not found'; end if;
if exists (select 1 from public.sp_editor_offer_slots where editor_id = p_editor)
   and not exists (
      select 1 from public.profiles
      where id = p_editor and nullif(btrim(coalesce(proof_screenshot_path, '')), '') is not null
   ) then
  raise exception 'This first-50 editor must submit a timeline screenshot before verification.';
end if;
if coalesce((select proof_video_url from public.profiles where id = p_editor), '') = '' then
  raise exception 'This editor has not sent the Sphere promo video yet — it is required before verification.';
end if;
loop
v_code := 'SF-EDT-' || (floor(random() * 9000) + 1000)::int::text;
exit when not exists (select 1 from public.profiles where verification_code = v_code);
tries := tries + 1; if tries > 20 then raise exception 'Could not create a code, try again'; end if;
end loop;
update public.profiles set is_verified = true, verification_code = v_code,
categories = case when coalesce(p_category, '') = '' then categories else array[p_category] end,
verified_by = auth.uid(), verified_at = now(), verification_note = null
where id = p_editor;
insert into public.sp_notifications (user_id, title, body)
values (p_editor, 'You are verified ✅', 'Congratulations! Your Sphere editor code is ' || v_code || '. You can now bid on jobs.');
return v_code;
end $function$;

-- Admin sees free rank and screenshot beside the promo video.
CREATE OR REPLACE FUNCTION public.sp_admin_verifications()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.sp_admin_only();
  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'id', p.id, 'name', p.full_name, 'phone', p.phone, 'email', p.email,
        'categories', p.categories, 'languages', p.languages, 'skills', p.skills,
        'experience', p.experience_years, 'price', p.price_range,
        'sample', p.sample_video_url, 'portfolio', p.portfolio_url, 'bio', p.bio,
        'status', coalesce(p.verification_status, 'pending'), 'note', p.verification_note,
        'fee_status', coalesce(p.verification_fee_status, 'unpaid'),
        'fee_ref', p.verification_fee_ref, 'fee_at', p.verification_fee_at,
        'avatar', p.avatar_url, 'proof_video', p.proof_video_url,
        'proof_at', p.proof_video_at, 'proof_screenshot', p.proof_screenshot_path, 'proof_screenshot_at', p.proof_screenshot_at, 'free_offer_rank', (select slot from public.sp_editor_offer_slots where editor_id = p.id), 'joined', p.created_at,
        'last_login', au.last_sign_in_at, 'last_seen', pres.last_seen_at,
        'last_activity', greatest(
          p.proof_video_at, p.verification_fee_at, au.last_sign_in_at,
          pres.last_seen_at, p.created_at
        ),
        'works', (select count(*) from public.sp_jobs j
                 where j.assigned_editor = p.id
                   and j.status in ('in-progress', 'delivered', 'approved', 'closed'))
      )
      order by greatest(
        p.proof_video_at, p.verification_fee_at, au.last_sign_in_at,
        pres.last_seen_at, p.created_at
      ) desc nulls last, p.id
    )
    from public.profiles p
    left join auth.users au on au.id = p.id
    left join public.sp_presence pres on pres.user_id = p.id
    where upper(btrim(p.role)) = 'EDITOR'
      and not coalesce(p.is_verified, false)
      and coalesce(p.verification_status, 'pending') in ('pending', 'rejected')
  ), '[]'::jsonb);
end $function$;

insert into public.sp_schema_versions(version,name)
values ('offer50_v1','First 50 editors free verification and private screenshot proof')
on conflict(version) do update set applied_at=now();
commit;


-- ===== BATCH 2: MIGRATIONS 053–054 =====

-- ===== ORIGINAL FILE: supabase/migrations/053_fix_editor_proof_screenshot_extension.sql =====
begin;
-- Strict PNG/JPEG/WEBP suffix: literal dot without ambiguous SQL backslashes.
CREATE OR REPLACE FUNCTION public.sp_submit_proof_screenshot(p_path text)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare me uuid:=auth.uid(); t timestamptz:=now(); v text:=btrim(coalesce(p_path,''));
begin
  if me is null then raise exception 'Please sign in'; end if;
  if not exists(select 1 from public.sp_editor_offer_slots where editor_id=me) then
    raise exception 'Free screenshot submission is reserved for the first 50 editors';
  end if;
  if length(v)>260 or v !~ ('^'||me::text||'/[a-zA-Z0-9_.-]+[.](png|jpg|jpeg|webp)$') then
    raise exception 'Invalid screenshot path';
  end if;
  if not exists(select 1 from storage.objects where bucket_id='sphere-editor-proof' and name=v) then
    raise exception 'Upload the screenshot first';
  end if;
  update public.profiles set proof_screenshot_path=v, proof_screenshot_at=t where id=me;
  return t;
end $function$;
commit;

-- ===== ORIGINAL FILE: supabase/migrations/054_secure_free_verification_proofs_and_orders.sql =====
begin;
-- Prevent clients from forging screenshot receipt or paid/waived verification state.
create or replace function public.sp_editor_free_proof_guard()
returns trigger language plpgsql set search_path='' as $$
begin
  if current_user in ('authenticated','anon') then
    if new.proof_screenshot_path is distinct from old.proof_screenshot_path
       or new.proof_screenshot_at is distinct from old.proof_screenshot_at then
      raise exception 'Please submit your screenshot through the verification form';
    end if;
    if new.verification_fee_status is distinct from old.verification_fee_status
       and new.verification_fee_status in ('waived','confirmed') then
      raise exception 'Only Sphere can confirm or waive verification fees';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists a6_sp_editor_free_proof_guard on public.profiles;
create trigger a6_sp_editor_free_proof_guard
before update on public.profiles for each row execute function public.sp_editor_free_proof_guard();
revoke all on function public.sp_editor_free_proof_guard() from public,anon,authenticated;

-- Stop new payment orders and UTR attempts created against pre-offer pending fees.
create or replace function public.sp_editor_free_payment_guard()
returns trigger language plpgsql set search_path='' as $$
begin
  if new.kind='verification' and new.status='pending'
     and exists(select 1 from public.sp_editor_offer_slots where editor_id=new.user_id)
     and (tg_op='INSERT'
          or new.order_id is distinct from old.order_id
          or new.utr is distinct from old.utr) then
    raise exception 'This editor is in the first 50: verification is FREE; do not create a paid order';
  end if;
  return new;
end $$;
drop trigger if exists a6_sp_editor_free_payment_guard on public.sp_fee_payments;
create trigger a6_sp_editor_free_payment_guard
before insert or update of order_id, utr on public.sp_fee_payments
for each row execute function public.sp_editor_free_payment_guard();
revoke all on function public.sp_editor_free_payment_guard() from public,anon,authenticated;
insert into public.sp_schema_versions(version,name)
values('offer50_v3','Secure free verification proofs and block legacy payment orders')
on conflict (version) do update set applied_at=now();
commit;

-- ===== BATCH 2: MIGRATIONS 055–056 =====

-- ===== ORIGINAL FILE: supabase/migrations/055_portfolio_category.sql =====
-- Portfolio category metadata for editor uploads; backwards compatible with existing rows.
-- Older portfolio records are classified as Other until the editor adds categorized work.
alter table public.sp_portfolio
  add column if not exists category text not null default 'Other';
comment on column public.sp_portfolio.category is 'Editor-selected creative category. Legacy portfolio items use Other.';


-- ===== ORIGINAL FILE: supabase/migrations/056_fix_editor_proof_storage_upload_permissions.sql =====
-- First-50 editor screenshot uploads need a PERMISSIVE policy as well as the
-- existing restrictive rules; without this all INSERTs are denied by RLS.
-- Scope new permissions solely to the private screenshot-proof bucket.
BEGIN;

DROP POLICY IF EXISTS sp_editor_proof_insert_allow ON storage.objects;
CREATE POLICY sp_editor_proof_insert_allow ON storage.objects
AS PERMISSIVE FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'sphere-editor-proof'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  AND coalesce((public.sp_editor_offer_status()->>'is_free')::boolean, false)
);

DROP POLICY IF EXISTS sp_editor_proof_read_allow ON storage.objects;
CREATE POLICY sp_editor_proof_read_allow ON storage.objects
AS PERMISSIVE FOR SELECT TO authenticated
USING (
  bucket_id = 'sphere-editor-proof'
  AND (
    (storage.foldername(name))[1] = (SELECT auth.uid())::text
    OR public.is_admin()
  )
);

DROP POLICY IF EXISTS sp_editor_proof_delete_allow ON storage.objects;
CREATE POLICY sp_editor_proof_delete_allow ON storage.objects
AS PERMISSIVE FOR DELETE TO authenticated
USING (
  bucket_id = 'sphere-editor-proof'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
);
COMMIT;


-- ===== BATCH 2: MIGRATIONS 057–058 =====

-- ===== ORIGINAL FILE: supabase/migrations/057_editor_bank_and_withdrawals_workflow.sql =====
BEGIN;

-- No full bank account numbers: only identity hints to coordinate Razorpay Route onboarding.
CREATE TABLE IF NOT EXISTS public.sp_editor_bank_links (
 editor_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
 holder text NOT NULL CHECK (char_length(holder) BETWEEN 3 AND 100),
 ifsc text NOT NULL CHECK (ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
 last4 text NOT NULL CHECK (last4 ~ '^[0-9]{4}$'),
 status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','verified','rejected')),
 version uuid NOT NULL DEFAULT gen_random_uuid(),
 route_account_id text,
 verified_by uuid,
 verified_at timestamptz,
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.sp_editor_withdrawals (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 job_id uuid NOT NULL REFERENCES public.sp_jobs(id) ON DELETE RESTRICT,
 editor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 amount numeric(12,2) NOT NULL CHECK(amount>0 AND amount<=10000000),
 status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','approved','rejected','cancelled','paid')),
 bank_version uuid NOT NULL,
 bank_last4 text NOT NULL,
 bank_ifsc text NOT NULL,
 bank_holder text NOT NULL,
 reference text,
 reason text,
 reviewed_by uuid,
 requested_at timestamptz NOT NULL DEFAULT now(),
 reviewed_at timestamptz,
 paid_at timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS sp_editor_withdrawal_job_claim ON public.sp_editor_withdrawals(job_id)
 WHERE status IN ('requested','approved','paid');
CREATE UNIQUE INDEX IF NOT EXISTS sp_editor_withdrawal_reference_unique ON public.sp_editor_withdrawals(lower(reference))
 WHERE status='paid' AND reference IS NOT NULL;
CREATE INDEX IF NOT EXISTS sp_editor_withdrawal_queue_idx ON public.sp_editor_withdrawals(status,requested_at DESC);
CREATE INDEX IF NOT EXISTS sp_editor_withdrawal_editor_idx ON public.sp_editor_withdrawals(editor_id,requested_at DESC);
ALTER TABLE public.sp_editor_bank_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sp_editor_withdrawals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sp_editor_bank_links,public.sp_editor_withdrawals FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.sp_editor_bank_links,public.sp_editor_withdrawals TO authenticated;
DROP POLICY IF EXISTS sp_bank_owner_read ON public.sp_editor_bank_links;
CREATE POLICY sp_bank_owner_read ON public.sp_editor_bank_links FOR SELECT TO authenticated
 USING(editor_id=(SELECT auth.uid()) OR (SELECT public.sp_core_has_role('ADMIN')));
DROP POLICY IF EXISTS sp_withdraw_owner_read ON public.sp_editor_withdrawals;
CREATE POLICY sp_withdraw_owner_read ON public.sp_editor_withdrawals FOR SELECT TO authenticated
 USING(editor_id=(SELECT auth.uid()) OR (SELECT public.sp_core_has_role('ADMIN')));

CREATE OR REPLACE FUNCTION public.sp_editor_bank_submit(p_holder text,p_ifsc text,p_last4 text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me uuid:=auth.uid(); h text:=btrim(coalesce(p_holder,'')); code text:=upper(btrim(coalesce(p_ifsc,''))); digits text:=btrim(coalesce(p_last4,'')); v uuid:=gen_random_uuid();
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=me AND upper(btrim(role))='EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 IF length(h)<3 OR length(h)>100 OR h !~ '^[a-zA-Z .''-]+$' THEN RAISE EXCEPTION 'Enter bank account holder name'; END IF;
 IF code !~ '^[A-Z]{4}0[A-Z0-9]{6}$' THEN RAISE EXCEPTION 'Invalid IFSC'; END IF;
 IF digits !~ '^[0-9]{4}$' THEN RAISE EXCEPTION 'Enter only last 4 account digits'; END IF;
 PERFORM 1 FROM public.sp_editor_bank_links WHERE editor_id=me FOR UPDATE;
 IF EXISTS(SELECT 1 FROM public.sp_editor_withdrawals WHERE editor_id=me AND status IN ('requested','approved')) THEN
   RAISE EXCEPTION 'Finish or cancel pending withdrawals before changing bank details';
 END IF;
 INSERT INTO public.sp_editor_bank_links(editor_id,holder,ifsc,last4,status,version,updated_at)
 VALUES (me,h,code,digits,'pending',v,now())
 ON CONFLICT(editor_id) DO UPDATE SET holder=excluded.holder,ifsc=excluded.ifsc,last4=excluded.last4,
 status='pending',version=excluded.version,route_account_id=NULL,verified_by=NULL,verified_at=NULL,updated_at=now();
 UPDATE public.profiles SET razorpay_account_id=NULL WHERE id=me;
 RETURN jsonb_build_object('ok',true,'status','pending','message','Bank request submitted. Sphere team must verify it through the payment provider.');
END $$;

CREATE OR REPLACE FUNCTION public.sp_editor_wallet()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE me uuid:=auth.uid(); b jsonb; earned numeric; work_pending numeric; available numeric; awaiting numeric; paid numeric;
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=me AND upper(btrim(role))='EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 SELECT to_jsonb(l)-'editor_id'-'version'-'verified_by' INTO b FROM public.sp_editor_bank_links l WHERE editor_id=me;
 SELECT
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('in-progress','delivered') AND j.payment_status='escrow-held' THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status='manual'
   AND NOT EXISTS(SELECT 1 FROM public.sp_editor_withdrawals w WHERE w.job_id=j.id AND w.status IN ('requested','approved','paid'))
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status='manual'
   AND EXISTS(SELECT 1 FROM public.sp_editor_withdrawals w WHERE w.job_id=j.id AND w.status IN ('requested','approved'))
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status IN ('released','paid-manually','paid','transferred')
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0)
 INTO earned,work_pending,available,awaiting,paid
 FROM public.sp_jobs j WHERE j.assigned_editor=me;
 RETURN jsonb_build_object(
  'total_earned',earned,'pending_work',work_pending,'available',available,'requested',awaiting,
  'paid_or_released',paid,'bank',b,
  'history',coalesce((SELECT jsonb_agg(x) FROM (
    SELECT w.id,w.job_id,j.title,w.amount,w.status,w.bank_last4,w.bank_ifsc,w.reference,w.reason,w.requested_at,w.reviewed_at,w.paid_at
    FROM public.sp_editor_withdrawals w JOIN public.sp_jobs j ON j.id=w.job_id
    WHERE w.editor_id=me ORDER BY w.requested_at DESC LIMIT 40
  ) x),'[]'::jsonb)
 );
END $$;

CREATE OR REPLACE FUNCTION public.sp_editor_withdraw_request()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me uuid:=auth.uid(); b record; j record; n integer:=0; amt numeric:=0; a numeric;
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=me AND upper(btrim(role))='EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 SELECT * INTO b FROM public.sp_editor_bank_links WHERE editor_id=me FOR SHARE;
 IF b.editor_id IS NULL OR b.status<>'verified' THEN RAISE EXCEPTION 'Please verify your bank account first'; END IF;
 FOR j IN SELECT * FROM public.sp_jobs WHERE assigned_editor=me AND status IN ('approved','closed') AND payout_status='manual' ORDER BY id FOR UPDATE LOOP
  a:=round(greatest(coalesce(j.editor_amount,0),0),2);
  IF a>0 AND NOT EXISTS(SELECT 1 FROM public.sp_editor_withdrawals WHERE job_id=j.id AND status IN ('requested','approved','paid')) THEN
   INSERT INTO public.sp_editor_withdrawals(job_id,editor_id,amount,bank_version,bank_last4,bank_ifsc,bank_holder)
   VALUES(j.id,me,a,b.version,b.last4,b.ifsc,b.holder) ON CONFLICT DO NOTHING;
   IF FOUND THEN n:=n+1;amt:=amt+a; END IF;
  END IF;
 END LOOP;
 IF n=0 THEN RAISE EXCEPTION 'No available balance or withdrawal already requested'; END IF;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(me,'Withdrawal requested','₹'||amt||' submitted for Sphere team review. No funds have been sent yet.');
 RETURN jsonb_build_object('ok',true,'requests',n,'amount',amt,'status','requested');
END $$;

CREATE OR REPLACE FUNCTION public.sp_editor_withdraw_cancel(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me uuid:=auth.uid(); w record;
BEGIN
 IF me IS NULL THEN RAISE EXCEPTION 'Login required'; END IF;
 SELECT * INTO w FROM public.sp_editor_withdrawals WHERE id=p_id AND editor_id=me FOR UPDATE;
 IF w.id IS NULL OR w.status<>'requested' THEN RAISE EXCEPTION 'Only your pending requests can be cancelled'; END IF;
 UPDATE public.sp_editor_withdrawals SET status='cancelled',reviewed_at=now() WHERE id=w.id;
 RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.sp_admin_withdraw_queue()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT public.sp_core_has_role('ADMIN') THEN RAISE EXCEPTION 'Admins only'; END IF;
 RETURN jsonb_build_object(
 'banks',coalesce((SELECT jsonb_agg(v) FROM (
   SELECT b.editor_id,b.holder,b.ifsc,b.last4,b.status,b.route_account_id,b.updated_at,p.full_name editor
   FROM public.sp_editor_bank_links b JOIN public.profiles p ON p.id=b.editor_id
   ORDER BY CASE WHEN b.status='pending' THEN 0 ELSE 1 END,b.updated_at DESC LIMIT 80
 ) v),'[]'::jsonb),
 'withdrawals',coalesce((SELECT jsonb_agg(v) FROM (
   SELECT w.id,w.job_id,w.editor_id,w.amount,w.status,w.bank_holder,w.bank_ifsc,w.bank_last4,
     w.reason,w.reference,w.requested_at,w.reviewed_at,p.full_name editor,j.title
   FROM public.sp_editor_withdrawals w JOIN public.profiles p ON p.id=w.editor_id JOIN public.sp_jobs j ON j.id=w.job_id
   ORDER BY CASE WHEN w.status='requested' THEN 0 WHEN w.status='approved' THEN 1 ELSE 2 END,w.requested_at DESC LIMIT 120
 ) v),'[]'::jsonb));
END $$;

CREATE OR REPLACE FUNCTION public.sp_admin_bank_review(p_editor uuid,p_approve boolean,p_route text,p_reason text,p_pin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE b record; linkid text:=nullif(btrim(coalesce(p_route,'')),''); r text:=btrim(coalesce(p_reason,''));
BEGIN
 IF NOT public.sp_core_has_role('ADMIN') THEN RAISE EXCEPTION 'Admins only'; END IF;
 PERFORM public.sp_admin_check_pin(p_pin:=p_pin);
 SELECT * INTO b FROM public.sp_editor_bank_links WHERE editor_id=p_editor FOR UPDATE;
 IF b.editor_id IS NULL OR b.status<>'pending' THEN RAISE EXCEPTION 'No pending bank setup request'; END IF;
 IF p_approve THEN
   IF linkid IS NOT NULL AND linkid !~ '^acc_[A-Za-z0-9]{8,}$' THEN RAISE EXCEPTION 'Invalid Razorpay Route account ID'; END IF;
   UPDATE public.sp_editor_bank_links SET status='verified',route_account_id=linkid,verified_at=now(),verified_by=auth.uid(),updated_at=now() WHERE editor_id=p_editor;
   UPDATE public.profiles SET razorpay_account_id=linkid WHERE id=p_editor;
 ELSE
   IF length(r)<5 THEN RAISE EXCEPTION 'Explain why bank verification failed'; END IF;
   UPDATE public.sp_editor_bank_links SET status='rejected',verified_by=auth.uid(),verified_at=now(),updated_at=now() WHERE editor_id=p_editor;
 END IF;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(p_editor,
  CASE WHEN p_approve THEN 'Bank details verified ✅' ELSE 'Bank setup needs attention' END,
  CASE WHEN p_approve THEN 'Your bank setup is verified for manual withdrawals. Automatic Route payouts require a linked account.'
       ELSE left(r,180) END);
 RETURN jsonb_build_object('ok',true,'verified',p_approve);
END $$;

CREATE OR REPLACE FUNCTION public.sp_admin_withdraw_action(p_id uuid,p_action text,p_reference text,p_reason text,p_pin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE w record; j record; bank record; ref text:=btrim(coalesce(p_reference,'')); why text:=btrim(coalesce(p_reason,''));
BEGIN
 IF NOT public.sp_core_has_role('ADMIN') THEN RAISE EXCEPTION 'Admins only'; END IF;
 PERFORM public.sp_admin_check_pin(p_pin:=p_pin);
 SELECT * INTO w FROM public.sp_editor_withdrawals WHERE id=p_id FOR UPDATE;
 IF w.id IS NULL THEN RAISE EXCEPTION 'Withdrawal not found'; END IF;
 SELECT * INTO j FROM public.sp_jobs WHERE id=w.job_id FOR UPDATE;
 SELECT * INTO bank FROM public.sp_editor_bank_links WHERE editor_id=w.editor_id FOR SHARE;
 IF p_action='reject' THEN
   IF w.status<>'requested' OR length(why)<5 THEN RAISE EXCEPTION 'Pending request and rejection reason required'; END IF;
   UPDATE public.sp_editor_withdrawals SET status='rejected',reason=left(why,300),reviewed_by=auth.uid(),reviewed_at=now() WHERE id=w.id;
 ELSIF p_action='approve' THEN
   IF w.status<>'requested' THEN RAISE EXCEPTION 'Request is no longer pending'; END IF;
   IF bank.status<>'verified' OR bank.version IS DISTINCT FROM w.bank_version THEN RAISE EXCEPTION 'Bank verification has changed'; END IF;
   IF j.status NOT IN ('approved','closed') OR j.payout_status<>'manual' OR round(coalesce(j.editor_amount,0),2)<>w.amount THEN RAISE EXCEPTION 'Job is not available for payout'; END IF;
   UPDATE public.sp_editor_withdrawals SET status='approved',reviewed_by=auth.uid(),reviewed_at=now() WHERE id=w.id;
 ELSIF p_action='paid' THEN
   IF w.status<>'approved' THEN RAISE EXCEPTION 'Approve request first; do not mark paid twice'; END IF;
   IF bank.status<>'verified' OR bank.version IS DISTINCT FROM w.bank_version THEN RAISE EXCEPTION 'Bank account changed'; END IF;
   IF j.status NOT IN ('approved','closed') OR j.payout_status<>'manual' OR round(coalesce(j.editor_amount,0),2)<>w.amount THEN RAISE EXCEPTION 'Job is not payable'; END IF;
   IF ref !~ '^[A-Za-z0-9/_-]{6,80}$' THEN RAISE EXCEPTION 'Enter a real bank/UPI transaction reference (UTR)'; END IF;
   UPDATE public.sp_editor_withdrawals SET status='paid',reference=ref,paid_at=now(),reviewed_by=auth.uid(),reviewed_at=now() WHERE id=w.id;
   UPDATE public.sp_jobs SET payout_status='paid-manually',razorpay_transfer_id=ref WHERE id=w.job_id AND payout_status='manual';
 ELSE RAISE EXCEPTION 'Unknown withdrawal action'; END IF;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(w.editor_id,
  CASE p_action WHEN 'approve' THEN 'Withdrawal approved' WHEN 'paid' THEN 'Withdrawal marked paid' ELSE 'Withdrawal request rejected' END,
  CASE p_action WHEN 'approve' THEN '₹'||w.amount||' approved. Sphere team will send payment after verification.'
                WHEN 'paid' THEN '₹'||w.amount||' marked paid. Bank transfer reference: '||ref
                ELSE left(why,180) END);
 RETURN jsonb_build_object('ok',true,'status',CASE WHEN p_action='paid' THEN 'paid' WHEN p_action='approve' THEN 'approved' ELSE 'rejected' END);
END $$;

-- Existing app's manual payout shortcut must not race approved withdrawal requests.
CREATE OR REPLACE FUNCTION public.sp_editor_withdraw_manual_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF current_user IN ('authenticated','anon')
 AND NEW.payout_status IS DISTINCT FROM OLD.payout_status
 AND EXISTS(SELECT 1 FROM public.sp_editor_withdrawals WHERE job_id=OLD.id AND status IN ('requested','approved')) THEN
  RAISE EXCEPTION 'This job has a withdrawal request; use Admin Payments > Withdrawals';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS a5_sp_editor_withdraw_manual_guard ON public.sp_jobs;
CREATE TRIGGER a5_sp_editor_withdraw_manual_guard BEFORE UPDATE OF payout_status ON public.sp_jobs FOR EACH ROW EXECUTE FUNCTION public.sp_editor_withdraw_manual_guard();

REVOKE ALL ON FUNCTION public.sp_editor_bank_submit(text,text,text),public.sp_editor_wallet(),public.sp_editor_withdraw_request(),public.sp_editor_withdraw_cancel(uuid),
 public.sp_admin_withdraw_queue(),public.sp_admin_bank_review(uuid,boolean,text,text,text),public.sp_admin_withdraw_action(uuid,text,text,text,text),
 public.sp_editor_withdraw_manual_guard() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sp_editor_bank_submit(text,text,text),public.sp_editor_wallet(),public.sp_editor_withdraw_request(),public.sp_editor_withdraw_cancel(uuid),
 public.sp_admin_withdraw_queue(),public.sp_admin_bank_review(uuid,boolean,text,text,text),public.sp_admin_withdraw_action(uuid,text,text,text,text)
 TO authenticated;
COMMIT;

-- ===== ORIGINAL FILE: supabase/migrations/058_editor_upi_qr_optional_bank_withdrawals.sql =====

BEGIN;

-- UPI/manual payee setup, with bank details optional. Never store full bank number or UPI PIN.
ALTER TABLE public.sp_editor_bank_links
  ADD COLUMN IF NOT EXISTS payout_method text NOT NULL DEFAULT 'bank',
  ADD COLUMN IF NOT EXISTS upi_id text,
  ADD COLUMN IF NOT EXISTS upi_phone text,
  ADD COLUMN IF NOT EXISTS upi_qr_path text;
ALTER TABLE public.sp_editor_bank_links ALTER COLUMN holder DROP NOT NULL;
ALTER TABLE public.sp_editor_bank_links ALTER COLUMN ifsc DROP NOT NULL;
ALTER TABLE public.sp_editor_bank_links ALTER COLUMN last4 DROP NOT NULL;
ALTER TABLE public.sp_editor_bank_links DROP CONSTRAINT IF EXISTS sp_editor_bank_links_holder_check;
ALTER TABLE public.sp_editor_bank_links DROP CONSTRAINT IF EXISTS sp_editor_bank_links_ifsc_check;
ALTER TABLE public.sp_editor_bank_links DROP CONSTRAINT IF EXISTS sp_editor_bank_links_last4_check;
ALTER TABLE public.sp_editor_bank_links DROP CONSTRAINT IF EXISTS sp_editor_bank_links_payout_method_check;
ALTER TABLE public.sp_editor_bank_links ADD CONSTRAINT sp_editor_bank_links_payout_method_check
  CHECK (
    payout_method IN ('upi','bank') AND
    (holder IS NULL OR (length(holder) BETWEEN 3 AND 100)) AND
    (ifsc IS NULL OR ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$') AND
    (last4 IS NULL OR last4 ~ '^[0-9]{4}$') AND
    ((holder IS NULL AND ifsc IS NULL AND last4 IS NULL) OR
     (holder IS NOT NULL AND ifsc IS NOT NULL AND last4 IS NOT NULL)) AND
    (upi_id IS NULL OR upi_id ~ '^[A-Za-z0-9._-]{2,100}@[A-Za-z][A-Za-z0-9.-]{1,64}$') AND
    (upi_phone IS NULL OR upi_phone ~ '^[6-9][0-9]{9}$') AND
    (upi_qr_path IS NULL OR length(upi_qr_path) <= 260) AND
    (payout_method <> 'bank' OR holder IS NOT NULL) AND
    (payout_method <> 'upi' OR upi_id IS NOT NULL OR upi_phone IS NOT NULL OR upi_qr_path IS NOT NULL)
  );

ALTER TABLE public.sp_editor_withdrawals
 ADD COLUMN IF NOT EXISTS payout_method text NOT NULL DEFAULT 'bank',
 ADD COLUMN IF NOT EXISTS upi_id text,
 ADD COLUMN IF NOT EXISTS upi_phone text,
 ADD COLUMN IF NOT EXISTS upi_qr_path text;
ALTER TABLE public.sp_editor_withdrawals ALTER COLUMN bank_holder DROP NOT NULL;
ALTER TABLE public.sp_editor_withdrawals ALTER COLUMN bank_ifsc DROP NOT NULL;
ALTER TABLE public.sp_editor_withdrawals ALTER COLUMN bank_last4 DROP NOT NULL;
ALTER TABLE public.sp_editor_withdrawals DROP CONSTRAINT IF EXISTS sp_editor_withdrawals_payout_method_check;
ALTER TABLE public.sp_editor_withdrawals ADD CONSTRAINT sp_editor_withdrawals_payout_method_check CHECK (payout_method IN ('upi','bank'));

-- QR proof must only be readable by the owner or authorized Sphere admins.
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 VALUES('sphere-payout-qr','sphere-payout-qr',false,2097152,ARRAY['image/png','image/jpeg','image/webp'])
 ON CONFLICT(id) DO UPDATE SET public=false,file_size_limit=2097152,allowed_mime_types=ARRAY['image/png','image/jpeg','image/webp'];
DROP POLICY IF EXISTS sp_payout_qr_insert ON storage.objects;
CREATE POLICY sp_payout_qr_insert ON storage.objects AS PERMISSIVE FOR INSERT TO authenticated
 WITH CHECK (bucket_id='sphere-payout-qr'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::text
  AND public.sp_core_has_role('EDITOR'));
DROP POLICY IF EXISTS sp_payout_qr_read ON storage.objects;
CREATE POLICY sp_payout_qr_read ON storage.objects AS PERMISSIVE FOR SELECT TO authenticated
 USING (bucket_id='sphere-payout-qr'
  AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR public.sp_core_has_role('ADMIN')));
DROP POLICY IF EXISTS sp_payout_qr_delete ON storage.objects;
CREATE POLICY sp_payout_qr_delete ON storage.objects AS PERMISSIVE FOR DELETE TO authenticated
 USING (bucket_id='sphere-payout-qr' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- No direct edits to payout destinations, approval statuses, or withdrawal history.
REVOKE INSERT,UPDATE,DELETE ON public.sp_editor_bank_links FROM anon,authenticated;
REVOKE INSERT,UPDATE,DELETE ON public.sp_editor_withdrawals FROM anon,authenticated;

CREATE OR REPLACE FUNCTION public.sp_editor_payout_submit(
 p_method text, p_upi_id text, p_upi_phone text, p_qr_path text,
 p_holder text DEFAULT NULL, p_ifsc text DEFAULT NULL, p_last4 text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me uuid:=auth.uid(); meth text:=lower(btrim(coalesce(p_method,'')));
 u text:=nullif(lower(btrim(coalesce(p_upi_id,''))),'');
 ph text:=nullif(btrim(coalesce(p_upi_phone,'')),'');
 qr text:=nullif(btrim(coalesce(p_qr_path,'')),'');
 h text:=nullif(btrim(coalesce(p_holder,'')),'');
 bankcode text:=nullif(upper(btrim(coalesce(p_ifsc,''))),'');
 digits text:=nullif(btrim(coalesce(p_last4,'')),'');
 v uuid:=gen_random_uuid();
BEGIN
 IF me IS NULL OR NOT public.sp_core_has_role('EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 IF meth NOT IN ('upi','bank') THEN RAISE EXCEPTION 'Choose UPI or Bank'; END IF;
 IF h IS NOT NULL OR bankcode IS NOT NULL OR digits IS NOT NULL THEN
  IF h IS NULL OR bankcode IS NULL OR digits IS NULL THEN RAISE EXCEPTION 'For optional bank setup, enter holder name, IFSC and last 4 digits together'; END IF;
  IF length(h)<3 OR length(h)>100 OR h !~ '^[a-zA-Z .''-]+$' THEN RAISE EXCEPTION 'Enter valid bank holder name'; END IF;
  IF bankcode !~ '^[A-Z]{4}0[A-Z0-9]{6}$' OR digits !~ '^[0-9]{4}$' THEN RAISE EXCEPTION 'Invalid bank IFSC or last four digits'; END IF;
 END IF;
 IF meth='bank' AND h IS NULL THEN RAISE EXCEPTION 'Enter bank details or choose UPI'; END IF;
 IF u IS NOT NULL AND u !~ '^[a-z0-9._-]{2,100}@[a-z][a-z0-9.-]{1,64}$' THEN RAISE EXCEPTION 'Invalid UPI ID'; END IF;
 IF ph IS NOT NULL AND ph !~ '^[6-9][0-9]{9}$' THEN RAISE EXCEPTION 'Enter a valid 10-digit UPI mobile number'; END IF;
 IF qr IS NOT NULL THEN
  IF length(qr)>260 OR qr !~ ('^'||me::text||'/[0-9a-zA-Z_.-]+[.](png|jpg|jpeg|webp)$')
    OR NOT EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='sphere-payout-qr' AND name=qr)
  THEN RAISE EXCEPTION 'Upload a valid UPI QR in your own account'; END IF;
 END IF;
 IF meth='upi' AND u IS NULL AND ph IS NULL AND qr IS NULL THEN RAISE EXCEPTION 'Add a UPI QR, UPI ID or UPI mobile number'; END IF;
 PERFORM 1 FROM public.sp_editor_bank_links WHERE editor_id=me FOR UPDATE;
 IF EXISTS(SELECT 1 FROM public.sp_editor_withdrawals WHERE editor_id=me AND status IN ('requested','approved')) THEN
  RAISE EXCEPTION 'Finish or cancel existing withdrawal requests before changing payout details';
 END IF;
 INSERT INTO public.sp_editor_bank_links(editor_id,holder,ifsc,last4,payout_method,upi_id,upi_phone,upi_qr_path,status,version,updated_at)
 VALUES(me,h,bankcode,digits,meth,u,ph,qr,'pending',v,now())
 ON CONFLICT(editor_id) DO UPDATE SET holder=excluded.holder,ifsc=excluded.ifsc,last4=excluded.last4,
 payout_method=excluded.payout_method,upi_id=excluded.upi_id,upi_phone=excluded.upi_phone,upi_qr_path=excluded.upi_qr_path,
 status='pending',version=excluded.version,route_account_id=NULL,verified_by=NULL,verified_at=NULL,updated_at=now();
 UPDATE public.profiles SET razorpay_account_id=NULL WHERE id=me;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(me,'Payout setup submitted','Sphere team will review your '||upper(meth)||' payout details before withdrawals are enabled.');
 RETURN jsonb_build_object('ok',true,'status','pending','method',meth);
END $$;
REVOKE ALL ON FUNCTION public.sp_editor_payout_submit(text,text,text,text,text,text,text) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.sp_editor_payout_submit(text,text,text,text,text,text,text) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.sp_editor_wallet()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE me uuid:=auth.uid(); b jsonb; earned numeric; work_pending numeric; available numeric; awaiting numeric; paid numeric;
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=me AND upper(btrim(role))='EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 SELECT to_jsonb(l)-'editor_id'-'version'-'verified_by' INTO b FROM public.sp_editor_bank_links l WHERE editor_id=me;
 SELECT
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('in-progress','delivered') AND j.payment_status='escrow-held' THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status='manual'
   AND NOT EXISTS(SELECT 1 FROM public.sp_editor_withdrawals w WHERE w.job_id=j.id AND w.status IN ('requested','approved','paid'))
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status='manual'
   AND EXISTS(SELECT 1 FROM public.sp_editor_withdrawals w WHERE w.job_id=j.id AND w.status IN ('requested','approved'))
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0),
 coalesce(sum(CASE WHEN j.status IN ('approved','closed') AND j.payout_status IN ('released','paid-manually','paid','transferred')
   THEN greatest(coalesce(j.editor_amount,0),0) ELSE 0 END),0)
 INTO earned,work_pending,available,awaiting,paid
 FROM public.sp_jobs j WHERE j.assigned_editor=me;
 RETURN jsonb_build_object(
  'total_earned',earned,'pending_work',work_pending,'available',available,'requested',awaiting,
  'paid_or_released',paid,'bank',b,
  'history',coalesce((SELECT jsonb_agg(x) FROM (
    SELECT w.id,w.job_id,j.title,w.amount,w.status,w.bank_last4,w.bank_ifsc,w.payout_method,w.upi_id,w.upi_phone,w.upi_qr_path,w.reference,w.reason,w.requested_at,w.reviewed_at,w.paid_at
    FROM public.sp_editor_withdrawals w JOIN public.sp_jobs j ON j.id=w.job_id
    WHERE w.editor_id=me ORDER BY w.requested_at DESC LIMIT 40
  ) x),'[]'::jsonb)
 );
END $function$
;
CREATE OR REPLACE FUNCTION public.sp_admin_withdraw_queue()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
 IF NOT public.sp_core_has_role('ADMIN') THEN RAISE EXCEPTION 'Admins only'; END IF;
 RETURN jsonb_build_object(
 'banks',coalesce((SELECT jsonb_agg(v) FROM (
   SELECT b.editor_id,b.holder,b.ifsc,b.last4,b.payout_method,b.upi_id,b.upi_phone,b.upi_qr_path,b.status,b.route_account_id,b.updated_at,p.full_name editor
   FROM public.sp_editor_bank_links b JOIN public.profiles p ON p.id=b.editor_id
   ORDER BY CASE WHEN b.status='pending' THEN 0 ELSE 1 END,b.updated_at DESC LIMIT 80
 ) v),'[]'::jsonb),
 'withdrawals',coalesce((SELECT jsonb_agg(v) FROM (
   SELECT w.id,w.job_id,w.editor_id,w.amount,w.status,w.bank_holder,w.bank_ifsc,w.bank_last4,w.payout_method,w.upi_id,w.upi_phone,w.upi_qr_path,
     w.reason,w.reference,w.requested_at,w.reviewed_at,p.full_name editor,j.title
   FROM public.sp_editor_withdrawals w JOIN public.profiles p ON p.id=w.editor_id JOIN public.sp_jobs j ON j.id=w.job_id
   ORDER BY CASE WHEN w.status='requested' THEN 0 WHEN w.status='approved' THEN 1 ELSE 2 END,w.requested_at DESC LIMIT 120
 ) v),'[]'::jsonb));
END $function$
;
CREATE OR REPLACE FUNCTION public.sp_editor_withdraw_request()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE me uuid:=auth.uid(); b record; j record; n integer:=0; amt numeric:=0; a numeric;
BEGIN
 IF me IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=me AND upper(btrim(role))='EDITOR') THEN RAISE EXCEPTION 'Editor login required'; END IF;
 SELECT * INTO b FROM public.sp_editor_bank_links WHERE editor_id=me FOR SHARE;
 IF b.editor_id IS NULL OR b.status<>'verified' THEN RAISE EXCEPTION 'Please verify your bank account first'; END IF;
 FOR j IN SELECT * FROM public.sp_jobs WHERE assigned_editor=me AND status IN ('approved','closed') AND payout_status='manual' ORDER BY id FOR UPDATE LOOP
  a:=round(greatest(coalesce(j.editor_amount,0),0),2);
  IF a>0 AND NOT EXISTS(SELECT 1 FROM public.sp_editor_withdrawals WHERE job_id=j.id AND status IN ('requested','approved','paid')) THEN
   INSERT INTO public.sp_editor_withdrawals(job_id,editor_id,amount,bank_version,bank_last4,bank_ifsc,bank_holder,payout_method,upi_id,upi_phone,upi_qr_path)
   VALUES(j.id,me,a,b.version,b.last4,b.ifsc,b.holder,b.payout_method,b.upi_id,b.upi_phone,b.upi_qr_path) ON CONFLICT DO NOTHING;
   IF FOUND THEN n:=n+1;amt:=amt+a; END IF;
  END IF;
 END LOOP;
 IF n=0 THEN RAISE EXCEPTION 'No available balance or withdrawal already requested'; END IF;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(me,'Withdrawal requested','₹'||amt||' submitted for Sphere team review. No funds have been sent yet.');
 RETURN jsonb_build_object('ok',true,'requests',n,'amount',amt,'status','requested');
END $function$
;

-- Legacy bank-only interface remains supported for existing clients; new UI uses sp_editor_payout_submit.
COMMIT;


-- ===== BATCH 2: MIGRATIONS 059–060 =====

-- ===== ORIGINAL FILE: supabase/migrations/059_editor_upi_admin_verification_guard.sql =====
CREATE OR REPLACE FUNCTION public.sp_admin_bank_review(p_editor uuid, p_approve boolean, p_route text, p_reason text, p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b record; linkid text:=nullif(btrim(coalesce(p_route,'')),''); r text:=btrim(coalesce(p_reason,''));
BEGIN
 IF NOT public.sp_core_has_role('ADMIN') THEN RAISE EXCEPTION 'Admins only'; END IF;
 PERFORM public.sp_admin_check_pin(p_pin:=p_pin);
 SELECT * INTO b FROM public.sp_editor_bank_links WHERE editor_id=p_editor FOR UPDATE;
 IF b.editor_id IS NULL OR b.status<>'pending' THEN RAISE EXCEPTION 'No pending bank setup request'; END IF;
 IF p_approve THEN
   IF b.payout_method='upi' AND linkid IS NOT NULL THEN RAISE EXCEPTION 'UPI QR/ID is a manual payout method; do not attach a Razorpay Route account'; END IF;
   IF linkid IS NOT NULL AND linkid !~ '^acc_[A-Za-z0-9]{8,}$' THEN RAISE EXCEPTION 'Invalid Razorpay Route account ID'; END IF;
   UPDATE public.sp_editor_bank_links SET status='verified',route_account_id=linkid,verified_at=now(),verified_by=auth.uid(),updated_at=now() WHERE editor_id=p_editor;
   UPDATE public.profiles SET razorpay_account_id=linkid WHERE id=p_editor;
 ELSE
   IF length(r)<5 THEN RAISE EXCEPTION 'Explain why bank verification failed'; END IF;
   UPDATE public.sp_editor_bank_links SET status='rejected',verified_by=auth.uid(),verified_at=now(),updated_at=now() WHERE editor_id=p_editor;
 END IF;
 INSERT INTO public.sp_notifications(user_id,title,body) VALUES(p_editor,
  CASE WHEN p_approve THEN 'Payout destination reviewed ✅' ELSE 'Payout setup needs attention' END,
  CASE WHEN p_approve THEN 'Your verified payout method can receive manually approved withdrawals. Automatic Route payouts need separate linked-account setup.'
       ELSE left(r,180) END);
 RETURN jsonb_build_object('ok',true,'verified',p_approve);
END $function$
;

-- ===== ORIGINAL FILE: supabase/migrations/060_free_editor_profile_updates.sql =====
-- Sphere 060: verified editors may update their own profile details for free.
-- Keep admin-only verification and fee approval protections unchanged.
begin;
create or replace function sphere_private.sp_editor_details_lock() returns trigger
language plpgsql set search_path = public as $$
begin
  -- Profile details are editable by their owner under existing RLS policies.
  -- Verification status, fee state, and admin-only fields remain guarded elsewhere.
  return new;
end $$;
insert into public.sp_schema_versions(version,name)
values ('060','Free editor profile updates; no repeat verification fee')
on conflict(version) do update set applied_at=now();
commit;


-- ===== BATCH 2: MIGRATION 062 =====

-- ===== ORIGINAL FILE: supabase/migrations/062_automatic_180_day_retention_cleanup.sql =====
-- Sphere automatic retention cleanup.
-- Project rows, chats, disputes, payment/payout/ledger/webhook records are deliberately retained.
-- Only project media for old terminal jobs and low-value ephemeral rows are eligible.

create or replace function public.sp_cleanup_due_media()
returns table(id uuid, job_id uuid, storage_path text, bucket_id text, file_kind text)
language sql stable security definer set search_path = public
as $$
  with eligible_jobs as (
    select j.id
    from public.sp_jobs j
    where j.status in ('approved','closed','cancelled','refunded','expired')
      and (j.payment_status is null or j.payment_status in ('released','refunded','cancelled','failed'))
      and greatest(j.created_at, coalesce(j.released_at,j.created_at), coalesce(j.final_submitted_at,j.created_at)) < now() - interval '180 days'
      and not exists (select 1 from public.sp_disputes d where d.job_id=j.id)
      and not exists (select 1 from public.sp_refunds r where r.job_id=j.id)
  ),
  project_previews as (
    select f.id, f.job_id, f.storage_path, 'sphere-project'::text as bucket_id, f.kind as file_kind
    from public.sp_project_files f join eligible_jobs j on j.id=f.job_id
    where f.kind='preview' and f.source='upload' and f.status='ready' and f.storage_path is not null
  ),
  raw_uploads as (
    select null::uuid as id, j.id as job_id, item.value->>'path' as storage_path,
           'sphere-raw'::text as bucket_id, coalesce(item.value->>'kind','raw') as file_kind
    from eligible_jobs j join public.sp_jobs source_job on source_job.id=j.id
    cross join lateral jsonb_array_elements(
      case when jsonb_typeof(source_job.raw_files)='array' then source_job.raw_files else '[]'::jsonb end
    ) as item(value)
    where coalesce(item.value->>'path','') <> ''
  )
  select * from project_previews union all select * from raw_uploads limit 500;
$$;

create or replace function public.sp_cleanup_mark_media(p_project_file_ids uuid[], p_raw_files jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_project_count integer := 0;
  v_raw_count integer := 0;
  v_item jsonb;
  v_job_id uuid;
  v_path text;
begin
  update public.sp_project_files
    set status='removed',
        note=coalesce(nullif(note,'' ) || ' · ','') || 'Auto-deleted after 180 days; project metadata retained',
        updated_at=now()
  where id=any(coalesce(p_project_file_ids,'{}'::uuid[])) and status='ready';
  get diagnostics v_project_count = row_count;

  for v_item in select value from jsonb_array_elements(coalesce(p_raw_files,'[]'::jsonb))
  loop
    begin
      v_job_id := (v_item->>'job_id')::uuid;
      v_path := v_item->>'path';
    exception when others then
      continue;
    end;
    if v_path is null or v_path='' then continue; end if;

    update public.sp_jobs j
      set raw_files=coalesce((
        select jsonb_agg(x.value order by x.ordinality)
        from jsonb_array_elements(
          case when jsonb_typeof(j.raw_files)='array' then j.raw_files else '[]'::jsonb end
        ) with ordinality as x(value,ordinality)
        where x.value->>'path' is distinct from v_path
      ),'[]'::jsonb)
    where j.id=v_job_id
      and j.status in ('approved','closed','cancelled','refunded','expired')
      and (j.payment_status is null or j.payment_status in ('released','refunded','cancelled','failed'))
      and greatest(j.created_at,coalesce(j.released_at,j.created_at),coalesce(j.final_submitted_at,j.created_at)) < now()-interval '180 days'
      and not exists (select 1 from public.sp_disputes d where d.job_id=j.id)
      and not exists (select 1 from public.sp_refunds r where r.job_id=j.id)
      and exists (
        select 1 from jsonb_array_elements(
          case when jsonb_typeof(j.raw_files)='array' then j.raw_files else '[]'::jsonb end
        ) x(value) where x.value->>'path'=v_path
      );
    if found then v_raw_count:=v_raw_count+1; end if;
  end loop;

  return jsonb_build_object('project_files_marked_removed',v_project_count,'raw_file_refs_removed',v_raw_count);
end;
$$;

create or replace function public.sp_cleanup_ephemeral_data()
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_drafts integer:=0;
  v_notifications integer:=0;
  v_ai_usage integer:=0;
  v_client_errors integer:=0;
  v_wa_codes integer:=0;
begin
  with doomed as (select id from public.sp_job_drafts where updated_at<now()-interval '30 days' order by updated_at limit 5000)
  delete from public.sp_job_drafts d using doomed x where d.id=x.id;
  get diagnostics v_drafts=row_count;

  with doomed as (
    select id from public.sp_notifications
    where is_read is true and coalesce(important,false) is false and created_at<now()-interval '90 days'
    order by created_at limit 5000
  )
  delete from public.sp_notifications n using doomed x where n.id=x.id;
  get diagnostics v_notifications=row_count;

  with doomed as (select user_id,day from public.sp_ai_usage where day<current_date-90 order by day limit 5000)
  delete from public.sp_ai_usage a using doomed x where a.user_id=x.user_id and a.day=x.day;
  get diagnostics v_ai_usage=row_count;

  with doomed as (select id from public.sp_client_errors where at<now()-interval '30 days' order by at limit 5000)
  delete from public.sp_client_errors e using doomed x where e.id=x.id;
  get diagnostics v_client_errors=row_count;

  with doomed as (select id from public.sp_wa_verify_codes where expires_at<now()-interval '7 days' order by expires_at limit 5000)
  delete from public.sp_wa_verify_codes c using doomed x where c.id=x.id;
  get diagnostics v_wa_codes=row_count;

  return jsonb_build_object(
    'drafts_deleted',v_drafts,'read_notifications_deleted',v_notifications,
    'ai_usage_rows_deleted',v_ai_usage,'client_error_rows_deleted',v_client_errors,
    'expired_verification_codes_deleted',v_wa_codes
  );
end;
$$;

revoke all on function public.sp_cleanup_due_media() from public,anon,authenticated;
revoke all on function public.sp_cleanup_mark_media(uuid[],jsonb) from public,anon,authenticated;
revoke all on function public.sp_cleanup_ephemeral_data() from public,anon,authenticated;
grant execute on function public.sp_cleanup_due_media() to service_role;
grant execute on function public.sp_cleanup_mark_media(uuid[],jsonb) to service_role;
grant execute on function public.sp_cleanup_ephemeral_data() to service_role;

create or replace function sphere_private.sp_cleanup_kick()
returns void
language plpgsql security definer set search_path = public
as $$
declare s text;
begin
  select trigger_secret into s from sphere_private.push_config where id=1;
  if coalesce(s,'')='' then return; end if;
  perform net.http_post(
    url:='https://mljifvndqzmpwzpdsisb.supabase.co/functions/v1/sphere-cleanup',
    body:=jsonb_build_object('requested_at',now()),
    headers:=jsonb_build_object('Content-Type','application/json','x-sphere-cleanup',s),
    timeout_milliseconds:=60000
  );
end;
$$;
