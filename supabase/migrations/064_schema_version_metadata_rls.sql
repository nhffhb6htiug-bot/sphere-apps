-- SPHERE 064: keep internal schema-version metadata out of the exposed API.
begin;
alter table public.sp_schema_versions enable row level security;
revoke all on table public.sp_schema_versions from anon, authenticated;
commit;
