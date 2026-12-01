-- Tabby: Clowders part 3. "Going today?" plans, weekly goal history (changes start next Monday),
-- rest weeks with passes, the team's weekly result + streak, and the Monday recap.
-- Run after 20261201b_clowder_chat_visibility.sql.
--
-- Team math for one week:
--   * People on a rest week are left out.
--   * Each person counts up to their goal + 1 (one bonus workout can cover a small gap, not a no-show).
--   * The team hits the week at 80% of everyone's goals added up.
-- Streak: weeks in a row the team hit. A miss resets the streak but never the "weeks hit" total or the best streak.
-- Rest passes: 1 free pass a month, plus 1 bonus pass for every 4 weeks in a row you hit your own goal (hold 1 at a time).

/* ---------- weekly goal history ---------- */
create table if not exists public.weekly_goals (
  user_id uuid not null references auth.users (id) on delete cascade,
  week_start date not null,
  goal smallint not null check (goal between 1 and 7),
  primary key (user_id, week_start)
);
alter table public.weekly_goals enable row level security;

create or replace function public.goal_for(p_user uuid, p_week date)
returns int
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(
    (select g.goal from public.weekly_goals g where g.user_id = p_user and g.week_start <= p_week order by g.week_start desc limit 1),
    (select g.goal from public.weekly_goals g where g.user_id = p_user order by g.week_start limit 1),
    (select p.weekly_goal from public.profiles p where p.id = p_user),
    3)::int;
$$;

/* The first goal you ever set starts right away. After that, a new goal starts next Monday,
   so nobody can lower their goal midweek to look good. p_week is this week's Monday. */
drop function if exists public.set_weekly_goal(int);
create or replace function public.set_weekly_goal(p_goal int, p_week date default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); wk date := coalesce(p_week, date_trunc('week', now())::date); starts date;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_goal is null or p_goal < 1 or p_goal > 7 then return jsonb_build_object('status', 'bad_goal'); end if;
  if not exists (select 1 from public.weekly_goals g where g.user_id = uid) then
    insert into public.weekly_goals (user_id, week_start, goal) values (uid, wk, p_goal);
    starts := wk;
  else
    insert into public.weekly_goals (user_id, week_start, goal) values (uid, wk, public.goal_for(uid, wk)) on conflict do nothing;
    insert into public.weekly_goals (user_id, week_start, goal) values (uid, wk + 7, p_goal)
      on conflict (user_id, week_start) do update set goal = excluded.goal;
    starts := wk + 7;
  end if;
  update public.profiles set weekly_goal = p_goal where id = uid;
  return jsonb_build_object('status', 'ok', 'from', starts);
end; $$;

/* ---------- rest weeks ---------- */
create table if not exists public.rest_weeks (
  user_id uuid not null references auth.users (id) on delete cascade,
  week_start date not null,
  source text not null check (source in ('free', 'bonus')),
  created_at timestamptz not null default now(),
  primary key (user_id, week_start)
);
alter table public.rest_weeks enable row level security;

create or replace function public.is_resting(p_user uuid, p_week date)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (select 1 from public.rest_weeks r where r.user_id = p_user and r.week_start = p_week);
$$;

/* Free pass left this month? Bonus passes banked? How many weeks toward the next bonus? */
create or replace function public.rest_status(p_user uuid, p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  w date; run int := 0; earned int := 0; used int; g int; d int;
  first_week date := greatest(p_week - 52 * 7, (select date_trunc('week', u.created_at)::date from auth.users u where u.id = p_user));
begin
  w := coalesce(first_week, p_week - 52 * 7);
  while w < p_week loop
    if not public.is_resting(p_user, w) then
      g := public.goal_for(p_user, w);
      select count(*) into d from public.workout_days(p_user, w, w + 6);
      if d >= g then
        run := run + 1;
        if run = 4 then earned := earned + 1; run := 0; end if;
      else
        run := 0;
      end if;
    end if;
    w := w + 7;
  end loop;
  select count(*) into used from public.rest_weeks r where r.user_id = p_user and r.source = 'bonus' and r.week_start >= p_week - 52 * 7;
  return jsonb_build_object(
    'free', not exists (select 1 from public.rest_weeks r where r.user_id = p_user and r.source = 'free'
                        and date_trunc('month', r.week_start) = date_trunc('month', p_week) and r.week_start <> p_week),
    'bonus', greatest(0, least(1, earned - used)),
    'toward', run,
    'resting', public.is_resting(p_user, p_week),
    'source', (select r.source from public.rest_weeks r where r.user_id = p_user and r.week_start = p_week)
  );
end; $$;

/* ---------- Clowder chat: plan and rest notes ---------- */
alter table public.clowder_messages add column if not exists kind text not null default 'text';
alter table public.clowder_messages add column if not exists meta jsonb not null default '{}'::jsonb;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'clowder_messages_kind_check') then
    alter table public.clowder_messages add constraint clowder_messages_kind_check check (kind in ('text', 'plan', 'rest'));
  end if;
