-- Tabby: Clowders (small accountability groups), part 1.
-- Additive only. Everything goes through the functions below; the tables have no direct write access.
--
-- Rules:
--   * A Clowder holds at most 8 people (joined + invited).
--   * Each person can be in at most 3 Clowders (Pro can lift this later).
--   * You can only invite your own friends. They must accept to join.
--   * Members see each other's weekly progress (how many days they worked out), not their sets or weights.

/* Each person's weekly workout goal (days per week). Same goal in every Clowder they're in. */
alter table public.profiles add column if not exists weekly_goal smallint not null default 3;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_weekly_goal_check') then
    alter table public.profiles add constraint profiles_weekly_goal_check check (weekly_goal between 1 and 7);
  end if;
end $$;

create table if not exists public.clowders (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(trim(name)) between 1 and 30),
  emoji text not null default '🐾' check (char_length(emoji) between 1 and 16),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.clowders enable row level security;

create table if not exists public.clowder_members (
  clowder_id uuid not null references public.clowders (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  status text not null default 'invited' check (status in ('invited', 'joined')),
  role text not null default 'member' check (role in ('owner', 'member')),
  invited_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  joined_at timestamptz,
  primary key (clowder_id, user_id)
);
create index if not exists clowder_members_user_idx on public.clowder_members (user_id, status);
alter table public.clowder_members enable row level security;

/* Members can read their own Clowders' rows (used by realtime); writes only through the functions. */
drop policy if exists "members see clowder" on public.clowders;
create policy "members see clowder" on public.clowders for select to authenticated
  using (exists (select 1 from public.clowder_members m where m.clowder_id = clowders.id and m.user_id = (select auth.uid())));
drop policy if exists "see own memberships" on public.clowder_members;
create policy "see own memberships" on public.clowder_members for select to authenticated
  using (user_id = (select auth.uid()));

/* ---------- helpers ---------- */
create or replace function public.in_same_clowder(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (
    select 1 from public.clowder_members x join public.clowder_members y on y.clowder_id = x.clowder_id
    where x.user_id = a and y.user_id = b and x.status = 'joined' and y.status = 'joined'
  );
$$;

/* Friends, or Clowder-mates who haven't blocked each other, can cheer and poke. */
create or replace function public.can_cheer(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select a <> b and (public.are_friends(a, b) or (public.in_same_clowder(a, b) and not public.is_blocked(a, b)));
$$;

/* A "workout day" = a day with at least one real (non-warm-up) set. Same rule the app uses. */
create or replace function public.workout_days(p_user uuid, p_from date, p_to date)
returns setof date
language sql
stable
security definer
set search_path to ''
as $$
  select distinct e.day
  from public.exercise_entries e
  where e.user_id = p_user and e.day between p_from and p_to
    and exists (select 1 from public.exercise_sets s where s.entry_id = e.id and not s.warmup
                and (coalesce(s.reps, 0) > 0 or coalesce(s.duration_s, 0) > 0 or coalesce(s.distance, 0) > 0));
$$;

/* ---------- reading ---------- */
/* Your Clowders with this week's progress, plus invites waiting for you.
   p_week is the Monday of the current week in the person's own time zone. */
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
            order by w.started_at desc limit 1
          ) s on true
          where m.clowder_id = c.id and m.status = 'joined'
        ),
        'pending', (
          select coalesce(jsonb_agg(jsonb_build_object('user', m.user_id, 'name', public.public_name(m.user_id)) order by m.created_at), '[]'::jsonb)
          from public.clowder_members m where m.clowder_id = c.id and m.status = 'invited'
        )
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
    'limit', 3
  );
end; $$;

/* ---------- writing ---------- */
create or replace function public.set_weekly_goal(p_goal int)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_goal is null or p_goal < 1 or p_goal > 7 then return jsonb_build_object('status', 'bad_goal'); end if;
  update public.profiles set weekly_goal = p_goal where id = uid;
  return jsonb_build_object('status', 'ok');
end; $$;

