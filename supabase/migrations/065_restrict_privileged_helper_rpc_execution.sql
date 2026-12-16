-- Restrict privileged helper RPCs to authenticated callers only.
-- Keep authenticated access for admin checks/PIN operations used by the app.
REVOKE EXECUTE ON FUNCTION public.is_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;

REVOKE EXECUTE ON FUNCTION public.sp_admin_check_pin(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sp_admin_check_pin(text) TO authenticated;

-- Audit writes must only happen through trusted SECURITY DEFINER workflows,
-- not as a directly callable client RPC.
REVOKE EXECUTE ON FUNCTION public.sp_audit_write(text,text,text,uuid,uuid,text,text,text,jsonb)
  FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.sp_set_admin_pin(text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sp_set_admin_pin(text,text) TO authenticated;
