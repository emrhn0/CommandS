-- Lets a signed-in user delete their own account and everything synced with
-- it. The app asks them to sign in with Google again first. What is saved on
-- their computers is not touched.
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.sync_secrets where user_id = uid;
  delete from public.sync_items where user_id = uid;
  delete from public.sync_accounts where user_id = uid;
  delete from auth.users where id = uid;
end $$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