end $$;

/* Post (or update) a note in every Clowder you're in. One note per kind per day. */
create or replace function public.post_clowder_note(p_user uuid, p_kind text, p_body text, p_meta jsonb)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare c uuid;
begin
  for c in select m.clowder_id from public.clowder_members m where m.user_id = p_user and m.status = 'joined' loop
    if exists (select 1 from public.clowder_messages x where x.clowder_id = c and x.sender = p_user and x.kind = p_kind and x.meta->>'day' = p_meta->>'day') then
      update public.clowder_messages set body = p_body, meta = p_meta, created_at = now()
        where clowder_id = c and sender = p_user and kind = p_kind and meta->>'day' = p_meta->>'day';
    else
      insert into public.clowder_messages (clowder_id, sender, body, kind, meta) values (c, p_user, p_body, p_kind, p_meta);
    end if;
  end loop;
end; $$;

create or replace function public.take_rest_week(p_week date)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); st jsonb; src text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if public.is_resting(uid, p_week) then return jsonb_build_object('status', 'already'); end if;
  st := public.rest_status(uid, p_week);
  if (st->>'free')::boolean then src := 'free';
  elsif (st->>'bonus')::int > 0 then src := 'bonus';
  else return jsonb_build_object('status', 'none_left', 'toward', st->'toward');
  end if;
  insert into public.rest_weeks (user_id, week_start, source) values (uid, p_week, src);
  perform public.post_clowder_note(uid, 'rest', 'is taking a rest week 😴', jsonb_build_object('day', p_week));
  return jsonb_build_object('status', 'ok', 'source', src);
end; $$;

/* Changed your mind? Ending the rest week this week gives the pass back. */
create or replace function public.end_rest_week(p_week date)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.rest_weeks where user_id = uid and week_start = p_week;
  delete from public.clowder_messages where sender = uid and kind = 'rest' and meta->>'day' = p_week::text;
  return jsonb_build_object('status', 'ok');
end; $$;

/* ---------- "Going today?" ---------- */
create table if not exists public.clowder_plans (
  user_id uuid not null references auth.users (id) on delete cascade,
  day date not null,
  slot text not null check (slot in ('morning', 'lunch', 'afterwork', 'evening', 'time')),
  at_time text check (at_time is null or at_time ~ '^[0-2][0-9]:[0-5][0-9]$'),
  created_at timestamptz not null default now(),
  primary key (user_id, day)
);
alter table public.clowder_plans enable row level security;

create or replace function public.plan_label(p_slot text, p_time text)
returns text
language sql
stable
set search_path to ''
as $$
  select case p_slot
    when 'morning' then 'in the morning'
    when 'lunch' then 'at lunch'
    when 'afterwork' then 'after work'
    when 'evening' then 'in the evening'
    else 'at ' || to_char(('2000-01-01 ' || coalesce(p_time, '12:00'))::timestamp, 'FMHH12:MI AM')
  end;
$$;

