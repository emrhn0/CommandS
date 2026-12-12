-- Google and GitHub as separate accounts (v1.11.0-beta.21).
--
-- Supabase joins a Google and a GitHub sign-in with the same email into one
-- user, and that cannot be turned off. What the user opened the account with
-- first keeps using the tables it already has; the sign-in joined later gets
-- tables of its own here. Nothing already stored is moved or changed, and
-- older versions of the app, which do not know these tables, keep working.
--
-- Paste this into the Supabase SQL Editor and run it once. Running it again
-- is safe.

create table if not exists public.sync_items_linked (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  kind text not null check (kind in ('folder', 'connection', 'profile', 'layout', 'setting', 'order')),
  item_id text not null check (char_length(item_id) between 1 and 200),
  payload text not null check (char_length(payload) <= 200000),
  encrypted boolean not null default false,
  deleted boolean not null default false,
  device_id text check (char_length(device_id) <= 100),
  updated_at timestamptz not null default now(),
  primary key (user_id, kind, item_id)
);
create index if not exists sync_items_linked_user_updated on public.sync_items_linked (user_id, updated_at);

create table if not exists public.sync_accounts_linked (
  user_id uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  e2e boolean not null default false,
  key_check text check (char_length(key_check) <= 1000),
  updated_at timestamptz not null default now()
);

drop trigger if exists sync_items_linked_stamp on public.sync_items_linked;
create trigger sync_items_linked_stamp before insert or update on public.sync_items_linked
  for each row execute function public.sync_stamp();
drop trigger if exists sync_accounts_linked_stamp on public.sync_accounts_linked;
create trigger sync_accounts_linked_stamp before insert or update on public.sync_accounts_linked
  for each row execute function public.sync_stamp();

-- The same rules as the first tables: own rows only, and no client deletes.
alter table public.sync_items_linked enable row level security;
alter table public.sync_accounts_linked enable row level security;

drop policy if exists "own items read" on public.sync_items_linked;
drop policy if exists "own items insert" on public.sync_items_linked;
drop policy if exists "own items update" on public.sync_items_linked;
create policy "own items read" on public.sync_items_linked for select to authenticated using (auth.uid() = user_id);
create policy "own items insert" on public.sync_items_linked for insert to authenticated with check (auth.uid() = user_id);
create policy "own items update" on public.sync_items_linked for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "own account read" on public.sync_accounts_linked;
drop policy if exists "own account insert" on public.sync_accounts_linked;
drop policy if exists "own account update" on public.sync_accounts_linked;
create policy "own account read" on public.sync_accounts_linked for select to authenticated using (auth.uid() = user_id);
create policy "own account insert" on public.sync_accounts_linked for insert to authenticated with check (auth.uid() = user_id);
create policy "own account update" on public.sync_accounts_linked for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

revoke all on public.sync_items_linked, public.sync_accounts_linked from anon, authenticated;
grant select, insert, update on public.sync_items_linked, public.sync_accounts_linked to authenticated;

-- Passwords of the linked account share sync_secrets, under item ids that
-- start with 'linked/'.

-- Deletes one of the two accounts and leaves the other alone. The user itself
-- goes only when the other side holds nothing.
create or replace function public.delete_my_data(linked boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  other_in_use boolean;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if linked is null then raise exception 'which account?'; end if;
  delete from public.sync_secrets where user_id = uid and (item_id like 'linked/%') = linked;
  if linked then
    delete from public.sync_items_linked where user_id = uid;
    delete from public.sync_accounts_linked where user_id = uid;
    other_in_use := exists (select 1 from public.sync_items where user_id = uid)
      or exists (select 1 from public.sync_accounts where user_id = uid);
  else
    delete from public.sync_items where user_id = uid;
    delete from public.sync_accounts where user_id = uid;
    other_in_use := exists (select 1 from public.sync_items_linked where user_id = uid)
      or exists (select 1 from public.sync_accounts_linked where user_id = uid);
  end if;
  if not other_in_use then
    delete from auth.users where id = uid;
  end if;
end $$;

revoke all on function public.delete_my_data(boolean) from public, anon;
grant execute on function public.delete_my_data(boolean) to authenticated;

-- Older versions of the app call this one; it no longer takes the linked
-- account with it.
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.delete_my_data(false);
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'sync_items_linked') then
    alter publication supabase_realtime add table public.sync_items_linked;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'sync_accounts_linked') then
    alter publication supabase_realtime add table public.sync_accounts_linked;
  end if;
end $$;
