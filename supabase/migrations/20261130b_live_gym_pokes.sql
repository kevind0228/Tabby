-- Tabby sitting 2: Live Gym screen, pokes and cheers.
-- Additive only.

/* Friends can see each other's workout start/finish times (that's what the Live Gym screen shows).
   Workout contents stay private; set counts come only through friends_gym() below. */
drop policy if exists "friends see sessions" on public.workout_sessions;
create policy "friends see sessions" on public.workout_sessions for select to authenticated
  using (exists (
    select 1 from public.friendships f
    where f.status = 'accepted'
      and ((f.requester = (select auth.uid()) and f.addressee = workout_sessions.user_id)
        or (f.addressee = (select auth.uid()) and f.requester = workout_sessions.user_id))
  ));

/* Who's at the gym: every friend with their status today. */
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
        where w.user_id = fr.other and w.started_at > now() - interval '36 hours'
        order by w.started_at desc limit 1
      ) s on true
    ) x
  ), '[]'::jsonb);
end; $$;

/* ---------- pokes & cheers ---------- */
create table if not exists public.pokes (
  id uuid primary key default gen_random_uuid(),
  sender uuid not null references auth.users (id) on delete cascade,
  recipient uuid not null references auth.users (id) on delete cascade,
  kind text not null check (kind in ('poke', 'flex', 'fire', 'clap', 'paw', 'party')),
  created_at timestamptz not null default now(),
  seen_at timestamptz,
  check (sender <> recipient)
);
create index if not exists pokes_recipient_idx on public.pokes (recipient, created_at desc);
create index if not exists pokes_sender_idx on public.pokes (sender, created_at desc);
alter table public.pokes enable row level security;
drop policy if exists "see own pokes" on public.pokes;
create policy "see own pokes" on public.pokes for select to authenticated
  using ((select auth.uid()) in (sender, recipient));
-- No insert/update/delete policies: only through the functions below.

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
  if not public.are_friends(uid, p_to) then return jsonb_build_object('status', 'not_friends'); end if;
  -- Keep it fun, not spammy.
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

/* Cheers sent to you in the last 2 days, newest first. */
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
          and public.are_friends(uid, p.sender) order by p.created_at desc limit 30) p
  ), '[]'::jsonb);
end; $$;

create or replace function public.mark_pokes_seen()
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  update public.pokes set seen_at = now() where recipient = uid and seen_at is null;
end; $$;

revoke execute on function public.friends_gym() from public, anon;
revoke execute on function public.send_poke(uuid, text) from public, anon;
revoke execute on function public.my_pokes() from public, anon;
revoke execute on function public.mark_pokes_seen() from public, anon;
grant execute on function public.friends_gym() to authenticated;
grant execute on function public.send_poke(uuid, text) to authenticated;
grant execute on function public.my_pokes() to authenticated;
grant execute on function public.mark_pokes_seen() to authenticated;

/* Live updates: the app listens for friends' workouts starting/ending and for new cheers. */
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'workout_sessions') then
    alter publication supabase_realtime add table public.workout_sessions;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'pokes') then
    alter publication supabase_realtime add table public.pokes;
  end if;
end $$;
