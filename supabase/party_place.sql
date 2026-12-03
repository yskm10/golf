-- 表彰式・打上げの会場（2026-12-03）：ゴルフ場／別会場、と、メモ（店名・時間など）
alter table public.events add column if not exists party_place text, add column if not exists party_note text;
alter table public.events drop constraint if exists events_party_place_check;
alter table public.events add constraint events_party_place_check check (party_place is null or party_place in ('course','other'));

-- 出欠フォームに、会場の情報を返す（form_get の返す項目に、party_place と party_note を追加）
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
      'is_open', ev.form_open and (ev.form_deadline is null or ev.form_deadline > now())
    ),
    'players', '[]'::jsonb
  );
end $$;
