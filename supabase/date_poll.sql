-- 日程調整（候補日）のコンペ（2026-12-03）
--  ・events.date_poll = true の間は「日程調整中」。event_date は null のまま、候補日（event_dates）に○△×で回答してもらう
--  ・回答は entries に入る（attendance='pending'：未確定。すべて×の人は 'absent'）。○△×は entry_availability
--  ・幹事が日程を決めたら、画面側で event_date を設定し date_poll=false にして、pending の人を、決めた日の回答で振り分ける
--    （○→join、×→absent、△→pending のまま。幹事が確認する）
--  ・参加の人数・組分け・集金は、attendance='join' だけを数えるので、調整中の回答は混ざらない

alter table public.events add column if not exists date_poll boolean not null default false;

create table if not exists public.event_dates (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  date date not null,
  created_at timestamptz not null default now(),
  unique (event_id, date)
);
create table if not exists public.entry_availability (
  entry_id uuid not null references public.entries(id) on delete cascade,
  date_id uuid not null references public.event_dates(id) on delete cascade,
  answer text not null check (answer in ('o', 't', 'x')),
  primary key (entry_id, date_id)
);
alter table public.event_dates enable row level security;
alter table public.entry_availability enable row level security;
drop policy if exists event_dates_all on public.event_dates;
create policy event_dates_all on public.event_dates for all
  using (exists (select 1 from public.events e where e.id = event_dates.event_id and e.team_id = public.current_team_id()))
  with check (exists (select 1 from public.events e where e.id = event_dates.event_id and e.team_id = public.current_team_id()));
drop policy if exists entry_availability_all on public.entry_availability;
create policy entry_availability_all on public.entry_availability for all
  using (exists (select 1 from public.entries n join public.events e on e.id = n.event_id where n.id = entry_availability.entry_id and e.team_id = public.current_team_id()))
  with check (exists (select 1 from public.entries n join public.events e on e.id = n.event_id where n.id = entry_availability.entry_id and e.team_id = public.current_team_id()));

alter table public.entries drop constraint if exists entries_attendance_check;
alter table public.entries add constraint entries_attendance_check check (attendance in ('join', 'absent', 'cancelled', 'pending'));

-- 出欠フォームに、日程調整中かどうかと、候補日を返す
create or replace function public.form_get(p_form_token text)
 returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare ev public.events;
begin
  select * into ev from public.events where form_token = p_form_token;
  if not found then return null; end if;
  return jsonb_build_object(
    'event', jsonb_build_object(
      'name', ev.name,
      'event_date', ev.event_date,
      'course_name', ev.course_name,
      'has_party', ev.has_party,
      'party_place', ev.party_place,
      'party_note', ev.party_note,
      'form_deadline', ev.form_deadline,
      'date_poll', ev.date_poll,
      'dates', case when ev.date_poll
        then coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'date', d.date) order by d.date) from public.event_dates d where d.event_id = ev.id), '[]'::jsonb)
        else '[]'::jsonb end,
      'is_open', ev.form_open and (ev.form_deadline is null or ev.form_deadline > now())
    ),
    'players', '[]'::jsonb
  );
end $$;

-- 出欠の回答。日程調整中のコンペでは、p_answers（候補日のid → 'o'/'t'/'x'）で答える
drop function if exists public.form_submit(text, uuid, text, text, text, text, text, text, integer, text, text, date);
create or replace function public.form_submit(
  p_form_token text, p_player_id uuid, p_last_name text, p_first_name text, p_last_kana text, p_first_kana text,
  p_attendance text, p_party text, p_avg_score integer, p_note text,
  p_sex text default null, p_birth_date date default null, p_answers jsonb default null)
 returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  ev public.events;
  pl public.players;
  v_last text := regexp_replace(coalesce(p_last_name, ''), '[\s　]+', '', 'g');
  v_first text := regexp_replace(coalesce(p_first_name, ''), '[\s　]+', '', 'g');
  v_lk text := regexp_replace(coalesce(p_last_kana, ''), '[\s　]+', '', 'g');
  v_fk text := regexp_replace(coalesce(p_first_kana, ''), '[\s　]+', '', 'g');
  v_note text := nullif(left(trim(coalesce(p_note, '')), 500), '');
  v_party text := nullif(p_party, '');
  v_sex text := nullif(p_sex, '');
  v_bd date := p_birth_date;
  v_by int;
  v_score int;
  v_att text;
  v_status text;
  eid uuid;
