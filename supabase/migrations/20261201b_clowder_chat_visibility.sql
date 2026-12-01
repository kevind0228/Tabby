-- Tabby: Clowders part 2. Who sees you at the gym, Clowder chat + feed, reactions.
-- Run after 20261201_clowders.sql. Additive only (replaces a few functions with versions that respect the new setting).

/* ---------- who can see you at the gym ----------
   friends : all friends (and Clowder-mates) see you on the Live Gym
   clowder : only people in a Clowder with you
   nobody  : you never show as working out. Clowders still see your weekly progress. */
alter table public.profiles add column if not exists gym_visibility text not null default 'friends';
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_gym_visibility_check') then
    alter table public.profiles add constraint profiles_gym_visibility_check check (gym_visibility in ('friends', 'clowder', 'nobody'));
  end if;
end $$;

create or replace function public.sees_live(viewer uuid, owner uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select viewer = owner or (
    not public.is_blocked(viewer, owner) and
    case coalesce((select p.gym_visibility from public.profiles p where p.id = owner), 'friends')
      when 'friends' then public.are_friends(viewer, owner) or public.in_same_clowder(viewer, owner)
      when 'clowder' then public.in_same_clowder(viewer, owner)
      else false
    end
  );
$$;

create or replace function public.set_gym_visibility(p_vis text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_vis not in ('friends', 'clowder', 'nobody') then return jsonb_build_object('status', 'bad'); end if;
  update public.profiles set gym_visibility = p_vis where id = uid;
  return jsonb_build_object('status', 'ok');
end; $$;

/* Live updates only reach people allowed to see you. */
drop policy if exists "friends see sessions" on public.workout_sessions;
create policy "friends see sessions" on public.workout_sessions for select to authenticated
  using (user_id <> (select auth.uid()) and public.sees_live((select auth.uid()), workout_sessions.user_id));

/* Live Gym: same as before, but a friend who's hidden shows as not at the gym. */
create or replace function public.friends_gym()
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  return coalesce((
    select jsonb_agg(row_to_json(x)::jsonb order by x.rank, x.started_at desc nulls last, lower(x.name))
    from (
      select fr.other as "user",
             public.public_name(fr.other) as name,
             s.day, s.started_at, s.ended_at, s.last_active_at,
             case when s.started_at is null then 'idle'
                  when s.ended_at is null and s.started_at > now() - interval '3 hours' then 'live'
                  when s.ended_at > now() - interval '12 hours' then 'done'
                  else 'idle' end as status,
             case when s.started_at is null then 3
                  when s.ended_at is null and s.started_at > now() - interval '3 hours' then 1
                  when s.ended_at > now() - interval '12 hours' then 2
                  else 3 end as rank,
             coalesce((select count(*) from public.exercise_entries e where e.user_id = fr.other and e.day = s.day), 0) as exercises,
             coalesce((select count(*) from public.exercise_sets x join public.exercise_entries e on e.id = x.entry_id
                       where e.user_id = fr.other and e.day = s.day and x.done and not x.warmup), 0) as sets,
             (select max(p.created_at) from public.pokes p where p.sender = uid and p.recipient = fr.other) as last_sent
      from (select case when f.requester = uid then f.addressee else f.requester end as other
            from public.friendships f where f.status = 'accepted' and uid in (f.requester, f.addressee)) fr
      left join lateral (
        select w.day, w.started_at, w.ended_at, w.last_active_at
        from public.workout_sessions w
        where w.user_id = fr.other and w.started_at > now() - interval '36 hours' and public.sees_live(uid, fr.other)
        order by w.started_at desc limit 1
      ) s on true
    ) x
  ), '[]'::jsonb);
end; $$;

/* 1:1 chat: a hidden friend's workouts no longer show up as "finished a workout". */
create or replace function public.chat_history(p_with uuid, p_before timestamptz default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if public.is_blocked(uid, p_with) then return jsonb_build_object('status', 'blocked'); end if;
  if not public.are_friends(uid, p_with) then return jsonb_build_object('status', 'not_friends'); end if;
  return jsonb_build_object(
    'status', 'ok',
    'messages', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.id, 'mine', m.sender = uid, 'body', m.body, 'at', m.created_at, 'read', m.read_at is not null) order by m.created_at)
      from (select * from public.messages x
            where least(x.sender, x.recipient) = least(uid, p_with) and greatest(x.sender, x.recipient) = greatest(uid, p_with)
              and x.created_at < coalesce(p_before, 'infinity'::timestamptz)
            order by x.created_at desc limit 60) m
    ), '[]'::jsonb),
    'more', (select count(*) > 60 from (select 1 from public.messages x
            where least(x.sender, x.recipient) = least(uid, p_with) and greatest(x.sender, x.recipient) = greatest(uid, p_with)
              and x.created_at < coalesce(p_before, 'infinity'::timestamptz) limit 61) z),
    'events', case when p_before is not null then '[]'::jsonb else coalesce((
      select jsonb_agg(jsonb_build_object('mine', w.user_id = uid, 'started', w.started_at, 'ended', w.ended_at,
               'sets', (select count(*) from public.exercise_sets s join public.exercise_entries e on e.id = s.entry_id
                        where e.user_id = w.user_id and e.day = w.day and s.done and not s.warmup)) order by w.ended_at)
      from public.workout_sessions w
      where (w.user_id = uid or (w.user_id = p_with and public.sees_live(uid, p_with)))
        and w.ended_at is not null and w.ended_at > now() - interval '14 days'
    ), '[]'::jsonb) end
  );
