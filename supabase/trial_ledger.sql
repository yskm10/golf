-- 無料プランの「初回コンペ開放」と、アカウント単位のAI読み取り回数（2026-12-08、Issue #3 の森さんの決定）
--  ・判定はアカウント（チームの作成者）単位の台帳。チームやコンペを削除しても台帳は消えない。
--  ・「初回」は、無料プランのチームで、そのアカウントが最初にコンペを作った時点で、そのコンペに紐づける。作って消しても消費済み（例外なし）。
--  ・初回のコンペに紐づくAI読み取りは、通算の回数に数えず、止めない（1日30回の上限は、従来どおり Edge Function 側で効く）。
--  ・初回開放の対象は、AI読み取りだけ。「同時に進行1件」は、初回でも変えない。
--  ・有料（plan='pro'）のチームは、台帳にも回数にも、いっさい触れない（テスターの実績は数えない）。
--  ・日程調整中のコンペ（開催日なし）は、最後の候補日が過ぎたら、進行中に数えない。
--  ・teams.plan の初期値は、この SQL では変えない（公開の判断のあと、森さんの指示で切り替える）。
-- ※ AI読み取りの無料回数（3）を変えるときは、ai_free_limit() と画面の文言を揃える

-- 1) 進行中のコンペの判定（日程調整中の扱いを含む）
create or replace function public.event_active(e public.events, p_today date)
returns boolean language sql stable security definer set search_path = public as $$
  select case
    when e.event_date is not null then e.event_date >= p_today
    when coalesce(e.date_poll, false) then
      coalesce((select max(d.date) >= p_today from public.event_dates d where d.event_id = e.id), true)
    else true
  end
$$;
revoke all on function public.event_active(public.events, date) from public, anon, authenticated;

create or replace function public.enforce_event_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_plan text;
  v_n int;
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
begin
  select t.plan into v_plan from public.teams t where t.id = new.team_id;
  if coalesce(v_plan, 'free') = 'free' and public.event_active(new, v_today) then
    select count(*) into v_n from public.events e
     where e.team_id = new.team_id and public.event_active(e, v_today);
    if v_n >= 1 then raise exception 'free_event_limit'; end if;
  end if;
  return new;
end $$;

-- 2) 台帳
create table if not exists public.trial_grants (
  user_id uuid primary key,                                        -- チームの作成者（auth.users.id）。外部キーは付けない（アカウントを消しても台帳を残す）
  event_id uuid references public.events(id) on delete set null,   -- 初回として紐づけたコンペ（消されたら null。消費済みのまま）
  team_id uuid,
  granted_at timestamptz not null default now()
);
create table if not exists public.account_ai_usage (
  user_id uuid primary key,
  used int not null default 0,                                     -- 成功した読み取りの通算回数（初回コンペの分は数えない）
  updated_at timestamptz not null default now()
);
alter table public.trial_grants enable row level security;
alter table public.account_ai_usage enable row level security;     -- ポリシーなし＝画面（anon/authenticated）からは見えない・書けない
revoke all on public.trial_grants, public.account_ai_usage from anon, authenticated;

-- 3) コンペを作ったとき、無料プランのチームの作成者に、初回を紐づける（最初の1回だけ）
create or replace function public.grant_first_event()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_uid uuid; v_plan text;
begin
  select t.created_by, t.plan into v_uid, v_plan from public.teams t where t.id = new.team_id;
  if v_uid is not null and v_plan = 'free' then
    insert into public.trial_grants (user_id, event_id, team_id) values (v_uid, new.id, new.team_id)
    on conflict (user_id) do nothing;
  end if;
  return new;
end $$;
drop trigger if exists events_grant_first on public.events;
create trigger events_grant_first after insert on public.events
  for each row execute function public.grant_first_event();

-- 4) AI読み取りの判定（Edge Function から、service_role で呼ぶ）
create or replace function public.ai_free_limit() returns int language sql immutable as $$ select 3 $$;

create or replace function public.ai_used_for_team(p_team uuid)
returns int language sql stable security definer set search_path = public as $$
  select case when t.created_by is null
    then (select count(*)::int from public.read_log r where r.team_id = t.id and r.input_tokens is not null)  -- 作成者が不明な古いチームは、チーム単位
    else coalesce((select a.used from public.account_ai_usage a where a.user_id = t.created_by), 0) end
  from public.teams t where t.id = p_team
$$;
revoke all on function public.ai_used_for_team(uuid) from public, anon, authenticated;

create or replace function public.ai_is_first_event(p_team uuid, p_event uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p_event is not null and exists (
    select 1 from public.teams t join public.trial_grants g on g.user_id = t.created_by
     where t.id = p_team and t.plan = 'free' and g.event_id = p_event and g.team_id = p_team)
$$;
revoke all on function public.ai_is_first_event(uuid, uuid) from public, anon, authenticated;

create or replace function public.ai_quota_check(p_team uuid, p_event uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.teams; v_used int; v_first boolean;
begin
  select * into t from public.teams where id = p_team;
  if not found then return jsonb_build_object('allowed', false, 'reason', 'team_not_found'); end if;
  if t.plan = 'pro' then return jsonb_build_object('allowed', true, 'plan', 'pro', 'first_event', false); end if;
  v_used := public.ai_used_for_team(p_team);
  v_first := public.ai_is_first_event(p_team, p_event);
  return jsonb_build_object('allowed', v_first or v_used < public.ai_free_limit(), 'plan', 'free',
    'first_event', v_first, 'used', v_used, 'limit', public.ai_free_limit());
end $$;

create or replace function public.ai_quota_commit(p_team uuid, p_event uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare t public.teams;
begin
  select * into t from public.teams where id = p_team;
  if not found or t.plan = 'pro' or t.created_by is null then return; end if;
  if public.ai_is_first_event(p_team, p_event) then return; end if;
  insert into public.account_ai_usage (user_id, used) values (t.created_by, 1)
  on conflict (user_id) do update set used = public.account_ai_usage.used + 1, updated_at = now();
end $$;
revoke all on function public.ai_quota_check(uuid, uuid), public.ai_quota_commit(uuid, uuid) from public, anon, authenticated;
grant execute on function public.ai_quota_check(uuid, uuid), public.ai_quota_commit(uuid, uuid) to service_role;

-- 5) 画面に出す、今のチームの状況
drop function if exists public.team_status();
create or replace function public.team_status()
returns table(plan text, ai_used int, ai_limit int, events_active int, events_limit int, first_event_id uuid)
language sql stable security definer set search_path = public as $$
  select t.plan,
    public.ai_used_for_team(t.id),
    public.ai_free_limit(),
    (select count(*)::int from public.events e where e.team_id = t.id and public.event_active(e, (now() at time zone 'Asia/Tokyo')::date)),
    1,
    (select g.event_id from public.trial_grants g where g.user_id = t.created_by and g.team_id = t.id)
  from public.teams t where t.id = public.current_team_id();
$$;
grant execute on function public.team_status() to anon, authenticated;
