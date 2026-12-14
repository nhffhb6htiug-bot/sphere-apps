-- DRAFT PART 1: DO NOT APPLY YET
-- Generated from staging project abxrlvigoouwbunnurkc.
-- Contains 38 public table definitions only.
-- Simulation/disabled payment defaults are omitted, not replaced with guessed production values.
-- Constraint identifiers beginning with staging_ were normalized.
-- Review table dependencies, standalone indexes, RLS, policies, functions, triggers,
-- storage configuration, and production-only tables before applying.

CREATE TABLE public.profiles (

  id uuid NOT NULL,
  role text NOT NULL,
  full_name text NOT NULL,
  phone text DEFAULT ''::text NOT NULL,
  email text,
  skills text[] DEFAULT '{}'::text[],
  categories text[] DEFAULT '{}'::text[],
  experience_years integer,
  price_range text,
  sample_video_url text,
  verification_code text,
  is_verified boolean DEFAULT false NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  portfolio_url text,
  avatar_url text,
  verified_by uuid,
  verified_at timestamp with time zone,
  verification_note text,
  languages text[] DEFAULT '{}'::text[],
  bio text,
  availability text DEFAULT 'available'::text NOT NULL,
  verification_status text DEFAULT 'not_applied'::text,
  verification_fee_status text DEFAULT 'unpaid'::text,
  edit_device text,
  proof_video_url text,
  proof_video_at timestamp with time zone,
  proof_screenshot_path text,
  proof_screenshot_at timestamp with time zone,
  phone_verified_at timestamp with time zone,
  suspended boolean DEFAULT false NOT NULL,
  details_locked_at timestamp with time zone,
  CONSTRAINT profiles_availability_check CHECK (availability = ANY (ARRAY['available'::text, 'busy'::text, 'away'::text])),
  CONSTRAINT profiles_bio_check CHECK (char_length(bio) <= 300),
  CONSTRAINT profiles_edit_device_check CHECK (edit_device = ANY (ARRAY['mobile'::text, 'pc'::text, 'both'::text])),
  CONSTRAINT profiles_experience_years_check CHECK (experience_years >= 0 AND experience_years <= 50),
  CONSTRAINT profiles_full_name_check CHECK (char_length(full_name) >= 1 AND char_length(full_name) <= 100),
  CONSTRAINT profiles_pkey PRIMARY KEY (id),
  CONSTRAINT profiles_role_check CHECK (role = ANY (ARRAY['CLIENT'::text, 'EDITOR'::text, 'ADMIN'::text])),
  CONSTRAINT profiles_verification_status_check CHECK (verification_status = ANY (ARRAY['not_applied'::text, 'pending'::text, 'rejected'::text, 'approved'::text]))
);

