-- 出欠フォームで、入力の前に「参加確定者の名前と人数」を見せる（幹事がオンオフ。既定はOFF）（2026-12-11、Issue #4）
--  ・events.show_participants：既定 false。コンペの作成時にも、作成後にも、切り替えられる。
--  ・ONのとき、form_get が participants（名前の配列）と participant_count を返す。見せるのは「参加確定者」だけ：
--      attendance = 'join' かつ approval = 'approved'（承認待ちの人、欠席、未回答、日程調整中の「未確定」は出さない）。
--  ・受付中（フォームが開いている）のときだけ返す。受付停止・締切後は、ONでも返さない（Issue #4：締切後は一覧も出さない）。
--  ・日程調整中のコンペ（date_poll）は返さない（まだ誰も確定していないため）。
--  ・並び順は、回答した順ではなく、よみがな順（誰が先に答えたかが分からないように）。よみがながない人は最後。
--  ・OFFのときは、現行どおり、名簿も参加者名も一切返さない。
alter table public.events add column if not exists show_participants boolean not null default false;

create or replace function public.form_get(p_form_token text)
 returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare
  ev public.events;
  v_open boolean;
  v_names jsonb := null;
  v_count int := null;
begin
  select * into ev from public.events where form_token = p_form_token;
  if not found then return null; end if;
  v_open := ev.form_open and (ev.form_deadline is null or ev.form_deadline > now());
  if ev.show_participants and v_open and not ev.date_poll then
    select coalesce(jsonb_agg(x.name order by x.k1 nulls last, x.k2 nulls last, x.name), '[]'::jsonb), count(*)::int
      into v_names, v_count
      from (select en.name, nullif(en.last_kana, '') as k1, nullif(en.first_kana, '') as k2
              from public.entries en
             where en.event_id = ev.id and en.attendance = 'join' and en.approval = 'approved') x;
  end if;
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
      'is_open', v_open,
      'participants', v_names,
      'participant_count', v_count
    ),
    'players', '[]'::jsonb
  );
end $$;
