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