CREATE TABLE public.sp_admin_audit (

  id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  at timestamp with time zone DEFAULT now() NOT NULL,
  actor_id uuid,
  action text NOT NULL,
  target_type text,
  target_id text,
  job_id uuid,
  user_id uuid,
  old_status text,
  new_status text,
  reason text,
  details jsonb,
  CONSTRAINT sp_admin_audit_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_admin_hidden_jobs (

  job_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_admin_hidden_jobs_pkey PRIMARY KEY (job_id)
);

CREATE TABLE public.sp_admin_pins (

  user_id uuid NOT NULL,
  pin_hash text NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_admin_pins_pkey PRIMARY KEY (user_id)
);

CREATE TABLE public.sp_applications (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  editor_id uuid NOT NULL,
  message text,
  bid_amount numeric,
  status text DEFAULT 'pending'::text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  delivery_days integer,
  updated_at timestamp with time zone,
  CONSTRAINT sp_applications_job_id_editor_id_key UNIQUE (job_id, editor_id),
  CONSTRAINT sp_applications_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_blocks (

  blocker_id uuid NOT NULL,
  blocked_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_blocks_check CHECK (blocker_id <> blocked_id),
  CONSTRAINT sp_blocks_pkey PRIMARY KEY (blocker_id, blocked_id)
);

CREATE TABLE public.sp_change_requests (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  requested_by uuid NOT NULL,
  details text NOT NULL,
  extra_price numeric NOT NULL,
  extra_hours integer NOT NULL,
  link text,
  file_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
  status text DEFAULT 'pending'::text NOT NULL,
  editor_note text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  decided_at timestamp with time zone,
  applied_at timestamp with time zone,
  CONSTRAINT sp_change_requests_extra_hours_check CHECK (extra_hours >= 0 AND extra_hours <= 72),
  CONSTRAINT sp_change_requests_extra_price_check CHECK (extra_price >= 0::numeric),
  CONSTRAINT sp_change_requests_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_chat_clears (

  user_id uuid NOT NULL,
  other_id uuid NOT NULL,
  cleared_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_chat_clears_pkey PRIMARY KEY (user_id, other_id)
);

CREATE TABLE public.sp_detail_requests (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  editor_id uuid NOT NULL,
  note text,
  status text DEFAULT 'pending'::text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  done_at timestamp with time zone,
  done_by uuid,
  CONSTRAINT sp_detail_requests_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_disputes (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  kind text DEFAULT 'dispute'::text NOT NULL,
  opened_by uuid NOT NULL,
  category text NOT NULL,
  details text NOT NULL,
  status text DEFAULT 'open'::text NOT NULL,
  decision_note text,
  decided_by uuid,
  decided_at timestamp with time zone,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_disputes_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_editor_offer_slots (

  editor_id uuid NOT NULL,
  slot integer NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_editor_offer_slots_pkey PRIMARY KEY (editor_id),
  CONSTRAINT sp_editor_offer_slots_slot_check CHECK (slot >= 1 AND slot <= 50),
  CONSTRAINT sp_editor_offer_slots_slot_key UNIQUE (slot)
);

CREATE TABLE public.sp_editor_offer_state (

  singleton boolean DEFAULT true NOT NULL,
  slots_claimed integer DEFAULT 0 NOT NULL,
  CONSTRAINT sp_editor_offer_state_pkey PRIMARY KEY (singleton),
  CONSTRAINT sp_editor_offer_state_singleton_check CHECK (singleton),
  CONSTRAINT sp_editor_offer_state_slots_claimed_check CHECK (slots_claimed >= 0 AND slots_claimed <= 50)
);

CREATE TABLE public.sp_editor_verification_outreach (

  editor_id uuid NOT NULL,
  messaged_at timestamp with time zone DEFAULT now() NOT NULL,
  messaged_by uuid,
  CONSTRAINT sp_editor_verification_outreach_pkey PRIMARY KEY (editor_id)
);

CREATE TABLE public.sp_extra_payments (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  client_id uuid NOT NULL,
  editor_id uuid,
  kind text NOT NULL,
  ref_id uuid,
  amount numeric DEFAULT 0 NOT NULL,
  status text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_extra_payments_amount_check CHECK (amount >= 0::numeric),
  CONSTRAINT sp_extra_payments_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_final_files (

  job_id uuid NOT NULL,
  preview_file_id uuid NOT NULL,
  preview_version integer NOT NULL,
  final_link text NOT NULL,
  note text,
  submitted_by uuid NOT NULL,
  submitted_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_final_files_pkey PRIMARY KEY (job_id)
);

CREATE TABLE public.sp_job_drafts (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  client_id uuid NOT NULL,
  data jsonb NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_job_drafts_data_check CHECK (jsonb_typeof(data) = 'object'::text),
  CONSTRAINT sp_job_drafts_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_jobs (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  client_id uuid NOT NULL,
  category text NOT NULL,
  description text,
  budget numeric,
  deadline date,
  files_link text,
  status text DEFAULT 'open'::text NOT NULL,
  assigned_editor uuid,
  proposed_amount numeric,
  proposed_by uuid,
  locked_amount numeric,
  payment_status text DEFAULT 'unpaid'::text,
  delivery_link text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  editor_amount numeric,
  platform_fee numeric,
  payout_status text,
  raw_files jsonb DEFAULT '[]'::jsonb NOT NULL,
  language text,
  title text,
  video_length text,
  video_format text,
  style_notes text,
  reference_links text,
  revisions_expected integer,
  ai_assisted boolean DEFAULT false NOT NULL,
  extra_requirements text,
  extra_amount numeric DEFAULT 0 NOT NULL,
  review_state text DEFAULT ''::text NOT NULL,
  final_submitted_at timestamp with time zone,
  decision_due_at timestamp with time zone,
  released_at timestamp with time zone,
  admin_flag text DEFAULT 'normal'::text NOT NULL,
  admin_note text,
  audience text DEFAULT 'all'::text NOT NULL,
  CONSTRAINT sp_jobs_budget_check CHECK (budget >= 0::numeric),
  CONSTRAINT sp_jobs_pkey PRIMARY KEY (id),
  CONSTRAINT sp_jobs_raw_files_check CHECK (jsonb_typeof(raw_files) = 'array'::text),
  CONSTRAINT sp_jobs_status_check CHECK (status = ANY (ARRAY['open'::text, 'negotiating'::text, 'payment-pending'::text, 'in-progress'::text, 'delivered'::text, 'approved'::text, 'closed'::text, 'refunded'::text]))
);

CREATE TABLE public.sp_messages (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  sender_id uuid NOT NULL,
  receiver_id uuid NOT NULL,
  text text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  delivered_at timestamp with time zone,
  read_at timestamp with time zone,
  media_path text,
  media_type text,
  media_name text,
  duration_sec integer,
  job_id uuid,
  mod_status text DEFAULT 'pending'::text,
  mod_reason text,
  reply_to uuid,
  CONSTRAINT sp_messages_check CHECK (sender_id <> receiver_id),
  CONSTRAINT sp_messages_pkey PRIMARY KEY (id),
  CONSTRAINT sp_messages_text_check CHECK (char_length(text) <= 2000)
);

CREATE TABLE public.sp_notifications (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  user_id uuid NOT NULL,
  title text NOT NULL,
  body text,
  is_read boolean DEFAULT false NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  read_at timestamp with time zone,
  category text,
  job_id uuid,
  link jsonb,
  audience text DEFAULT 'all'::text NOT NULL,
  important boolean DEFAULT false NOT NULL,
  sender_id uuid,
  dedupe_key text,
  push_status text NOT NULL,
  email_status text NOT NULL,
  CONSTRAINT sp_notifications_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_payments (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  client_id uuid NOT NULL,
  editor_id uuid,
  amount numeric DEFAULT 0 NOT NULL,
  currency text DEFAULT 'INR'::text NOT NULL,
  status text NOT NULL,
  provider text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_payments_amount_check CHECK (amount >= 0::numeric),
  CONSTRAINT sp_payments_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_phone_verifications (

  user_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_phone_verifications_pkey PRIMARY KEY (user_id)
);

CREATE TABLE public.sp_portfolio (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  editor_id uuid NOT NULL,
  title text NOT NULL,
  image_path text,
  video_url text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  category text NOT NULL,
  CONSTRAINT sp_portfolio_pkey PRIMARY KEY (id),
  CONSTRAINT sp_portfolio_title_check CHECK (char_length(title) >= 1 AND char_length(title) <= 80)
);

CREATE TABLE public.sp_presence (

  user_id uuid NOT NULL,
  last_seen_at timestamp with time zone,
  show_last_seen boolean DEFAULT false NOT NULL,
  CONSTRAINT sp_presence_pkey PRIMARY KEY (user_id)
);

CREATE TABLE public.sp_project_events (

  id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  job_id uuid NOT NULL,
  at timestamp with time zone DEFAULT now() NOT NULL,
  actor_id uuid,
  kind text NOT NULL,
  title text NOT NULL,
  details text,
  CONSTRAINT sp_project_events_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_project_extensions (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  requested_by uuid NOT NULL,
  hours integer NOT NULL,
  reason text,
  status text DEFAULT 'pending'::text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  decided_at timestamp with time zone,
  decided_by uuid,
  CONSTRAINT sp_project_extensions_hours_check CHECK (hours >= 1 AND hours <= 72),
  CONSTRAINT sp_project_extensions_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_project_files (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  uploaded_by uuid NOT NULL,
  kind text NOT NULL,
  source text NOT NULL,
  storage_path text,
  external_url text,
  file_name text,
  mime text,
  size_bytes bigint,
  duration_sec numeric,
  version integer NOT NULL,
  status text DEFAULT 'uploading'::text NOT NULL,
  note text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_project_files_job_id_kind_version_key UNIQUE (job_id, kind, version),
  CONSTRAINT sp_project_files_kind_check CHECK (kind = ANY (ARRAY['preview'::text, 'client_file'::text])),
  CONSTRAINT sp_project_files_pkey PRIMARY KEY (id),
  CONSTRAINT sp_project_files_source_check CHECK (source = ANY (ARRAY['upload'::text, 'link'::text])),
  CONSTRAINT sp_project_files_storage_path_key UNIQUE (storage_path)
);

CREATE TABLE public.sp_project_ratings (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  editor_id uuid NOT NULL,
  client_id uuid NOT NULL,
  score integer NOT NULL,
  feedback text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_project_ratings_job_id_key UNIQUE (job_id),
  CONSTRAINT sp_project_ratings_pkey PRIMARY KEY (id),
  CONSTRAINT sp_project_ratings_score_check CHECK (score >= '-3'::integer AND score <= 3)
);

CREATE TABLE public.sp_project_work (

  job_id uuid NOT NULL,
  client_id uuid NOT NULL,
  editor_id uuid NOT NULL,
  phase text DEFAULT 'active'::text NOT NULL,
  started_at timestamp with time zone DEFAULT now() NOT NULL,
  hours integer DEFAULT 24 NOT NULL,
  due_at timestamp with time zone DEFAULT (now() + '24:00:00'::interval) NOT NULL,
  original_due_at timestamp with time zone DEFAULT (now() + '24:00:00'::interval) NOT NULL,
  grace_hours integer DEFAULT 4 NOT NULL,
  extended_hours integer DEFAULT 0 NOT NULL,
  pending_extension_hours integer,
  preview_link text,
  preview_note text,
  preview_at timestamp with time zone,
  preview_approved_at timestamp with time zone,
  preview_on_time boolean,
  is_late boolean DEFAULT false NOT NULL,
  late_since timestamp with time zone,
  completed_at timestamp with time zone,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_project_work_pkey PRIMARY KEY (job_id)
);

CREATE TABLE public.sp_public_profiles (

  id uuid NOT NULL,
  role text NOT NULL,
  full_name text NOT NULL,
  categories text[],
  languages text[],
  skills text[],
  experience_years integer,
  price_range text,
  sample_video_url text,
  portfolio_url text,
  is_verified boolean NOT NULL,
  avatar_url text,
  bio text,
  availability text,
  edit_device text,
  CONSTRAINT sp_public_profiles_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_ratings (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  editor_id uuid NOT NULL,
  stars integer NOT NULL,
  CONSTRAINT sp_ratings_pkey PRIMARY KEY (id),
  CONSTRAINT sp_ratings_stars_check CHECK (stars >= 1 AND stars <= 5)
);

CREATE TABLE public.sp_refunds (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  dispute_id uuid,
  amount numeric DEFAULT 0 NOT NULL,
  kind text NOT NULL,
  status text NOT NULL,
  reason text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_refunds_amount_check CHECK (amount >= 0::numeric),
  CONSTRAINT sp_refunds_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_reports (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid,
  reporter_id uuid NOT NULL,
  against_id uuid,
  reason text NOT NULL,
  details text,
  status text DEFAULT 'open'::text NOT NULL,
  admin_note text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  resolved_at timestamp with time zone,
  chat_user_id uuid,
  CONSTRAINT sp_reports_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_revisions (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  job_id uuid NOT NULL,
  number integer NOT NULL,
  requested_by uuid NOT NULL,
  notes text NOT NULL,
  preview_version integer,
  is_paid boolean DEFAULT false NOT NULL,
  fee numeric DEFAULT 0 NOT NULL,
  status text NOT NULL,
  old_due_at timestamp with time zone,
  new_due_at timestamp with time zone,
  delivered_version integer,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  opened_at timestamp with time zone,
  delivered_at timestamp with time zone,
  CONSTRAINT sp_revisions_job_id_number_key UNIQUE (job_id, number),
  CONSTRAINT sp_revisions_pkey PRIMARY KEY (id)
);

CREATE TABLE public.sp_saved (

  user_id uuid NOT NULL,
  editor_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_saved_pkey PRIMARY KEY (user_id, editor_id)
);

CREATE TABLE public.sp_schema_versions (

  version text NOT NULL,
  name text,
  applied_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_schema_versions_pkey PRIMARY KEY (version)
);

CREATE TABLE public.sp_settings (

  key text NOT NULL,
  value text NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_by uuid,
  CONSTRAINT sp_settings_pkey PRIMARY KEY (key)
);

CREATE TABLE public.sp_settlements (

  job_id uuid NOT NULL,
  editor_id uuid NOT NULL,
  editor_base numeric DEFAULT 0 NOT NULL,
  bonus_awarded numeric DEFAULT 0 NOT NULL,
  late_deduction numeric DEFAULT 0 NOT NULL,
  net_adjustment numeric DEFAULT 0 NOT NULL,
  status text NOT NULL,
  computed_at timestamp with time zone DEFAULT now() NOT NULL,
  CONSTRAINT sp_settlements_pkey PRIMARY KEY (job_id)
);

CREATE TABLE public.sp_wa_verify_codes (

  id uuid DEFAULT gen_random_uuid() NOT NULL,
  editor_id uuid NOT NULL,
  code_hash text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  expires_at timestamp with time zone NOT NULL,
  revoked_at timestamp with time zone,
  used_at timestamp with time zone,
  used_by uuid,
  CONSTRAINT sp_wa_verify_codes_pkey PRIMARY KEY (id)
);

-- Foreign keys are added after all baseline tables exist.
ALTER TABLE public.profiles ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.sp_admin_hidden_jobs ADD CONSTRAINT sp_admin_hidden_jobs_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_admin_pins ADD CONSTRAINT sp_admin_pins_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_applications ADD CONSTRAINT sp_applications_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id);
ALTER TABLE public.sp_applications ADD CONSTRAINT sp_applications_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_blocks ADD CONSTRAINT sp_blocks_blocked_id_fkey FOREIGN KEY (blocked_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_blocks ADD CONSTRAINT sp_blocks_blocker_id_fkey FOREIGN KEY (blocker_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_change_requests ADD CONSTRAINT sp_change_requests_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_change_requests ADD CONSTRAINT sp_change_requests_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES profiles(id);
ALTER TABLE public.sp_chat_clears ADD CONSTRAINT sp_chat_clears_other_id_fkey FOREIGN KEY (other_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_chat_clears ADD CONSTRAINT sp_chat_clears_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_detail_requests ADD CONSTRAINT sp_detail_requests_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id);
ALTER TABLE public.sp_disputes ADD CONSTRAINT sp_disputes_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_disputes ADD CONSTRAINT sp_disputes_opened_by_fkey FOREIGN KEY (opened_by) REFERENCES profiles(id);
ALTER TABLE public.sp_editor_offer_slots ADD CONSTRAINT sp_editor_offer_slots_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_editor_verification_outreach ADD CONSTRAINT sp_editor_verification_outreach_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id);
ALTER TABLE public.sp_extra_payments ADD CONSTRAINT sp_extra_payments_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_final_files ADD CONSTRAINT sp_final_files_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_final_files ADD CONSTRAINT sp_final_files_preview_file_id_fkey FOREIGN KEY (preview_file_id) REFERENCES sp_project_files(id);
ALTER TABLE public.sp_final_files ADD CONSTRAINT sp_final_files_submitted_by_fkey FOREIGN KEY (submitted_by) REFERENCES profiles(id);
ALTER TABLE public.sp_job_drafts ADD CONSTRAINT sp_job_drafts_client_id_fkey FOREIGN KEY (client_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_jobs ADD CONSTRAINT sp_jobs_assigned_editor_fkey FOREIGN KEY (assigned_editor) REFERENCES profiles(id);
ALTER TABLE public.sp_jobs ADD CONSTRAINT sp_jobs_client_id_fkey FOREIGN KEY (client_id) REFERENCES profiles(id);
ALTER TABLE public.sp_messages ADD CONSTRAINT sp_messages_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_messages ADD CONSTRAINT sp_messages_receiver_id_fkey FOREIGN KEY (receiver_id) REFERENCES profiles(id);
ALTER TABLE public.sp_messages ADD CONSTRAINT sp_messages_reply_to_fkey FOREIGN KEY (reply_to) REFERENCES sp_messages(id);
ALTER TABLE public.sp_messages ADD CONSTRAINT sp_messages_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES profiles(id);
ALTER TABLE public.sp_notifications ADD CONSTRAINT sp_notifications_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_notifications ADD CONSTRAINT sp_notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id);
ALTER TABLE public.sp_payments ADD CONSTRAINT sp_payments_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_phone_verifications ADD CONSTRAINT sp_phone_verifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id);
ALTER TABLE public.sp_portfolio ADD CONSTRAINT sp_portfolio_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_presence ADD CONSTRAINT sp_presence_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_project_events ADD CONSTRAINT sp_project_events_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_project_extensions ADD CONSTRAINT sp_project_extensions_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_project_extensions ADD CONSTRAINT sp_project_extensions_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES profiles(id);
ALTER TABLE public.sp_project_files ADD CONSTRAINT sp_project_files_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_project_files ADD CONSTRAINT sp_project_files_uploaded_by_fkey FOREIGN KEY (uploaded_by) REFERENCES profiles(id);
ALTER TABLE public.sp_project_ratings ADD CONSTRAINT sp_project_ratings_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_project_work ADD CONSTRAINT sp_project_work_client_id_fkey FOREIGN KEY (client_id) REFERENCES profiles(id);
ALTER TABLE public.sp_project_work ADD CONSTRAINT sp_project_work_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id);
ALTER TABLE public.sp_project_work ADD CONSTRAINT sp_project_work_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_public_profiles ADD CONSTRAINT sp_public_profiles_id_fkey FOREIGN KEY (id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_ratings ADD CONSTRAINT sp_ratings_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id);
ALTER TABLE public.sp_refunds ADD CONSTRAINT sp_refunds_dispute_id_fkey FOREIGN KEY (dispute_id) REFERENCES sp_disputes(id);
ALTER TABLE public.sp_refunds ADD CONSTRAINT sp_refunds_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_reports ADD CONSTRAINT sp_reports_against_id_fkey FOREIGN KEY (against_id) REFERENCES profiles(id);
ALTER TABLE public.sp_reports ADD CONSTRAINT sp_reports_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_reports ADD CONSTRAINT sp_reports_reporter_id_fkey FOREIGN KEY (reporter_id) REFERENCES profiles(id);
ALTER TABLE public.sp_revisions ADD CONSTRAINT sp_revisions_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_revisions ADD CONSTRAINT sp_revisions_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES profiles(id);
ALTER TABLE public.sp_saved ADD CONSTRAINT sp_saved_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_saved ADD CONSTRAINT sp_saved_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_settlements ADD CONSTRAINT sp_settlements_job_id_fkey FOREIGN KEY (job_id) REFERENCES sp_jobs(id);
ALTER TABLE public.sp_wa_verify_codes ADD CONSTRAINT sp_wa_verify_codes_editor_id_fkey FOREIGN KEY (editor_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.sp_wa_verify_codes ADD CONSTRAINT sp_wa_verify_codes_used_by_fkey FOREIGN KEY (used_by) REFERENCES profiles(id) ON DELETE SET NULL;