create or replace function public.set_plan(p_day date, p_slot text, p_time text default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); t text := case when p_slot = 'time' then p_time else null end;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_slot not in ('morning', 'lunch', 'afterwork', 'evening', 'time') then return jsonb_build_object('status', 'bad_slot'); end if;
  if p_slot = 'time' and (t is null or t !~ '^[0-2][0-9]:[0-5][0-9]$') then return jsonb_build_object('status', 'bad_time'); end if;
  if p_day < current_date - 1 or p_day > current_date + 1 then return jsonb_build_object('status', 'bad_day'); end if;
  insert into public.clowder_plans (user_id, day, slot, at_time) values (uid, p_day, p_slot, t)
    on conflict (user_id, day) do update set slot = excluded.slot, at_time = excluded.at_time, created_at = now();
  perform public.post_clowder_note(uid, 'plan', 'is going to the gym ' || public.plan_label(p_slot, t),
    jsonb_build_object('day', p_day, 'slot', p_slot, 'time', t));
  return jsonb_build_object('status', 'ok');
end; $$;

create or replace function public.clear_plan(p_day date)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.clowder_plans where user_id = uid and day = p_day;
  delete from public.clowder_messages where sender = uid and kind = 'plan' and meta->>'day' = p_day::text;
  return jsonb_build_object('status', 'ok');
end; $$;

/* ---------- the team's week & streak ---------- */
create or replace function public.clowder_week(p_clowder uuid, p_week date)
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  with mem as (
    select m.user_id,
           public.is_resting(m.user_id, p_week) as resting,
           public.goal_for(m.user_id, p_week) as goal,
           (select count(*) from public.workout_days(m.user_id, p_week, p_week + 6))::int as done
    from public.clowder_members m
    where m.clowder_id = p_clowder and m.status = 'joined' and m.joined_at < (p_week + 7)::timestamptz
  ), t as (
    select coalesce(sum(least(done, goal + 1)) filter (where not resting), 0)::int as counted,
           coalesce(sum(goal) filter (where not resting), 0)::int as goals
    from mem
  )
  select jsonb_build_object('counted', counted, 'goals', goals, 'target', ceil(goals * 0.8)::int,
                            'hit', goals > 0 and counted >= ceil(goals * 0.8), 'neutral', goals = 0)
  from t;
$$;

