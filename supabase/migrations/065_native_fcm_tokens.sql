-- Native Android FCM device tokens. Tokens are only accessed by trusted Edge Functions.
begin;
create table if not exists public.sp_fcm_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  token text not null unique check (char_length(token) between 80 and 4096),
  platform text not null default 'android' check (platform in ('android')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists sp_fcm_tokens_user_idx on public.sp_fcm_tokens(user_id);
alter table public.sp_fcm_tokens enable row level security;
revoke all on public.sp_fcm_tokens from anon, authenticated;
grant all on public.sp_fcm_tokens to service_role;
comment on table public.sp_fcm_tokens is 'Private native FCM registration tokens; service-role Edge Functions only.';
insert into public.sp_schema_versions(version,name)
values ('065','Native Android Firebase Cloud Messaging device tokens')
on conflict (version) do update set applied_at=now();
commit;
