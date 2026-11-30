-- Tabby sitting 3: messaging, blocking, reporting.
-- Additive only (two friend functions get a "blocked?" check).

/* ---------- blocks ---------- */
create table if not exists public.blocks (
  blocker uuid not null references auth.users (id) on delete cascade,
  blocked uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table public.blocks enable row level security;
drop policy if exists "see own blocks" on public.blocks;
create policy "see own blocks" on public.blocks for select to authenticated using ((select auth.uid()) = blocker);

create or replace function public.is_blocked(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (select 1 from public.blocks x where (x.blocker = a and x.blocked = b) or (x.blocker = b and x.blocked = a));
$$;
revoke execute on function public.is_blocked(uuid, uuid) from public, anon, authenticated;

/* ---------- reports (review them in the Supabase table editor) ---------- */
create table if not exists public.reports (
  id uuid primary key default gen_random_uuid(),
  reporter uuid not null references auth.users (id) on delete cascade,
  reported uuid not null references auth.users (id) on delete cascade,
  reason text not null check (reason in ('spam', 'harassment', 'inappropriate', 'other')),
  note text not null default '' check (char_length(note) <= 500),
  recent_messages jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  resolved boolean not null default false
);
alter table public.reports enable row level security;
-- No policies: only Kevin (in the dashboard) can read reports.

/* ---------- messages ---------- */
create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  sender uuid not null references auth.users (id) on delete cascade,
  recipient uuid not null references auth.users (id) on delete cascade,
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now(),
  read_at timestamptz,
  check (sender <> recipient)
);
create index if not exists messages_pair_idx on public.messages (least(sender, recipient), greatest(sender, recipient), created_at desc);
create index if not exists messages_unread_idx on public.messages (recipient, sender) where read_at is null;
alter table public.messages enable row level security;
drop policy if exists "see own messages" on public.messages;
create policy "see own messages" on public.messages for select to authenticated
  using ((select auth.uid()) in (sender, recipient));
-- No insert/update/delete policies: only through the functions below.

create or replace function public.send_message(p_to uuid, p_body text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  b text := btrim(coalesce(p_body, ''));
  m public.messages;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if char_length(b) = 0 then return jsonb_build_object('status', 'empty'); end if;
  if char_length(b) > 1000 then return jsonb_build_object('status', 'too_long'); end if;
  if public.is_blocked(uid, p_to) then return jsonb_build_object('status', 'blocked'); end if;
  if not public.are_friends(uid, p_to) then return jsonb_build_object('status', 'not_friends'); end if;
  if (select count(*) from public.messages x where x.sender = uid and x.created_at > now() - interval '1 minute') >= 30 then
    return jsonb_build_object('status', 'too_fast');
  end if;
  insert into public.messages (sender, recipient, body) values (uid, p_to, b) returning * into m;
  return jsonb_build_object('status', 'sent', 'id', m.id, 'at', m.created_at);
end; $$;

/* Your chats: one row per friend, newest conversation first. */
create or replace function public.my_chats()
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
    select jsonb_agg(row_to_json(c)::jsonb order by c.last_at desc nulls last, lower(c.name))
    from (
      select fr.other as "user", public.public_name(fr.other) as name,
             lm.body as last_body, lm.created_at as last_at, (lm.sender = uid) as last_mine,
             (select count(*) from public.messages u where u.recipient = uid and u.sender = fr.other and u.read_at is null) as unread
      from (select case when f.requester = uid then f.addressee else f.requester end as other
            from public.friendships f where f.status = 'accepted' and uid in (f.requester, f.addressee)) fr
      left join lateral (
        select m.body, m.created_at, m.sender from public.messages m
        where least(m.sender, m.recipient) = least(uid, fr.other) and greatest(m.sender, m.recipient) = greatest(uid, fr.other)
        order by m.created_at desc limit 1
      ) lm on true
    ) c
  ), '[]'::jsonb);
end; $$;

/* One conversation: up to 60 messages (older pages with p_before) plus recent finished workouts for both of you. */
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
      where w.user_id in (uid, p_with) and w.ended_at is not null and w.ended_at > now() - interval '14 days'
    ), '[]'::jsonb) end
  );
end; $$;

