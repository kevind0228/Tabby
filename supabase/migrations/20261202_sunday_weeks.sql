-- Tabby: weeks now start on Sunday (were Monday).
-- 1) Move saved weekly goals and rest weeks from their Monday to the Sunday before it,
--    so this week's goal and any rest week line up with the new Sunday-start weeks.
-- 2) Server-side fallbacks that worked out "the start of the week" now use Sunday.
-- The app already sends Sunday as p_week everywhere else.

update public.weekly_goals set week_start = week_start - 1 where extract(isodow from week_start) = 1;
update public.rest_weeks   set week_start = week_start - 1 where extract(isodow from week_start) = 1;
update public.clowder_messages set meta = jsonb_set(meta, '{day}', to_jsonb(((meta->>'day')::date - 1)::text))
  where kind = 'rest' and meta ? 'day' and extract(isodow from (meta->>'day')::date) = 1;

create or replace function public.set_weekly_goal(p_goal int, p_week date default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); wk date := coalesce(p_week, (date_trunc('week', now() + interval '1 day') - interval '1 day')::date); starts date;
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

create or replace function public.rest_status(p_user uuid, p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  w date; run int := 0; earned int := 0; used int; g int; d int;
  first_week date := greatest(p_week - 52 * 7, (select (date_trunc('week', u.created_at + interval '1 day') - interval '1 day')::date from auth.users u where u.id = p_user));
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

create or replace function public.clowder_streak(p_clowder uuid, p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  w date; r jsonb; run int := 0; best int := 0; total int := 0; now_hit boolean;
  start_week date := greatest(p_week - 52 * 7, (select (date_trunc('week', c.created_at + interval '1 day') - interval '1 day')::date from public.clowders c where c.id = p_clowder));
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
