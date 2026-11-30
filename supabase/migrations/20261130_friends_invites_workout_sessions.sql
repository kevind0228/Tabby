-- Tabby sitting 1: friends, invites, workout sessions.
-- Additive only: the live site never reads any of this.

/* ---------- friend codes ---------- */
create or replace function public.gen_friend_code()
returns text
language plpgsql
volatile
set search_path to ''
as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; -- no 0/O, 1/I/L
  code text;
  i int;
begin
  loop
    code := '';
    for i in 1..6 loop
      code := code || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from public.profiles p where p.friend_code = code);
  end loop;
  return code;
end; $$;

alter table public.profiles add column if not exists friend_code text;
update public.profiles set friend_code = public.gen_friend_code() where friend_code is null;
alter table public.profiles alter column friend_code set default public.gen_friend_code();
alter table public.profiles alter column friend_code set not null;
create unique index if not exists profiles_friend_code_key on public.profiles (friend_code);

-- People can't pick their own code through a normal profile update; only reset_friend_code() changes it.
create or replace function public.keep_friend_code()
returns trigger
language plpgsql
set search_path to ''
as $$
begin
  if new.friend_code is distinct from old.friend_code
     and coalesce(current_setting('tabby.code_reset', true), '') <> 'on' then
    new.friend_code := old.friend_code;
  end if;
  return new;
end; $$;
drop trigger if exists profiles_keep_friend_code on public.profiles;
create trigger profiles_keep_friend_code before update on public.profiles
  for each row execute function public.keep_friend_code();

/* The name friends see: the cat's name, else the old display name. Never the email. */
create or replace function public.public_name(p_user uuid)
returns text
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(nullif(trim(p.cat_name), ''), nullif(trim(p.display_name), ''), 'A Tabby friend')
  from public.profiles p where p.id = p_user;
$$;
revoke execute on function public.public_name(uuid) from public, anon, authenticated;

