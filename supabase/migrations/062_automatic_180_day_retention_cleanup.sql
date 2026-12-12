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
    url:='https://pwcchgjsgkwrsvbzqspp.supabase.co/functions/v1/sphere-cleanup',
    body:=jsonb_build_object('requested_at',now()),
    headers:=jsonb_build_object('Content-Type','application/json','x-sphere-cleanup',s),
    timeout_milliseconds:=60000
  );
end;
$$;
