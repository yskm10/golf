-- 台帳（trial_grants / account_ai_usage）の保持期間（2026-12-11、Issue #3 の森さんの決定。保持期間は Claude の提案：削除後3年）
--  ・アカウント（auth.users）が存在するあいだは、消さない。
--  ・アカウントが存在せず、最後の記録（付与日時・回数の更新日時の遅いほう）から3年を過ぎた分を、両方の表から消す。
--  ・自動では動かさない（アカウント削除機能の実装後に、pg_cron などで月1回の実行を決める）。手動で実行できる。
create or replace function public.purge_old_ledger(p_years int default 3)
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  with last_seen as (
    select u as user_id, max(ts) as ts from (
      select user_id as u, granted_at as ts from public.trial_grants
      union all select user_id, updated_at from public.account_ai_usage
    ) x group by u
  ), old as (
    select ls.user_id from last_seen ls
     where ls.ts < now() - make_interval(years => p_years)
       and not exists (select 1 from auth.users au where au.id = ls.user_id)
  ), d1 as (delete from public.trial_grants g using old where g.user_id = old.user_id returning 1),
     d2 as (delete from public.account_ai_usage a using old where a.user_id = old.user_id returning 1)
  select (select count(*) from d1) + (select count(*) from d2) into v_n;
  return v_n;
end $$;
revoke all on function public.purge_old_ledger(int) from public, anon, authenticated;
grant execute on function public.purge_old_ledger(int) to service_role;