end; $$;

/* ---------- Clowder chat & reactions ---------- */
alter table public.clowder_members add column if not exists last_read_at timestamptz;

create table if not exists public.clowder_messages (
  id uuid primary key default gen_random_uuid(),
  clowder_id uuid not null references public.clowders (id) on delete cascade,
  sender uuid not null references auth.users (id) on delete cascade,
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now()
);
create index if not exists clowder_messages_idx on public.clowder_messages (clowder_id, created_at desc);
create index if not exists clowder_messages_sender_idx on public.clowder_messages (sender, created_at desc);
alter table public.clowder_messages enable row level security;
/* Read access is only so live updates reach members. Sending goes through send_clowder_message(). */
drop policy if exists "members read clowder chat" on public.clowder_messages;
create policy "members read clowder chat" on public.clowder_messages for select to authenticated
  using (exists (select 1 from public.clowder_members m where m.clowder_id = clowder_messages.clowder_id and m.user_id = (select auth.uid()) and m.status = 'joined'));

create table if not exists public.clowder_reactions (
  clowder_id uuid not null references public.clowders (id) on delete cascade,
  target uuid not null references auth.users (id) on delete cascade,
  day date not null,
  reactor uuid not null references auth.users (id) on delete cascade,
  kind text not null check (kind in ('flex', 'fire', 'clap', 'paw')),
  created_at timestamptz not null default now(),
  primary key (clowder_id, target, day, reactor, kind)
);
alter table public.clowder_reactions enable row level security;
-- No policies: only through the functions below.

create or replace function public.is_clowder_member(p_clowder uuid, p_user uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = p_user and m.status = 'joined');
$$;

/* Reactions on one finished workout, as {"flex": 2, ...} plus the ones you gave. */
create or replace function public.clowder_reacts(p_clowder uuid, p_target uuid, p_day date, p_viewer uuid)
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  select jsonb_build_object(
    'counts', coalesce((select jsonb_object_agg(k.kind, k.n) from (select r.kind, count(*) as n from public.clowder_reactions r
                         where r.clowder_id = p_clowder and r.target = p_target and r.day = p_day group by r.kind) k), '{}'::jsonb),
    'mine', coalesce((select jsonb_agg(r.kind) from public.clowder_reactions r
                       where r.clowder_id = p_clowder and r.target = p_target and r.day = p_day and r.reactor = p_viewer), '[]'::jsonb)
  );
$$;

/* Finished workouts of current members since p_since (newest last), with reactions. */
create or replace function public.clowder_events(p_clowder uuid, p_viewer uuid, p_since timestamptz, p_limit int)
returns jsonb
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(jsonb_agg(ev order by (ev->>'ended')), '[]'::jsonb) from (
    select jsonb_build_object(
      'user', w.user_id, 'name', public.public_name(w.user_id), 'mine', w.user_id = p_viewer, 'day', w.day,
      'started', w.started_at, 'ended', w.ended_at,
      'sets', (select count(*) from public.exercise_sets s join public.exercise_entries e on e.id = s.entry_id
               where e.user_id = w.user_id and e.day = w.day and s.done and not s.warmup),
      'reacts', public.clowder_reacts(p_clowder, w.user_id, w.day, p_viewer)
    ) as ev
    from public.workout_sessions w
    join public.clowder_members m on m.clowder_id = p_clowder and m.user_id = w.user_id and m.status = 'joined'
    where w.ended_at is not null and w.ended_at > p_since
    order by w.ended_at desc
    limit p_limit
  ) z;
$$;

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
      select jsonb_agg(jsonb_build_object('id', m.id, 'user', m.sender, 'name', public.public_name(m.sender), 'mine', m.sender = uid, 'body', m.body, 'at', m.created_at) order by m.created_at)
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

