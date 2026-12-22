-- Allow an authorized Sphere admin to force-verify any existing editor.
-- Promo-video and first-50 timeline-screenshot proof requirements are intentionally removed.
-- Admin authorization and Admin PIN checks remain mandatory.
begin;

CREATE OR REPLACE FUNCTION public.sp_verify_editor(p_editor uuid, p_category text, p_pin text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  v_code text;
  tries int := 0;
begin
  if not public.is_admin() then
    raise exception 'Only admin can verify editors';
  end if;

  perform public.sp_admin_check_pin(p_pin);

  if not exists (
    select 1
    from public.profiles
    where id = p_editor
      and upper(btrim(coalesce(role, ''))) = 'EDITOR'
  ) then
    raise exception 'Editor not found';
  end if;

  loop
    v_code := 'SF-EDT-' || (floor(random() * 9000) + 1000)::int::text;
    exit when not exists (
      select 1 from public.profiles where verification_code = v_code
    );
    tries := tries + 1;
    if tries > 20 then
      raise exception 'Could not create a code, try again';
    end if;
  end loop;

  update public.profiles
  set is_verified = true,
      verification_code = v_code,
      categories = case
        when coalesce(p_category, '') = '' then categories
        else array[p_category]
      end,
      verified_by = auth.uid(),
      verified_at = now(),
      verification_note = null,
      verification_status = 'approved'
  where id = p_editor;

  insert into public.sp_notifications (user_id, title, body)
  values (
    p_editor,
    'You are verified ✅',
    'Congratulations! Your Sphere editor code is ' || v_code || '. You can now bid on jobs.'
  );

  return v_code;
end
$function$;

commit;
