-- Production fix: Admin can force-verify any editor without proof uploads.
-- Promo video and first-50 timeline screenshot are not prerequisites for admin approval.
-- Keep Admin role authorization and Admin PIN mandatory.
begin;

CREATE OR REPLACE FUNCTION public.sp_verify_editor(p_editor uuid, p_category text, p_pin text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  v_code text;
  tries integer := 0;
BEGIN
  PERFORM public.sp_admin_only();
  PERFORM public.sp_admin_check_pin(p_pin);

  IF NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = p_editor
      AND upper(btrim(coalesce(role, ''))) = 'EDITOR'
  ) THEN
    RAISE EXCEPTION 'Editor not found';
  END IF;

  LOOP
    v_code := 'SF-EDT-' || (floor(random() * 9000) + 1000)::integer::text;
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.profiles WHERE verification_code = v_code
    );
    tries := tries + 1;
    IF tries > 20 THEN
      RAISE EXCEPTION 'Could not create a code, try again';
    END IF;
  END LOOP;

  UPDATE public.profiles
  SET is_verified = true,
      verification_code = v_code,
      categories = CASE
        WHEN coalesce(p_category, '') = '' THEN categories
        ELSE ARRAY[p_category]
      END,
      verified_by = auth.uid(),
      verified_at = now(),
      verification_note = null
  WHERE id = p_editor;

  INSERT INTO public.sp_notifications (user_id, title, body)
  VALUES (
    p_editor,
    'You are verified ✅',
    'Congratulations! Your Sphere editor code is ' || v_code || '. You can now bid on jobs.'
  );

  RETURN v_code;
END
$function$;

REVOKE ALL ON FUNCTION public.sp_verify_editor(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sp_verify_editor(uuid, text, text) TO authenticated;

COMMIT;
