begin;

-- Cover the 34 foreign keys identified by the live Supabase advisor.
create index if not exists idx_sp_applications_editor_fk on public.sp_applications(editor_id);
create index if not exists idx_sp_blocks_blocked_fk on public.sp_blocks(blocked_id);
create index if not exists idx_sp_change_requests_requested_by_fk on public.sp_change_requests(requested_by);
create index if not exists idx_sp_chat_clears_other_fk on public.sp_chat_clears(other_id);
create index if not exists idx_sp_detail_requests_editor_fk on public.sp_detail_requests(editor_id);
create index if not exists idx_sp_disputes_opened_by_fk on public.sp_disputes(opened_by);
create index if not exists idx_sp_extra_payments_job_fk on public.sp_extra_payments(job_id);
create index if not exists idx_sp_final_files_preview_fk on public.sp_final_files(preview_file_id);
create index if not exists idx_sp_final_files_submitted_by_fk on public.sp_final_files(submitted_by);
create index if not exists idx_sp_job_drafts_client_fk on public.sp_job_drafts(client_id);
create index if not exists idx_sp_jobs_assigned_editor_fk on public.sp_jobs(assigned_editor);
create index if not exists idx_sp_jobs_client_fk on public.sp_jobs(client_id);
create index if not exists idx_sp_messages_job_fk on public.sp_messages(job_id);
create index if not exists idx_sp_messages_receiver_fk on public.sp_messages(receiver_id);
create index if not exists idx_sp_messages_reply_to_fk on public.sp_messages(reply_to);
create index if not exists idx_sp_messages_sender_fk on public.sp_messages(sender_id);
create index if not exists idx_sp_notifications_job_fk on public.sp_notifications(job_id);
create index if not exists idx_sp_notifications_user_fk on public.sp_notifications(user_id);
create index if not exists idx_sp_payments_job_fk on public.sp_payments(job_id);
create index if not exists idx_sp_portfolio_editor_fk on public.sp_portfolio(editor_id);
create index if not exists idx_sp_project_events_job_fk on public.sp_project_events(job_id);
create index if not exists idx_sp_project_extensions_requested_by_fk on public.sp_project_extensions(requested_by);
create index if not exists idx_sp_project_files_uploaded_by_fk on public.sp_project_files(uploaded_by);
create index if not exists idx_sp_project_work_client_fk on public.sp_project_work(client_id);
create index if not exists idx_sp_project_work_editor_fk on public.sp_project_work(editor_id);
create index if not exists idx_sp_ratings_editor_fk on public.sp_ratings(editor_id);
create index if not exists idx_sp_refunds_dispute_fk on public.sp_refunds(dispute_id);
create index if not exists idx_sp_refunds_job_fk on public.sp_refunds(job_id);
create index if not exists idx_sp_reports_against_fk on public.sp_reports(against_id);
create index if not exists idx_sp_reports_job_fk on public.sp_reports(job_id);
create index if not exists idx_sp_reports_reporter_fk on public.sp_reports(reporter_id);
create index if not exists idx_sp_revisions_requested_by_fk on public.sp_revisions(requested_by);
create index if not exists idx_sp_saved_editor_fk on public.sp_saved(editor_id);
create index if not exists idx_sp_wa_verify_codes_used_by_fk on public.sp_wa_verify_codes(used_by);

-- Keep the current access predicates while avoiding per-row auth.uid() calls.
alter policy staging_clear_owner on public.sp_chat_clears
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and sphere_staging_private.active_user());
alter policy staging_message_insert on public.sp_messages
  with check (sender_id = (select auth.uid())
    and sphere_staging_private.chat_allowed(receiver_id)
    and (job_id is null or sphere_staging_private.party(job_id)));
alter policy staging_message_receipts on public.sp_messages
  using (receiver_id = (select auth.uid()) and sphere_staging_private.active_user())
  with check (receiver_id = (select auth.uid()) and sphere_staging_private.active_user());

-- Merge duplicate SELECT rules with the same effective OR access.
alter policy staging_party_read on public.sp_disputes
  using (sphere_staging_private.admin_user() or sphere_staging_private.party(job_id));
drop policy if exists staging_admin_dispute_read on public.sp_disputes;
alter policy staging_portfolio_read on public.sp_portfolio
  using (sphere_staging_private.admin_user()
    or editor_id = (select auth.uid())
    or editor_id in (select id from public.sp_public_profiles));
drop policy if exists staging_admin_portfolio_read on public.sp_portfolio;

commit;