/* ---------- friendships ---------- */
create table if not exists public.friendships (
  id uuid primary key default gen_random_uuid(),
  requester uuid not null references auth.users (id) on delete cascade,
  addressee uuid not null references auth.users (id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  check (requester <> addressee)
);
create unique index if not exists friendships_pair_key
  on public.friendships (least(requester, addressee), greatest(requester, addressee));
create index if not exists friendships_requester_idx on public.friendships (requester);
create index if not exists friendships_addressee_idx on public.friendships (addressee);
alter table public.friendships enable row level security;
drop policy if exists "see own friendships" on public.friendships;
create policy "see own friendships" on public.friendships for select to authenticated
  using ((select auth.uid()) in (requester, addressee));
-- No insert/update/delete policies: changes only happen through the functions below.

create or replace function public.are_friends(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (
    select 1 from public.friendships f
    where f.status = 'accepted'
      and least(f.requester, f.addressee) = least(a, b)
      and greatest(f.requester, f.addressee) = greatest(a, b)
  );
$$;
revoke execute on function public.are_friends(uuid, uuid) from public, anon;

/* ---------- invite links ---------- */
create table if not exists public.friend_invites (
  token text primary key,
  inviter uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '14 days',
  used_by uuid references auth.users (id) on delete set null,
  used_at timestamptz
);
create index if not exists friend_invites_inviter_idx on public.friend_invites (inviter);
alter table public.friend_invites enable row level security;
drop policy if exists "see own invites" on public.friend_invites;
create policy "see own invites" on public.friend_invites for select to authenticated
  using ((select auth.uid()) = inviter);

/* ---------- RPCs ---------- */

-- Everything the Friends screen needs, in one call.
create or replace function public.my_social()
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
    'code', (select p.friend_code from public.profiles p where p.id = uid),
    'friends', coalesce((
      select jsonb_agg(jsonb_build_object('user', o.other, 'name', public.public_name(o.other), 'since', o.accepted_at) order by lower(public.public_name(o.other)))
      from (select case when f.requester = uid then f.addressee else f.requester end as other, f.accepted_at
            from public.friendships f where f.status = 'accepted' and uid in (f.requester, f.addressee)) o
    ), '[]'::jsonb),
    'incoming', coalesce((
      select jsonb_agg(jsonb_build_object('id', f.id, 'user', f.requester, 'name', public.public_name(f.requester), 'at', f.created_at) order by f.created_at desc)
      from public.friendships f where f.status = 'pending' and f.addressee = uid
    ), '[]'::jsonb),
    'outgoing', coalesce((
      select jsonb_agg(jsonb_build_object('id', f.id, 'user', f.addressee, 'name', public.public_name(f.addressee), 'at', f.created_at) order by f.created_at desc)
      from public.friendships f where f.status = 'pending' and f.requester = uid
    ), '[]'::jsonb)
  );
end; $$;

-- Send a request by friend code. If they already asked you, you're friends right away.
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

-- Accept or decline a request sent to you.
create or replace function public.respond_friend(p_id uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if p_accept then
    update public.friendships set status = 'accepted', accepted_at = now()
      where id = p_id and addressee = uid and status = 'pending';
  else
    delete from public.friendships where id = p_id and addressee = uid and status = 'pending';
  end if;
end; $$;

-- Unfriend someone, or cancel a request you sent.
create or replace function public.remove_friend(p_user uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.friendships
    where least(requester, addressee) = least(uid, p_user) and greatest(requester, addressee) = greatest(uid, p_user);
end; $$;

-- New single-use invite link token (good for 14 days).
create or replace function public.create_invite()
returns text
language plpgsql
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  tok text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if (select count(*) from public.friend_invites i where i.inviter = uid and i.used_by is null and i.expires_at > now()) >= 30 then
    raise exception 'too many open invites';
  end if;
  tok := translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', '-_');
  insert into public.friend_invites (token, inviter) values (tok, uid);
  return tok;
end; $$;

-- Who sent this link? Works before signing in so the welcome screen can say who invited you.
create or replace function public.invite_info(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  i public.friend_invites;
begin
  select * into i from public.friend_invites x where x.token = p_token;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if uid is not null and i.inviter = uid then return jsonb_build_object('status', 'self'); end if;
  if uid is not null and public.are_friends(uid, i.inviter) then
    return jsonb_build_object('status', 'already', 'name', public.public_name(i.inviter));
  end if;
  if i.used_by is not null then return jsonb_build_object('status', 'used'); end if;
  if i.expires_at <= now() then return jsonb_build_object('status', 'expired'); end if;
  return jsonb_build_object('status', 'ok', 'name', public.public_name(i.inviter));
end; $$;

-- Use an invite link: the inviter already said yes by sending it, so you're friends right away.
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

-- Get a fresh friend code (the old one stops working).
create or replace function public.reset_friend_code()
returns text
language plpgsql
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); c text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  c := public.gen_friend_code();
  perform set_config('tabby.code_reset', 'on', true);
  update public.profiles set friend_code = c where id = uid;
  perform set_config('tabby.code_reset', 'off', true);
  return c;
end; $$;

revoke execute on function public.my_social() from public, anon;
revoke execute on function public.add_friend_by_code(text) from public, anon;
revoke execute on function public.respond_friend(uuid, boolean) from public, anon;
revoke execute on function public.remove_friend(uuid) from public, anon;
revoke execute on function public.create_invite() from public, anon;
revoke execute on function public.accept_invite(text) from public, anon;
revoke execute on function public.reset_friend_code() from public, anon;
grant execute on function public.my_social() to authenticated;
grant execute on function public.add_friend_by_code(text) to authenticated;
grant execute on function public.respond_friend(uuid, boolean) to authenticated;
grant execute on function public.remove_friend(uuid) to authenticated;
grant execute on function public.create_invite() to authenticated;
grant execute on function public.accept_invite(text) to authenticated;
grant execute on function public.reset_friend_code() to authenticated;
grant execute on function public.invite_info(text) to anon, authenticated;
revoke execute on function public.gen_friend_code() from public, anon, authenticated;

/* ---------- workout sessions (start / finish) ---------- */
create table if not exists public.workout_sessions (
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  day date not null,
  started_at timestamptz not null,
  ended_at timestamptz,
  last_active_at timestamptz,
  auto_ended boolean not null default false,
  updated_at timestamptz not null default now(),
  primary key (user_id, day),
  check (ended_at is null or ended_at >= started_at),
  check (ended_at is null or ended_at <= started_at + interval '24 hours'),
  check (started_at >= day::timestamp - interval '1 day' and started_at < day::timestamp + interval '2 days')
);
alter table public.workout_sessions enable row level security;
drop policy if exists "own sessions" on public.workout_sessions;
create policy "own sessions" on public.workout_sessions for all to authenticated
  using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);
drop trigger if exists workout_sessions_touch on public.workout_sessions;
create trigger workout_sessions_touch before update on public.workout_sessions
  for each row execute function public.touch_updated_at();

-- Only used inside the functions above; nobody calls it directly.
revoke execute on function public.are_friends(uuid, uuid) from public, anon, authenticated;
