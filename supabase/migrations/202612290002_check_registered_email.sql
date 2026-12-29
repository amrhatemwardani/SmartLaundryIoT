-- Migration: Add lightweight check_registered_email RPC for forgot-password verification
create or replace function public.check_registered_email(p_email text)
returns boolean
language sql
stable
security definer
set search_path = public, auth
as $$
  select exists(
    select 1
    from auth.users u
    where lower(u.email) = lower(trim(coalesce(p_email, '')))
  );
$$;

revoke all on function public.check_registered_email(text) from public;
grant execute on function public.check_registered_email(text) to anon, authenticated;
