-- The tree's order (folders and connections) syncs as its own item, kind 'order'
-- (v1.11.0-beta.16). The first migration's check did not allow it, so the push failed.
alter table public.sync_items drop constraint if exists sync_items_kind_check;
alter table public.sync_items add constraint sync_items_kind_check
  check (kind in ('folder', 'connection', 'profile', 'layout', 'setting', 'order'));