/* Invite friends into a Clowder you're in. Skips anyone who isn't your friend or is already in/invited. */
create or replace function public.invite_to_clowder(p_clowder uuid, p_users uuid[])
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  u uuid;
  room int;
  added int := 0;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = uid and m.status = 'joined') then
    return jsonb_build_object('status', 'not_member');
  end if;
  perform 1 from public.clowders c where c.id = p_clowder for update;
  room := 8 - (select count(*) from public.clowder_members m where m.clowder_id = p_clowder);
  foreach u in array coalesce(p_users, '{}'::uuid[]) loop
    exit when room <= 0;
    continue when u = uid or not public.are_friends(uid, u) or public.is_blocked(uid, u);
    continue when exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = u);
    insert into public.clowder_members (clowder_id, user_id, status, role, invited_by) values (p_clowder, u, 'invited', 'member', uid);
    added := added + 1;
    room := room - 1;
  end loop;
  return jsonb_build_object('status', case when added = 0 and room <= 0 then 'full' else 'ok' end, 'added', added);
end; $$;

create or replace function public.create_clowder(p_name text, p_emoji text, p_users uuid[])
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  new_id uuid;
  nm text := left(trim(coalesce(p_name, '')), 30);
  r jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if char_length(nm) = 0 then return jsonb_build_object('status', 'bad_name'); end if;
  if (select count(*) from public.clowder_members m where m.user_id = uid and m.status = 'joined') >= 3 then
    return jsonb_build_object('status', 'limit');
  end if;
  insert into public.clowders (name, emoji, created_by)
    values (nm, coalesce(nullif(left(trim(coalesce(p_emoji, '')), 16), ''), '🐾'), uid)
    returning id into new_id;
  insert into public.clowder_members (clowder_id, user_id, status, role, invited_by, joined_at)
    values (new_id, uid, 'joined', 'owner', uid, now());
  r := public.invite_to_clowder(new_id, p_users);
  return jsonb_build_object('status', 'ok', 'id', new_id, 'invited', coalesce((r->>'added')::int, 0));
end; $$;

create or replace function public.respond_clowder(p_clowder uuid, p_accept boolean)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = uid and m.status = 'invited') then
    return jsonb_build_object('status', 'gone');
  end if;
  if not p_accept then
    delete from public.clowder_members where clowder_id = p_clowder and user_id = uid;
    return jsonb_build_object('status', 'declined');
  end if;
  if (select count(*) from public.clowder_members m where m.user_id = uid and m.status = 'joined') >= 3 then
    return jsonb_build_object('status', 'limit');
  end if;
  update public.clowder_members set status = 'joined', joined_at = now() where clowder_id = p_clowder and user_id = uid;
  return jsonb_build_object('status', 'joined', 'name', (select c.name from public.clowders c where c.id = p_clowder));
end; $$;

/* Leave a Clowder. The last one out turns off the lights. If the owner leaves, the longest-standing member takes over. */
create or replace function public.leave_clowder(p_clowder uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); was_owner boolean;
begin
  if uid is null then raise exception 'not signed in'; end if;
  select m.role = 'owner' into was_owner from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = uid;
  if not found then return jsonb_build_object('status', 'gone'); end if;
  delete from public.clowder_members where clowder_id = p_clowder and user_id = uid;
  if not exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.status = 'joined') then
    delete from public.clowders where id = p_clowder;
    return jsonb_build_object('status', 'closed');
  end if;
  if was_owner then
    update public.clowder_members set role = 'owner'
      where clowder_id = p_clowder and user_id = (
        select m.user_id from public.clowder_members m where m.clowder_id = p_clowder and m.status = 'joined' order by m.joined_at limit 1);
  end if;
  return jsonb_build_object('status', 'left');
end; $$;

/* Cancel an invite you (or anyone in the Clowder) sent that hasn't been answered yet. */
create or replace function public.cancel_clowder_invite(p_clowder uuid, p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = uid and m.status = 'joined') then
    return jsonb_build_object('status', 'not_member');
  end if;
  delete from public.clowder_members where clowder_id = p_clowder and user_id = p_user and status = 'invited';
  return jsonb_build_object('status', 'ok');