create or replace function public.mark_read(p_with uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  update public.messages set read_at = now() where recipient = uid and sender = p_with and read_at is null;
end; $$;

/* Block: unfriends, stops messages, cheers and friend requests both ways. */
create or replace function public.block_user(p_user uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_user = uid then return; end if;
  insert into public.blocks (blocker, blocked) values (uid, p_user) on conflict do nothing;
  delete from public.friendships
    where least(requester, addressee) = least(uid, p_user) and greatest(requester, addressee) = greatest(uid, p_user);
end; $$;

create or replace function public.unblock_user(p_user uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.blocks where blocker = uid and blocked = p_user;
end; $$;

create or replace function public.report_user(p_user uuid, p_reason text, p_note text default '')
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_reason not in ('spam', 'harassment', 'inappropriate', 'other') then raise exception 'bad reason'; end if;
  if (select count(*) from public.reports r where r.reporter = uid and r.created_at > now() - interval '1 day') >= 10 then return; end if;
  insert into public.reports (reporter, reported, reason, note, recent_messages)
  values (uid, p_user, p_reason, left(coalesce(p_note, ''), 500), coalesce((
    select jsonb_agg(jsonb_build_object('from', case when m.sender = uid then 'reporter' else 'reported' end, 'body', m.body, 'at', m.created_at) order by m.created_at)
    from (select * from public.messages x
          where least(x.sender, x.recipient) = least(uid, p_user) and greatest(x.sender, x.recipient) = greatest(uid, p_user)
          order by x.created_at desc limit 30) m
  ), '[]'::jsonb));
end; $$;

create or replace function public.my_blocks()
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user', b.blocked, 'name', public.public_name(b.blocked)) order by b.created_at desc)
                   from public.blocks b where b.blocker = uid), '[]'::jsonb);
end; $$;

/* Blocked people can't send friend requests or use invite links. */
create or replace function public.add_friend_by_code(p_code text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  code text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  target uuid;
  f public.friendships;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if length(code) <> 6 then return jsonb_build_object('status', 'bad_code'); end if;
  select p.id into target from public.profiles p where p.friend_code = code;
  if target is null then return jsonb_build_object('status', 'not_found'); end if;
  if target = uid then return jsonb_build_object('status', 'self'); end if;
  if public.is_blocked(uid, target) then return jsonb_build_object('status', 'not_found'); end if;
  select * into f from public.friendships x
    where least(x.requester, x.addressee) = least(uid, target) and greatest(x.requester, x.addressee) = greatest(uid, target);
  if found then
    if f.status = 'accepted' then return jsonb_build_object('status', 'already', 'name', public.public_name(target)); end if;
    if f.requester = uid then return jsonb_build_object('status', 'pending', 'name', public.public_name(target)); end if;
    update public.friendships set status = 'accepted', accepted_at = now() where id = f.id;
    return jsonb_build_object('status', 'accepted', 'name', public.public_name(target));
  end if;
  if (select count(*) from public.friendships x where x.requester = uid and x.status = 'pending') >= 20 then
    return jsonb_build_object('status', 'too_many');
  end if;
  insert into public.friendships (requester, addressee) values (uid, target);
  return jsonb_build_object('status', 'requested', 'name', public.public_name(target));
end; $$;

create or replace function public.accept_invite(p_token text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  i public.friend_invites;
  f public.friendships;
begin
  if uid is null then raise exception 'not signed in'; end if;
  select * into i from public.friend_invites x where x.token = p_token for update;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if i.inviter = uid then return jsonb_build_object('status', 'self'); end if;
  if public.is_blocked(uid, i.inviter) then return jsonb_build_object('status', 'not_found'); end if;
  if public.are_friends(uid, i.inviter) then return jsonb_build_object('status', 'already', 'name', public.public_name(i.inviter)); end if;
  if i.used_by is not null then return jsonb_build_object('status', 'used'); end if;
  if i.expires_at <= now() then return jsonb_build_object('status', 'expired'); end if;
  select * into f from public.friendships x
    where least(x.requester, x.addressee) = least(uid, i.inviter) and greatest(x.requester, x.addressee) = greatest(uid, i.inviter);
  if found then
    update public.friendships set status = 'accepted', accepted_at = now() where id = f.id;
  else
    insert into public.friendships (requester, addressee, status, accepted_at) values (i.inviter, uid, 'accepted', now());
  end if;
  update public.friend_invites set used_by = uid, used_at = now() where token = i.token;
  return jsonb_build_object('status', 'accepted', 'name', public.public_name(i.inviter));
end; $$;

revoke execute on function public.send_message(uuid, text) from public, anon;
revoke execute on function public.my_chats() from public, anon;
revoke execute on function public.chat_history(uuid, timestamptz) from public, anon;
revoke execute on function public.mark_read(uuid) from public, anon;
revoke execute on function public.block_user(uuid) from public, anon;
revoke execute on function public.unblock_user(uuid) from public, anon;
revoke execute on function public.report_user(uuid, text, text) from public, anon;
revoke execute on function public.my_blocks() from public, anon;
grant execute on function public.send_message(uuid, text) to authenticated;
grant execute on function public.my_chats() to authenticated;
grant execute on function public.chat_history(uuid, timestamptz) to authenticated;
grant execute on function public.mark_read(uuid) to authenticated;
grant execute on function public.block_user(uuid) to authenticated;
grant execute on function public.unblock_user(uuid) to authenticated;
grant execute on function public.report_user(uuid, text, text) to authenticated;
grant execute on function public.my_blocks() to authenticated;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
end $$;