/* Streak as of p_week: weeks in a row hit (this week counts once it's hit), the best run, and all weeks hit. */
create or replace function public.clowder_streak(p_clowder uuid, p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  w date; r jsonb; run int := 0; best int := 0; total int := 0; now_hit boolean;
  start_week date := greatest(p_week - 52 * 7, (select date_trunc('week', c.created_at)::date from public.clowders c where c.id = p_clowder));
begin
  w := coalesce(start_week, p_week);
  while w < p_week loop
    r := public.clowder_week(p_clowder, w);
    if not (r->>'neutral')::boolean then
      if (r->>'hit')::boolean then run := run + 1; total := total + 1; best := greatest(best, run);
      else run := 0;
      end if;
    end if;
    w := w + 7;
  end loop;
  r := public.clowder_week(p_clowder, p_week);
  now_hit := (r->>'hit')::boolean;
  if now_hit then run := run + 1; total := total + 1; best := greatest(best, run); end if;
  return jsonb_build_object('current', run, 'best', best, 'total', total, 'week_hit', now_hit, 'week', r);
end; $$;

/* ---------- Monday recap for one finished week ---------- */
create or replace function public.clowder_recap(p_clowder uuid, p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); wk_end timestamptz := (p_week + 7)::timestamptz; mem jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not public.is_clowder_member(p_clowder, uid) then return jsonb_build_object('status', 'not_member'); end if;
  if (select c.created_at from public.clowders c where c.id = p_clowder) >= wk_end then return jsonb_build_object('status', 'too_new'); end if;
  select coalesce(jsonb_agg(x order by (x->>'over')::int desc, (x->>'done')::int desc), '[]'::jsonb) into mem from (
    select jsonb_build_object(
      'user', m.user_id, 'name', public.public_name(m.user_id), 'me', m.user_id = uid,
      'goal', g.goal, 'done', d.done, 'over', d.done - g.goal,
      'resting', public.is_resting(m.user_id, p_week),
      'hit', d.done >= g.goal and not public.is_resting(m.user_id, p_week),
      'comeback', d.done >= g.goal and not public.is_resting(m.user_id, p_week)
                  and m.joined_at < p_week::timestamptz
                  and not public.is_resting(m.user_id, p_week - 7)
                  and (select count(*) from public.workout_days(m.user_id, p_week - 7, p_week - 1)) < public.goal_for(m.user_id, p_week - 7),
      'hype', (select count(*) from public.clowder_reactions r where r.clowder_id = p_clowder and r.reactor = m.user_id
                 and r.created_at >= p_week::timestamptz and r.created_at < wk_end)
            + (select count(*) from public.pokes p where p.sender = m.user_id and p.created_at >= p_week::timestamptz and p.created_at < wk_end
                 and public.is_clowder_member(p_clowder, p.recipient))
    ) as x
    from public.clowder_members m
    cross join lateral (select public.goal_for(m.user_id, p_week) as goal) g
    cross join lateral (select count(*)::int as done from public.workout_days(m.user_id, p_week, p_week + 6)) d
    where m.clowder_id = p_clowder and m.status = 'joined' and m.joined_at < wk_end
  ) z;
  return jsonb_build_object('status', 'ok', 'week', p_week, 'members', mem,
                            'team', public.clowder_week(p_clowder, p_week),
                            'streak', public.clowder_streak(p_clowder, p_week));
end; $$;

/* ---------- feed & my_clowders, now with plans, rest weeks, goals and streaks ---------- */
create or replace function public.clowder_feed(p_clowder uuid, p_before timestamptz default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not public.is_clowder_member(p_clowder, uid) then return jsonb_build_object('status', 'not_member'); end if;
  return jsonb_build_object(
    'status', 'ok',
    'messages', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.id, 'user', m.sender, 'name', public.public_name(m.sender), 'mine', m.sender = uid,
                                          'body', m.body, 'at', m.created_at, 'kind', m.kind, 'meta', m.meta) order by m.created_at)
      from (select * from public.clowder_messages x
            where x.clowder_id = p_clowder and x.created_at < coalesce(p_before, 'infinity'::timestamptz)
              and not public.is_blocked(uid, x.sender)
            order by x.created_at desc limit 60) m
    ), '[]'::jsonb),
    'more', (select count(*) > 60 from (select 1 from public.clowder_messages x
            where x.clowder_id = p_clowder and x.created_at < coalesce(p_before, 'infinity'::timestamptz) limit 61) z),
    'events', case when p_before is not null then '[]'::jsonb else public.clowder_events(p_clowder, uid, now() - interval '14 days', 60) end
  );
end; $$;