begin
  select * into ev from public.events where form_token = p_form_token;
  if not found then raise exception 'form_not_found'; end if;
  if not ev.form_open or (ev.form_deadline is not null and ev.form_deadline <= now()) then
    raise exception 'form_closed';
  end if;

  if ev.date_poll then
    if not exists (select 1 from public.event_dates d where d.event_id = ev.id) then raise exception 'no_dates'; end if;
    if p_answers is null or jsonb_typeof(p_answers) <> 'object' then raise exception 'answers_required'; end if;
    if exists (select 1 from public.event_dates d where d.event_id = ev.id and coalesce(p_answers ->> (d.id::text), '') not in ('o', 't', 'x')) then
      raise exception 'answers_incomplete';
    end if;
    v_att := case when exists (select 1 from public.event_dates d where d.event_id = ev.id and p_answers ->> (d.id::text) in ('o', 't'))
                  then 'pending' else 'absent' end;
  else
    if p_attendance not in ('join', 'absent') then raise exception 'invalid_attendance'; end if;
    v_att := p_attendance;
  end if;

  if v_party is not null and v_party not in ('join', 'absent') then raise exception 'invalid_party'; end if;
  if not ev.has_party or v_att = 'absent' then v_party := null; end if;
  if v_sex is not null and v_sex not in ('M', 'F') then raise exception 'invalid_sex'; end if;
  if v_bd is not null and (v_bd < date '1900-01-01' or v_bd > current_date) then raise exception 'invalid_birth_date'; end if;
  v_by := case when v_bd is null then null else extract(year from v_bd)::int end;

  if v_att <> 'absent' and p_avg_score is null then raise exception 'score_required'; end if;
  if p_avg_score is not null and p_avg_score <> 0 and p_avg_score not between 50 and 200 then
    raise exception 'invalid_score';
  end if;
  v_score := nullif(p_avg_score, 0);

  if p_player_id is not null then
    select * into pl from public.players where id = p_player_id and team_id = ev.team_id;
    if not found then raise exception 'player_not_found'; end if;
  else
    if length(v_last) = 0 or length(v_first) = 0 then raise exception 'name_required'; end if;
    if length(v_lk) = 0 or length(v_fk) = 0 then raise exception 'kana_required'; end if;
    v_last := left(v_last, 30);
    v_first := left(v_first, 30);
    v_lk := left(v_lk, 40);
    v_fk := left(v_fk, 40);
    select * into pl from public.players
      where team_id = ev.team_id
        and regexp_replace(lower(name), '[\s　]+', '', 'g') = lower(v_last || v_first)
      limit 1;
  end if;

  if pl.id is not null then
    update public.players
       set sex = coalesce(sex, v_sex), birth_date = coalesce(birth_date, v_bd), birth_year = coalesce(birth_year, v_by)
     where id = pl.id;

    update public.entries
       set player_id = pl.id, approval = 'approved'
     where event_id = ev.id and player_id is null
       and regexp_replace(lower(name), '[\s　]+', '', 'g') = regexp_replace(lower(pl.name), '[\s　]+', '', 'g')
       and not exists (select 1 from public.entries x where x.event_id = ev.id and x.player_id = pl.id);

    insert into public.entries as en
      (event_id, player_id, name, last_name, first_name, last_kana, first_kana,
       avg_score, attendance, party, note, approval, source, responded_at, sex, birth_date, birth_year)
    values
      (ev.id, pl.id, pl.name, pl.last_name, pl.first_name, pl.last_kana, pl.first_kana,
       v_score, v_att, v_party, v_note, 'approved', 'form', now(), v_sex, v_bd, v_by)
    on conflict (event_id, player_id) where player_id is not null
    do update set
      avg_score    = coalesce(excluded.avg_score, en.avg_score),
      attendance   = case when en.attendance = 'cancelled' then en.attendance else excluded.attendance end,
      party        = excluded.party,
      note         = excluded.note,
      sex          = coalesce(excluded.sex, en.sex),
      birth_date   = coalesce(excluded.birth_date, en.birth_date),
      birth_year   = coalesce(excluded.birth_year, en.birth_year),
      responded_at = now()
    returning en.id into eid;
    v_status := 'approved';
  else
    insert into public.entries as en
      (event_id, player_id, name, last_name, first_name, last_kana, first_kana,
       avg_score, attendance, party, note, approval, source, responded_at, sex, birth_date, birth_year)
    values
      (ev.id, null, v_last || ' ' || v_first, v_last, v_first, v_lk, v_fk,
       v_score, v_att, v_party, v_note, 'pending', 'form', now(), v_sex, v_bd, v_by)
    on conflict (event_id, lower(name)) where player_id is null
    do update set
      last_kana    = excluded.last_kana,
      first_kana   = excluded.first_kana,
      avg_score    = coalesce(excluded.avg_score, en.avg_score),
      attendance   = excluded.attendance,
      party        = excluded.party,
      note         = excluded.note,
      sex          = coalesce(excluded.sex, en.sex),
      birth_date   = coalesce(excluded.birth_date, en.birth_date),
      birth_year   = coalesce(excluded.birth_year, en.birth_year),
      responded_at = now()
    returning en.id into eid;
    v_status := 'pending';
  end if;

  if ev.date_poll then
    delete from public.entry_availability where entry_id = eid;
    insert into public.entry_availability (entry_id, date_id, answer)
      select eid, d.id, p_answers ->> (d.id::text) from public.event_dates d where d.event_id = ev.id;
  end if;

  return jsonb_build_object('ok', true, 'entry_id', eid, 'status', v_status);
end $$;
