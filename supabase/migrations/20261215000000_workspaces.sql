-- Workspaces (v1.11.0-beta.21): several lists per account.
--
-- An account's first workspace keeps using the tables it already has, so
-- nothing stored is moved or changed and older versions keep working. The
-- others are here, with one row per workspace (workspace_id '_') for its
-- name, icon and colour. `linked` tells the two accounts of a user apart (see
-- the separate_accounts migration).
--
-- Paste this into the Supabase SQL Editor and run it once, after
-- separate_accounts. Running it again is safe.

create table if not exists public.sync_workspace_items (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  linked boolean not null default false,
  workspace_id text not null check (char_length(workspace_id) between 1 and 60),
  kind text not null check (kind in ('folder', 'connection', 'profile', 'layout', 'setting', 'order', 'workspace')),
  item_id text not null check (char_length(item_id) between 1 and 200),
  payload text not null check (char_length(payload) <= 200000),
  encrypted boolean not null default false,
  deleted boolean not null default false,
  device_id text check (char_length(device_id) <= 100),
  updated_at timestamptz not null default now(),
  primary key (user_id, linked, workspace_id, kind, item_id)
);
create index if not exists sync_workspace_items_updated
  on public.sync_workspace_items (user_id, linked, workspace_id, updated_at);

drop trigger if exists sync_workspace_items_stamp on public.sync_workspace_items;
create trigger sync_workspace_items_stamp before insert or update on public.sync_workspace_items
  for each row execute function public.sync_stamp();

-- The same rules as the other tables: own rows only, and no client deletes.
alter table public.sync_workspace_items enable row level security;
drop policy if exists "own items read" on public.sync_workspace_items;
drop policy if exists "own items insert" on public.sync_workspace_items;
drop policy if exists "own items update" on public.sync_workspace_items;
create policy "own items read" on public.sync_workspace_items for select to authenticated using (auth.uid() = user_id);
create policy "own items insert" on public.sync_workspace_items for insert to authenticated with check (auth.uid() = user_id);
create policy "own items update" on public.sync_workspace_items for update to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);

revoke all on public.sync_workspace_items from anon, authenticated;
grant select, insert, update on public.sync_workspace_items to authenticated;

-- A workspace's passwords share sync_secrets, under item ids that start with
-- 'ws/<workspace>/' ('linked/ws/<workspace>/' for the linked account).

-- Takes one workspace off the server: its items and passwords go, and a
-- marker tells the other computers to keep their copy ('keep') or drop it.
create or replace function public.delete_my_workspace(linked_account boolean, workspace text, keep boolean)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  side text := case when linked_account then 'linked/' else '' end;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if linked_account is null or keep is null or workspace is null or workspace in ('', '_') then
    raise exception 'which workspace?';
  end if;
  if workspace = 'main' then
    delete from public.sync_secrets s
      where s.user_id = uid
        and starts_with(s.item_id, side)
        and not starts_with(s.item_id, side || 'ws/')
        and (linked_account or not starts_with(s.item_id, 'linked/'));
    if linked_account then
      delete from public.sync_items_linked i where i.user_id = uid;
    else
      delete from public.sync_items i where i.user_id = uid;
    end if;
  else
    delete from public.sync_secrets s
      where s.user_id = uid and starts_with(s.item_id, side || 'ws/' || workspace || '/');
    delete from public.sync_workspace_items i
      where i.user_id = uid and i.linked = linked_account and i.workspace_id = workspace;
  end if;
  insert into public.sync_workspace_items (user_id, linked, workspace_id, kind, item_id, payload, deleted)
    values (uid, linked_account, '_', 'workspace', workspace, case when keep then 'keep' else '' end, true)
    on conflict (user_id, linked, workspace_id, kind, item_id)
      do update set payload = excluded.payload, encrypted = false, deleted = true;
end $$;

revoke all on function public.delete_my_workspace(boolean, text, boolean) from public, anon;
grant execute on function public.delete_my_workspace(boolean, text, boolean) to authenticated;

-- Deleting one of the two accounts now takes its workspaces too.
create or replace function public.delete_my_data(linked boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  side boolean := linked;
  other_in_use boolean;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if side is null then raise exception 'which account?'; end if;
  delete from public.sync_secrets s where s.user_id = uid and starts_with(s.item_id, 'linked/') = side;
  delete from public.sync_workspace_items i where i.user_id = uid and i.linked = side;
  if side then
    delete from public.sync_items_linked i where i.user_id = uid;
    delete from public.sync_accounts_linked a where a.user_id = uid;
    other_in_use := exists (select 1 from public.sync_items i where i.user_id = uid)
      or exists (select 1 from public.sync_accounts a where a.user_id = uid);
  else
    delete from public.sync_items i where i.user_id = uid;
    delete from public.sync_accounts a where a.user_id = uid;
    other_in_use := exists (select 1 from public.sync_items_linked i where i.user_id = uid)
      or exists (select 1 from public.sync_accounts_linked a where a.user_id = uid);
  end if;
  other_in_use := other_in_use
    or exists (select 1 from public.sync_workspace_items i where i.user_id = uid and not i.deleted);
  if not other_in_use then
    delete from auth.users u where u.id = uid;
  end if;
end $$;

revoke all on function public.delete_my_data(boolean) from public, anon;
grant execute on function public.delete_my_data(boolean) to authenticated;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'sync_workspace_items') then
    alter publication supabase_realtime add table public.sync_workspace_items;
  end if;
end $$;
