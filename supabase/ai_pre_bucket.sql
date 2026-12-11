-- AI読み取り：「最初のコンペを作る前」の予約読み取りは、通算3回とは別枠で数える（2026-12-11、Issue #3 の森さんの決定）
--  ・対象：無料プランのチームで、その作成者に、まだ台帳（trial_grants）の行がない（＝無料プランで、まだコンペを1件も作っていない）あいだの、コンペID なしの読み取り。
--  ・上限：別枠は通算5回（ai_pre_limit）。歯止めとして置く。通常の使い方（1〜2回。やり直しを入れても数回）は超えない想定。
--  ・最初のコンペを作ったあとは、コンペIDなしの読み取り（2件目の作成時など）は、通算3回に数える。
--  ・初回のコンペに紐づく読み取りは、従来どおり、どちらにも数えず、止めない。
--  ・pro のチーム、作成者が不明な古いチームは、従来どおり（別枠の対象外）。

alter table public.account_ai_usage add column if not exists pre_used int not null default 0;

create or replace function public.ai_pre_limit() returns int language sql immutable as $$ select 5 $$;

-- どの枠で数えるか：'first_event'（数えない）／'pre'（別枠）／'normal'（通算）
create or replace function public.ai_bucket(p_team uuid, p_event uuid)
returns text language sql stable security definer set search_path = public as $$
  select case
    when t.created_by is null then 'normal'
    when public.ai_is_first_event(t.id, p_event) then 'first_event'
    when p_event is null and not exists (select 1 from public.trial_grants g where g.user_id = t.created_by) then 'pre'
    else 'normal' end
  from public.teams t where t.id = p_team
$$;
revoke all on function public.ai_bucket(uuid, uuid) from public, anon, authenticated;

create or replace function public.ai_quota_check(p_team uuid, p_event uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.teams; v_bucket text; v_used int; v_limit int;
begin
  select * into t from public.teams where id = p_team;
  if not found then return jsonb_build_object('allowed', false, 'reason', 'team_not_found'); end if;
  if t.plan = 'pro' then return jsonb_build_object('allowed', true, 'plan', 'pro', 'first_event', false, 'bucket', 'pro'); end if;
  v_bucket := public.ai_bucket(p_team, p_event);
  if v_bucket = 'first_event' then
    return jsonb_build_object('allowed', true, 'plan', 'free', 'first_event', true, 'bucket', v_bucket,
      'used', public.ai_used_for_team(p_team), 'limit', public.ai_free_limit());
  elsif v_bucket = 'pre' then
    v_used := coalesce((select a.pre_used from public.account_ai_usage a where a.user_id = t.created_by), 0);
    v_limit := public.ai_pre_limit();
  else
    v_used := public.ai_used_for_team(p_team);
    v_limit := public.ai_free_limit();
  end if;
  return jsonb_build_object('allowed', v_used < v_limit, 'plan', 'free', 'first_event', false, 'bucket', v_bucket, 'used', v_used, 'limit', v_limit);
end $$;

create or replace function public.ai_quota_commit(p_team uuid, p_event uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare t public.teams; v_bucket text;
begin
  select * into t from public.teams where id = p_team;
  if not found or t.plan = 'pro' or t.created_by is null then return; end if;
  v_bucket := public.ai_bucket(p_team, p_event);
  if v_bucket = 'first_event' then return; end if;
  if v_bucket = 'pre' then
    insert into public.account_ai_usage (user_id, pre_used) values (t.created_by, 1)
    on conflict (user_id) do update set pre_used = public.account_ai_usage.pre_used + 1, updated_at = now();
  else
    insert into public.account_ai_usage (user_id, used) values (t.created_by, 1)
    on conflict (user_id) do update set used = public.account_ai_usage.used + 1, updated_at = now();
  end if;
end $$;
revoke all on function public.ai_quota_check(uuid, uuid), public.ai_quota_commit(uuid, uuid) from public, anon, authenticated;
grant execute on function public.ai_quota_check(uuid, uuid), public.ai_quota_commit(uuid, uuid) to service_role;

-- 画面に出す回数：コンペIDなしの読み取り（新規作成画面）に適用される枠の、使用回数と上限
create or replace function public.team_status()
returns table(plan text, ai_used int, ai_limit int, events_active int, events_limit int, first_event_id uuid)
language sql stable security definer set search_path = public as $$
  select t.plan,
    case when public.ai_bucket(t.id, null) = 'pre'
      then coalesce((select a.pre_used from public.account_ai_usage a where a.user_id = t.created_by), 0)
      else public.ai_used_for_team(t.id) end,
    case when public.ai_bucket(t.id, null) = 'pre' then public.ai_pre_limit() else public.ai_free_limit() end,
    (select count(*)::int from public.events e where e.team_id = t.id and public.event_active(e, (now() at time zone 'Asia/Tokyo')::date)),
    1,
    (select g.event_id from public.trial_grants g where g.user_id = t.created_by and g.team_id = t.id)
  from public.teams t where t.id = public.current_team_id();
$$;
grant execute on function public.team_status() to anon, authenticated;
