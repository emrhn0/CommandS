-- CommandS sync: signed-in users keep their folders, connections, credential
-- profiles, layouts and settings in step across their computers.
--
-- Paste this into the Supabase SQL Editor and run it once. Running it again is
-- safe. Nothing here holds a secret: the password key is generated inside the
-- database (Supabase Vault) and never leaves it.
--
-- Data rules:
-- * The app's local store is the main copy; these tables are a copy of it.
-- * Rows are never deleted by a client. A deletion is a row with deleted = true,
--   so every device learns about it and nothing disappears by accident.
-- * Passwords never reach these tables as plain text:
--   - end-to-end encryption on: they are inside sync_items.payload, encrypted
--     on the device with the user's sync key;
--   - end-to-end encryption off: they go through put_secrets(), which encrypts
--     them with the Vault key before they are stored in sync_secrets.

-- One row per synced item.
create table if not exists public.sync_items (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  kind text not null check (kind in ('folder', 'connection', 'profile', 'layout', 'setting')),
  item_id text not null check (char_length(item_id) between 1 and 200),
  -- JSON text, or base64 ciphertext when encrypted is true.
  payload text not null check (char_length(payload) <= 200000),
  encrypted boolean not null default false,
  deleted boolean not null default false,
  device_id text check (char_length(device_id) <= 100),
  updated_at timestamptz not null default now(),
  primary key (user_id, kind, item_id)
);
create index if not exists sync_items_user_updated on public.sync_items (user_id, updated_at);

-- One row per user: whether end-to-end encryption is on.
create table if not exists public.sync_accounts (
  user_id uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  e2e boolean not null default false,
  -- A fixed text encrypted with the sync key, so a device can tell a wrong key
  -- from a right one before it decrypts anything.
  key_check text check (char_length(key_check) <= 1000),
  updated_at timestamptz not null default now()
);

-- Passwords synced while end-to-end encryption is off, encrypted with the Vault key.
create table if not exists public.sync_secrets (
  user_id uuid not null references auth.users (id) on delete cascade,
  item_id text not null check (char_length(item_id) between 1 and 200),
  field text not null check (field in ('password', 'enablePassword')),
  secret bytea not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, item_id, field)
);

-- The server stamps the time and the owner; a client cannot set either.
create or replace function public.sync_stamp() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.user_id := auth.uid();
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists sync_items_stamp on public.sync_items;
create trigger sync_items_stamp before insert or update on public.sync_items
  for each row execute function public.sync_stamp();
drop trigger if exists sync_accounts_stamp on public.sync_accounts;
create trigger sync_accounts_stamp before insert or update on public.sync_accounts
  for each row execute function public.sync_stamp();

-- Row level security: each user reads and writes only their own rows.
alter table public.sync_items enable row level security;
alter table public.sync_accounts enable row level security;
alter table public.sync_secrets enable row level security; -- no policies: only the functions below touch it

drop policy if exists "own items read" on public.sync_items;
drop policy if exists "own items insert" on public.sync_items;
drop policy if exists "own items update" on public.sync_items;
create policy "own items read" on public.sync_items for select to authenticated using (auth.uid() = user_id);
create policy "own items insert" on public.sync_items for insert to authenticated with check (auth.uid() = user_id);
create policy "own items update" on public.sync_items for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
-- No delete policy on purpose: deletions are tombstones (deleted = true).

drop policy if exists "own account read" on public.sync_accounts;
drop policy if exists "own account insert" on public.sync_accounts;
drop policy if exists "own account update" on public.sync_accounts;
create policy "own account read" on public.sync_accounts for select to authenticated using (auth.uid() = user_id);
create policy "own account insert" on public.sync_accounts for insert to authenticated with check (auth.uid() = user_id);
create policy "own account update" on public.sync_accounts for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

revoke all on public.sync_items, public.sync_accounts, public.sync_secrets from anon;
revoke all on public.sync_secrets from authenticated;
-- Explicit grants, so this works whether or not the project grants API access
-- to new tables automatically. No delete: deletions are tombstones.
grant select, insert, update on public.sync_items, public.sync_accounts to authenticated;

-- The key that encrypts passwords while end-to-end encryption is off.
-- Generated once, here, and kept in Vault. Never delete or replace it: every
-- password stored with it would become unreadable.
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'commands_password_key') then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32), 'base64'),
      'commands_password_key',
      'Encrypts synced passwords when end-to-end encryption is off. Never delete or replace.');
  end if;
end $$;

-- Store passwords: [{"item_id": "...", "field": "password", "value": "..."}].
-- An empty value is skipped, never treated as "delete": a device that has no
-- password must not wipe the one another device synced.
create or replace function public.put_secrets(items jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  k text;
  it jsonb;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'commands_password_key';
  if k is null then raise exception 'password key missing'; end if;
  for it in select * from jsonb_array_elements(items) loop
    continue when coalesce(it->>'value', '') = '';
    insert into public.sync_secrets (user_id, item_id, field, secret)
    values (auth.uid(), it->>'item_id', it->>'field', extensions.pgp_sym_encrypt(it->>'value', k))
    on conflict (user_id, item_id, field)
      do update set secret = excluded.secret, updated_at = now();
  end loop;
end $$;

-- Remove passwords on purpose (the connection was deleted, or the user chose
-- not to remember the password any more).
create or replace function public.delete_secrets(items jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  it jsonb;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  for it in select * from jsonb_array_elements(items) loop
    delete from public.sync_secrets
      where user_id = auth.uid() and item_id = it->>'item_id' and field = it->>'field';
  end loop;
end $$;

-- Read the signed-in user's passwords.
create or replace function public.get_secrets()
returns table (item_id text, field text, value text)
language plpgsql security definer set search_path = '' as $$
declare
  k text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'commands_password_key';
  if k is null then raise exception 'password key missing'; end if;
  return query
    select s.item_id, s.field, extensions.pgp_sym_decrypt(s.secret, k)
    from public.sync_secrets s where s.user_id = auth.uid();
end $$;

revoke all on function public.put_secrets(jsonb), public.delete_secrets(jsonb), public.get_secrets() from public, anon;
grant execute on function public.put_secrets(jsonb), public.delete_secrets(jsonb), public.get_secrets() to authenticated;

-- Live updates to the user's other devices (row level security applies).
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'sync_items') then
    alter publication supabase_realtime add table public.sync_items;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'sync_accounts') then
    alter publication supabase_realtime add table public.sync_accounts;
  end if;
end $$;
