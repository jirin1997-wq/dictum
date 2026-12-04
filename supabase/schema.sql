-- Dictum user accounts: who signed in and whether they agreed to marketing messages.
-- Run once in the Supabase SQL editor. Recordings and transcripts never leave the Mac; only these rows do.
--
-- profiles     one row per signed-in user (e-mail, name, provider, app version, current marketing consent)
-- consent_log  append-only history of every consent change (GDPR: proof of consent and of its withdrawal)
--
-- Row level security: a signed-in user reads and writes only their own profile and adds only their own
-- consent records. The owner sees everything in the dashboard (Table editor, CSV export).

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text,
  full_name text,
  provider text,
  app_version text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  marketing_consent boolean not null default false,
  marketing_consent_at timestamptz,
  consent_text_version text
);

create table if not exists public.consent_log (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  granted boolean not null,
  text_version text not null,
  text_shown text not null,
  app_version text,
  created_at timestamptz not null default now()
);

alter table public.profiles enable row level security;
alter table public.consent_log enable row level security;

-- Only signed-in users reach these tables through the API; anonymous requests get nothing.
revoke all on public.profiles from anon, authenticated;
revoke all on public.consent_log from anon, authenticated;
grant select, insert, update on public.profiles to authenticated;
grant select, insert on public.consent_log to authenticated;

drop policy if exists "own profile: read" on public.profiles;
drop policy if exists "own profile: insert" on public.profiles;
drop policy if exists "own profile: update" on public.profiles;
create policy "own profile: read" on public.profiles for select to authenticated using (id = auth.uid());
create policy "own profile: insert" on public.profiles for insert to authenticated with check (id = auth.uid());
create policy "own profile: update" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "own consent: read" on public.consent_log;
drop policy if exists "own consent: insert" on public.consent_log;
create policy "own consent: read" on public.consent_log for select to authenticated using (user_id = auth.uid());
create policy "own consent: insert" on public.consent_log for insert to authenticated with check (user_id = auth.uid());

-- The e-mail and provider come from the sign-in itself, not from the app, so a user cannot claim another address.
create or replace function public.profiles_from_auth() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  account auth.users%rowtype;
begin
  select * into account from auth.users where id = new.id;
  new.email := account.email;
  new.provider := coalesce(account.raw_app_meta_data ->> 'provider', new.provider);
  if tg_op = 'UPDATE' then
    new.created_at := old.created_at;
  end if;
  return new;
end $$;

drop trigger if exists profiles_from_auth on public.profiles;
create trigger profiles_from_auth before insert or update on public.profiles
  for each row execute function public.profiles_from_auth();

-- Right to erasure: a signed-in user deletes their own account; profile and consent history go with it (cascade).
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'not signed in';
  end if;
  delete from auth.users where id = auth.uid();
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