end; $$;

create or replace function public.rename_clowder(p_clowder uuid, p_name text, p_emoji text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); nm text := left(trim(coalesce(p_name, '')), 30);
begin
  if uid is null then raise exception 'not signed in'; end if;
  if char_length(nm) = 0 then return jsonb_build_object('status', 'bad_name'); end if;
  if not exists (select 1 from public.clowder_members m where m.clowder_id = p_clowder and m.user_id = uid and m.status = 'joined') then
    return jsonb_build_object('status', 'not_member');
  end if;
  update public.clowders set name = nm, emoji = coalesce(nullif(left(trim(coalesce(p_emoji, '')), 16), ''), emoji) where id = p_clowder;
  return jsonb_build_object('status', 'ok');
end; $$;

/* ---------- cheers & pokes now also work between Clowder-mates ---------- */
create or replace function public.send_poke(p_to uuid, p_kind text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_kind not in ('poke', 'flex', 'fire', 'clap', 'paw', 'party') then return jsonb_build_object('status', 'bad_kind'); end if;
  if not public.can_cheer(uid, p_to) then return jsonb_build_object('status', 'not_friends'); end if;
  if p_kind = 'poke' and exists (select 1 from public.pokes p where p.sender = uid and p.recipient = p_to and p.kind = 'poke' and p.created_at > now() - interval '1 hour') then
    return jsonb_build_object('status', 'too_soon');
  end if;
  if exists (select 1 from public.pokes p where p.sender = uid and p.recipient = p_to and p.kind = p_kind and p.created_at > now() - interval '1 minute') then
    return jsonb_build_object('status', 'too_soon');
  end if;
  if (select count(*) from public.pokes p where p.sender = uid and p.created_at > now() - interval '1 hour') >= 60 then
    return jsonb_build_object('status', 'too_many');
  end if;
  insert into public.pokes (sender, recipient, kind) values (uid, p_to, p_kind);
  delete from public.pokes p where p.recipient = p_to and p.created_at < now() - interval '30 days';
  return jsonb_build_object('status', 'sent', 'name', public.public_name(p_to));
end; $$;

create or replace function public.my_pokes()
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
    select jsonb_agg(jsonb_build_object('id', p.id, 'user', p.sender, 'name', public.public_name(p.sender), 'kind', p.kind, 'at', p.created_at, 'seen', p.seen_at is not null) order by p.created_at desc)
    from (select * from public.pokes p where p.recipient = uid and p.created_at > now() - interval '48 hours'
          and public.can_cheer(uid, p.sender) order by p.created_at desc limit 30) p
  ), '[]'::jsonb);
end; $$;

/* ---------- permissions ---------- */
revoke execute on function public.in_same_clowder(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.can_cheer(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.workout_days(uuid, date, date) from public, anon, authenticated;
revoke execute on function public.my_clowders(date) from public, anon;
revoke execute on function public.set_weekly_goal(int) from public, anon;
revoke execute on function public.invite_to_clowder(uuid, uuid[]) from public, anon;
revoke execute on function public.create_clowder(text, text, uuid[]) from public, anon;
revoke execute on function public.respond_clowder(uuid, boolean) from public, anon;
revoke execute on function public.leave_clowder(uuid) from public, anon;
revoke execute on function public.cancel_clowder_invite(uuid, uuid) from public, anon;
revoke execute on function public.rename_clowder(uuid, text, text) from public, anon;
grant execute on function public.my_clowders(date) to authenticated;
grant execute on function public.set_weekly_goal(int) to authenticated;
grant execute on function public.invite_to_clowder(uuid, uuid[]) to authenticated;
grant execute on function public.create_clowder(text, text, uuid[]) to authenticated;
grant execute on function public.respond_clowder(uuid, boolean) to authenticated;
grant execute on function public.leave_clowder(uuid) to authenticated;
grant execute on function public.cancel_clowder_invite(uuid, uuid) to authenticated;
grant execute on function public.rename_clowder(uuid, text, text) to authenticated;