drop function if exists public.my_clowders(date);
create or replace function public.my_clowders(p_week date, p_today date default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); td date := coalesce(p_today, current_date);
begin
  if uid is null then raise exception 'not signed in'; end if;
  return jsonb_build_object(
    'clowders', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'name', c.name, 'emoji', c.emoji, 'created_at', c.created_at,
        'owner', mine.role = 'owner',
        'members', (
          select coalesce(jsonb_agg(jsonb_build_object(
            'user', m.user_id, 'name', public.public_name(m.user_id), 'me', m.user_id = uid,
            'goal', public.goal_for(m.user_id, p_week),
            'done', (select count(*) from public.workout_days(m.user_id, p_week, p_week + 6)),
            'last_day', (select max(d) from public.workout_days(m.user_id, p_week - 60, p_week + 6) d),
            'resting', public.is_resting(m.user_id, p_week),
            'plan', (select jsonb_build_object('slot', pl.slot, 'time', pl.at_time) from public.clowder_plans pl where pl.user_id = m.user_id and pl.day = td),
            'live', s.started_at is not null,
            'started_at', s.started_at,
            'owner', m.role = 'owner',
            'joined_at', m.joined_at
          ) order by (m.user_id = uid) desc, m.joined_at), '[]'::jsonb)
          from public.clowder_members m
          left join public.profiles p on p.id = m.user_id
          left join lateral (
            select w.started_at from public.workout_sessions w
            where w.user_id = m.user_id and w.ended_at is null and w.started_at > now() - interval '3 hours'
              and (m.user_id = uid or coalesce(p.gym_visibility, 'friends') <> 'nobody')
            order by w.started_at desc limit 1
          ) s on true
          where m.clowder_id = c.id and m.status = 'joined'
        ),
        'pending', (
          select coalesce(jsonb_agg(jsonb_build_object('user', m.user_id, 'name', public.public_name(m.user_id)) order by m.created_at), '[]'::jsonb)
          from public.clowder_members m where m.clowder_id = c.id and m.status = 'invited'
        ),
        'unread', (select count(*) from public.clowder_messages x
                   where x.clowder_id = c.id and x.sender <> uid and x.created_at > coalesce(mine.last_read_at, mine.joined_at, mine.created_at)
                     and not public.is_blocked(uid, x.sender)),
        'last_msg', (select jsonb_build_object('name', public.public_name(x.sender), 'mine', x.sender = uid, 'body', x.body, 'at', x.created_at, 'kind', x.kind)
                     from public.clowder_messages x where x.clowder_id = c.id and not public.is_blocked(uid, x.sender)
                     order by x.created_at desc limit 1),
        'recent', public.clowder_events(c.id, uid, p_week::timestamp, 3),
        'streak', public.clowder_streak(c.id, p_week)
      ) order by mine.joined_at)
      from public.clowder_members mine join public.clowders c on c.id = mine.clowder_id
      where mine.user_id = uid and mine.status = 'joined'
    ), '[]'::jsonb),
    'invites', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'name', c.name, 'emoji', c.emoji,
        'from', public.public_name(mine.invited_by),
        'count', (select count(*) from public.clowder_members m where m.clowder_id = c.id and m.status = 'joined')
      ) order by mine.created_at desc)
      from public.clowder_members mine join public.clowders c on c.id = mine.clowder_id
      where mine.user_id = uid and mine.status = 'invited'
        and not (mine.invited_by is not null and public.is_blocked(uid, mine.invited_by))
    ), '[]'::jsonb),
    'goal', public.goal_for(uid, p_week),
    'next_goal', (select g.goal from public.weekly_goals g where g.user_id = uid and g.week_start > p_week order by g.week_start desc limit 1),
    'goal_set', exists (select 1 from public.weekly_goals g where g.user_id = uid),
    'plan', (select jsonb_build_object('slot', pl.slot, 'time', pl.at_time) from public.clowder_plans pl where pl.user_id = uid and pl.day = td),
    'passes', public.rest_status(uid, p_week),
    'visibility', coalesce((select p.gym_visibility from public.profiles p where p.id = uid), 'friends'),
    'limit', 3
  );
end; $$;

/* ---------- permissions ---------- */
revoke execute on function public.goal_for(uuid, date) from public, anon, authenticated;
revoke execute on function public.is_resting(uuid, date) from public, anon, authenticated;
revoke execute on function public.rest_status(uuid, date) from public, anon, authenticated;
revoke execute on function public.post_clowder_note(uuid, text, text, jsonb) from public, anon, authenticated;
revoke execute on function public.clowder_week(uuid, date) from public, anon, authenticated;
revoke execute on function public.clowder_streak(uuid, date) from public, anon, authenticated;
revoke execute on function public.set_weekly_goal(int, date) from public, anon;
revoke execute on function public.take_rest_week(date) from public, anon;
revoke execute on function public.end_rest_week(date) from public, anon;
revoke execute on function public.set_plan(date, text, text) from public, anon;
revoke execute on function public.clear_plan(date) from public, anon;
revoke execute on function public.clowder_recap(uuid, date) from public, anon;
revoke execute on function public.my_clowders(date, date) from public, anon;
grant execute on function public.set_weekly_goal(int, date) to authenticated;
grant execute on function public.take_rest_week(date) to authenticated;
grant execute on function public.end_rest_week(date) to authenticated;
grant execute on function public.set_plan(date, text, text) to authenticated;
grant execute on function public.clear_plan(date) to authenticated;
grant execute on function public.clowder_recap(uuid, date) to authenticated;
grant execute on function public.my_clowders(date, date) to authenticated;