create or replace function public.send_clowder_message(p_clowder uuid, p_body text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); b text := btrim(coalesce(p_body, '')); m public.clowder_messages;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if char_length(b) = 0 then return jsonb_build_object('status', 'empty'); end if;
  if char_length(b) > 1000 then return jsonb_build_object('status', 'too_long'); end if;
  if not public.is_clowder_member(p_clowder, uid) then return jsonb_build_object('status', 'not_member'); end if;
  if (select count(*) from public.clowder_messages x where x.sender = uid and x.created_at > now() - interval '1 minute') >= 30 then
    return jsonb_build_object('status', 'too_fast');
  end if;
  insert into public.clowder_messages (clowder_id, sender, body) values (p_clowder, uid, b) returning * into m;
  update public.clowder_members set last_read_at = m.created_at where clowder_id = p_clowder and user_id = uid;
  return jsonb_build_object('status', 'sent', 'id', m.id, 'at', m.created_at);
end; $$;

/* Tap a reaction on someone's finished workout; tap again to take it back. */
create or replace function public.react_clowder(p_clowder uuid, p_user uuid, p_day date, p_kind text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_kind not in ('flex', 'fire', 'clap', 'paw') then return jsonb_build_object('status', 'bad_kind'); end if;
  if p_user = uid then return jsonb_build_object('status', 'self'); end if;
  if not public.is_clowder_member(p_clowder, uid) or not public.is_clowder_member(p_clowder, p_user) then
    return jsonb_build_object('status', 'not_member');
  end if;
  if exists (select 1 from public.clowder_reactions r where r.clowder_id = p_clowder and r.target = p_user and r.day = p_day and r.reactor = uid and r.kind = p_kind) then
    delete from public.clowder_reactions where clowder_id = p_clowder and target = p_user and day = p_day and reactor = uid and kind = p_kind;
    return jsonb_build_object('status', 'removed');
  end if;
  insert into public.clowder_reactions (clowder_id, target, day, reactor, kind) values (p_clowder, p_user, p_day, uid, p_kind);
  return jsonb_build_object('status', 'added');
end; $$;

create or replace function public.mark_clowder_read(p_clowder uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  update public.clowder_members set last_read_at = now() where clowder_id = p_clowder and user_id = uid;
end; $$;

/* my_clowders, now with: unread chat count, last message, this week's finished workouts, your gym visibility,
   and "live" only for members who let Clowders see them. */
create or replace function public.my_clowders(p_week date)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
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
            'goal', coalesce(p.weekly_goal, 3),
            'done', (select count(*) from public.workout_days(m.user_id, p_week, p_week + 6)),
            'last_day', (select max(d) from public.workout_days(m.user_id, p_week - 60, p_week + 6) d),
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
        'last_msg', (select jsonb_build_object('name', public.public_name(x.sender), 'mine', x.sender = uid, 'body', x.body, 'at', x.created_at)
                     from public.clowder_messages x where x.clowder_id = c.id and not public.is_blocked(uid, x.sender)
                     order by x.created_at desc limit 1),
        'recent', public.clowder_events(c.id, uid, p_week::timestamp, 3)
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
    'goal', coalesce((select p.weekly_goal from public.profiles p where p.id = uid), 3),
    'visibility', coalesce((select p.gym_visibility from public.profiles p where p.id = uid), 'friends'),
    'limit', 3
  );
end; $$;

/* ---------- permissions ---------- */
revoke execute on function public.sees_live(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.is_clowder_member(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.clowder_reacts(uuid, uuid, date, uuid) from public, anon, authenticated;
revoke execute on function public.clowder_events(uuid, uuid, timestamptz, int) from public, anon, authenticated;
revoke execute on function public.set_gym_visibility(text) from public, anon;
revoke execute on function public.clowder_feed(uuid, timestamptz) from public, anon;
revoke execute on function public.send_clowder_message(uuid, text) from public, anon;
revoke execute on function public.react_clowder(uuid, uuid, date, text) from public, anon;
revoke execute on function public.mark_clowder_read(uuid) from public, anon;
grant execute on function public.set_gym_visibility(text) to authenticated;
grant execute on function public.clowder_feed(uuid, timestamptz) to authenticated;
grant execute on function public.send_clowder_message(uuid, text) to authenticated;
grant execute on function public.react_clowder(uuid, uuid, date, text) to authenticated;
grant execute on function public.mark_clowder_read(uuid) to authenticated;

/* sees_live() is used inside the workout_sessions read policy, so signed-in users need to be able to call it there. */
grant execute on function public.sees_live(uuid, uuid) to authenticated;

/* Live updates for Clowder chat. */
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'clowder_messages') then
    alter publication supabase_realtime add table public.clowder_messages;
  end if;
end $$;
