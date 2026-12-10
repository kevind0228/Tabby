-- Tabby: Clowder Party (core game), part 1.
-- Additive only: new tables, new columns with defaults, new functions. Nothing existing is changed.
--
-- How it works:
--   * Every Clowder gets one board per week. The week starts Sunday 6am and ends Sunday 5am
--     (in the Clowder's time zone). Results are worked out at 5am, before anyone wakes up.
--   * Every day you work out (same rule as the rest of Tabby: real sets, not warm-ups) gives you
--     one roll on every Clowder board you're in. The roll that hits your weekly goal is golden (3 dice).
--   * All game rules run here on the server (dice, moves, Fish Stand/Cart, cards, raccoons, gifts,
--     mini-game payouts), so nobody can fake them and two people acting at once never clash.
--   * At the deadline, fish still on the board go to your wallet, plus a bonus for 1st–3rd place.
--   * Every price and payout lives in party_cfg() so tuning is a one-line edit.

/* ---------- columns on existing tables ---------- */
alter table public.profiles add column if not exists fish_wallet int not null default 0;
alter table public.profiles add column if not exists fish_lifetime int not null default 0;
alter table public.profiles add column if not exists party_wins int not null default 0;
alter table public.clowders add column if not exists tz text not null default 'America/New_York';

/* ---------- tables (no direct access; everything goes through the functions below) ---------- */
create table if not exists public.party_games (
  id uuid primary key default gen_random_uuid(),
  clowder_id uuid not null references public.clowders (id) on delete cascade,
  week date not null,                       -- the Sunday the week starts on
  tz text not null default 'America/New_York',
  cart smallint not null default 22,        -- where the Fish Cart is parked
  status text not null default 'open' check (status in ('open', 'done')),
  winner uuid references auth.users (id) on delete set null,
  results jsonb,
  created_at timestamptz not null default now(),
  finished_at timestamptz,
  unique (clowder_id, week)
);
alter table public.party_games enable row level security;

create table if not exists public.party_players (
  game_id uuid not null references public.party_games (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  pos smallint not null default 0,
  fish int not null default 0,
  treats int not null default 10,
  rolls_used int not null default 0,
  cart_bought boolean not null default false,
  catnip int not null default 0,
  dbl boolean not null default false,
  turn jsonb,                                -- the turn in progress, if any
  updated_at timestamptz not null default now(),
  primary key (game_id, user_id)
);
alter table public.party_players enable row level security;

create table if not exists public.party_events (
  id bigserial primary key,
  game_id uuid not null references public.party_games (id) on delete cascade,
  at timestamptz not null default now(),
  actor uuid,
  kind text not null,
  body text not null,
  data jsonb
);
create index if not exists party_events_game_idx on public.party_events (game_id, id desc);
alter table public.party_events enable row level security;

create table if not exists public.party_tries (
  game_id uuid not null references public.party_games (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  round int not null,
  game text not null,
  tries int not null default 0,
  best int,
  paid int,
  primary key (game_id, user_id, round)
);
alter table public.party_tries enable row level security;

/* ---------- settings: every price and payout in one place ---------- */
create or replace function public.party_cfg()
returns jsonb
language sql
immutable
set search_path to ''
as $$
  select jsonb_build_object(
    'startTreats', 10, 'workoutTreats', 5, 'doublesBonus', 3,
    'fishPrice', 20, 'shortcutCost', 5, 'plus', 3, 'minus', 3, 'cartMinAhead', 8,
    'gameGold', 10, 'gameSilver', 6, 'gameBronze', 3, 'gameNone', 1, 'tries', 3,
    'smallCost', 10, 'smallMin', 20, 'smallMax', 30, 'smallBust', 15,
    'bigCost', 30, 'bigOdds', 50, 'catchUp', 8,
    'giftAmount', 5, 'giftBonus', 2,
    'place1', 5, 'place2', 2, 'place3', 1
  );
$$;

/* Season 1 map, "Gym track": 24 spaces clockwise from GO (0), then a 5-space treadmill shortcut
   (24–28) from the Fork (9) across to space 21. Stand = 13, Cart starts on 22. */
create or replace function public.party_space(p int)
returns text
language sql
immutable
set search_path to ''
as $$
  select (array['start','plus','minus','plus','cur','plus','plus','dbl','cur','fork','gift','rac','plus','stand',
                'minus','cur','plus','rac','plus','minus','cur','plus','park','rac','jog','jog','jog','jog','jog'])[p + 1];
$$;

create or replace function public.party_next(p int)
returns int
language sql
immutable
set search_path to ''
as $$ select case when p = 28 then 21 when p >= 24 then p + 1 else (p + 1) % 24 end; $$;

create or replace function public.party_rnd(a int, b int)
returns int
language sql
volatile
set search_path to ''
as $$ select a + floor(random() * (b - a + 1))::int; $$;

/* The weekly game lineup. Same for everyone, rotating each week. */
create or replace function public.party_game_for(p_week date, p_round int)
returns text
language sql
immutable
set search_path to ''
as $$
  select (array['fishtoss','dash','combo'])[1 + ((((p_week - date '2026-12-06') / 7) % 3 + 3) % 3 + greatest(p_round, 1) - 1) % 3];
$$;

/* Medal for a score. Thresholds match the games. */
create or replace function public.party_medal(p_game text, p_score int)
returns text
language sql
immutable
set search_path to ''
as $$
  select case
    when p_score is null then 'none'
    when p_score >= (case p_game when 'fishtoss' then 30 when 'dash' then 140 else 1500 end) then 'gold'
    when p_score >= (case p_game when 'fishtoss' then 20 when 'dash' then 95 else 750 end) then 'silver'
    when p_score >= (case p_game when 'fishtoss' then 10 when 'dash' then 55 else 250 end) then 'bronze'
    else 'none' end;
$$;

/* The week a Clowder is on right now. Before 6am on Sunday it's still last week. */
create or replace function public.party_week(p_tz text)
returns date
language sql
stable
set search_path to ''
as $$
  select case
    when extract(dow from (now() at time zone p_tz)) = 0 and (now() at time zone p_tz)::time < time '06:00'
      then (now() at time zone p_tz)::date - 7
    else (now() at time zone p_tz)::date - extract(dow from (now() at time zone p_tz))::int
  end;
$$;

create or replace function public.party_deadline(p_week date, p_tz text)
returns timestamptz
language sql
stable
set search_path to ''
as $$ select ((p_week + 7)::timestamp + interval '5 hours') at time zone p_tz; $$;

create or replace function public.party_log(p_game uuid, p_actor uuid, p_kind text, p_body text, p_data jsonb default null)
returns void
language sql
volatile
security definer
set search_path to ''
as $$ insert into public.party_events (game_id, actor, kind, body, data) values (p_game, p_actor, p_kind, p_body, p_data); $$;

/* ---------- the Sunday reset ---------- */
create or replace function public.party_finalize(p_game uuid)
returns void
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  cfg jsonb := public.party_cfg();
  g public.party_games;
  n int;
  i int := 0;
  r record;
  res jsonb := '[]'::jsonb;
  place int;
  bonus int;
  win uuid := null;
begin
  select * into g from public.party_games where id = p_game for update;
  if not found or g.status = 'done' then return; end if;
  select count(*) into n from public.party_players where game_id = p_game and rolls_used > 0;
  for r in
    select p.*, public.public_name(p.user_id) as name
    from public.party_players p where p.game_id = p_game
    order by (p.rolls_used > 0) desc, p.fish desc, p.treats desc, p.rolls_used desc
  loop
    place := null; bonus := 0;
    if r.rolls_used > 0 then
      i := i + 1; place := i;
      if i = 1 then bonus := (cfg->>'place1')::int; win := r.user_id;
      elsif i = 2 and n >= 4 then bonus := (cfg->>'place2')::int;
      elsif i = 3 and n >= 4 then bonus := (cfg->>'place3')::int;
      end if;
      if n < 2 then bonus := 0; end if;      -- no place bonus for playing alone
    end if;
    update public.profiles set
      fish_wallet = fish_wallet + r.fish + bonus,
      fish_lifetime = fish_lifetime + r.fish + bonus,
      party_wins = party_wins + (case when place = 1 and n >= 2 then 1 else 0 end)
    where id = r.user_id;
    res := res || jsonb_build_array(jsonb_build_object('user', r.user_id, 'name', r.name, 'fish', r.fish, 'treats', r.treats,
      'rolls', r.rolls_used, 'place', place, 'bonus', bonus, 'paid', r.fish + bonus));
  end loop;
  update public.party_games set status = 'done', results = res, finished_at = now(),
    winner = case when n >= 2 then win else null end
  where id = p_game;
  update public.party_players set turn = null where game_id = p_game;
  perform public.party_log(p_game, win, 'final',
    case when n >= 2 and win is not null then '👑 ' || public.public_name(win) || ' won the week!' else 'The week is over.' end, res);
end $$;

create or replace function public.party_finalize_due()
returns int
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare r record; k int := 0;
begin
  for r in select id from public.party_games where status = 'open' and now() >= public.party_deadline(week, tz) loop
    perform public.party_finalize(r.id); k := k + 1;
  end loop;
  return k;
end $$;

/* ---------- finding / making this week's game ---------- */
create or replace function public.party_current(p_clowder uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  tz text;
  w date;
  gid uuid;
begin
  select c.tz into tz from public.clowders c where c.id = p_clowder;
  if tz is null then return null; end if;
  w := public.party_week(tz);
  select id into gid from public.party_games where clowder_id = p_clowder and week = w;
  if gid is not null and now() >= public.party_deadline(w, tz) then
    perform public.party_finalize(gid);
  end if;
  if gid is null and now() < public.party_deadline(w, tz) then
    insert into public.party_games (clowder_id, week, tz) values (p_clowder, w, tz)
    on conflict (clowder_id, week) do nothing;
    select id into gid from public.party_games where clowder_id = p_clowder and week = w;
  end if;
  if gid is not null then
    insert into public.party_players (game_id, user_id, treats)
    select gid, m.user_id, (public.party_cfg()->>'startTreats')::int
    from public.clowder_members m
    where m.clowder_id = p_clowder and m.status = 'joined'
      and exists (select 1 from public.party_games g where g.id = gid and g.status = 'open')
    on conflict do nothing;
  end if;
  return gid;
end $$;

create or replace function public.party_workouts(p_user uuid, p_week date, p_tz text)
returns int
language sql
stable
security definer
set search_path to ''
as $$
  select count(*)::int from public.workout_days(p_user, p_week, least(p_week + 6, (now() at time zone p_tz)::date));
$$;

/* ---------- moving ---------- */
create or replace function public.party_move_cart(p_game uuid, p_from int)
returns void
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare base int := case when p_from >= 24 then 21 else p_from end; opts int[] := '{}'; o int; n int; m int := (public.party_cfg()->>'cartMinAhead')::int;
begin
  for o in m .. m + 8 loop
    n := (base + o) % 24;
    if n not in (0, 13, 9) then opts := opts || n; end if;
  end loop;
  update public.party_games set cart = opts[1 + floor(random() * array_length(opts, 1))::int] where id = p_game;
  perform public.party_log(p_game, null, 'cart', '🛒 The Fish Cart rolled to a new spot');
end $$;

/* Runs the turn forward until it needs a choice from the player, or reaches the mini-game. */
create or replace function public.party_advance(p_game uuid, p_user uuid)
returns void
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  cfg jsonb := public.party_cfg();
  g public.party_games;
  p public.party_players;
  t jsonb;
  steps int;
  sp text;
  nm text := public.public_name(p_user);
  guard int := 0;
  k text; amt int; other public.party_players; tot int; r float; tmp int;
begin
  select * into g from public.party_games where id = p_game;
  select * into p from public.party_players where game_id = p_game and user_id = p_user;
  t := p.turn;
  while t is not null and t->>'stage' = 'move' loop
    guard := guard + 1; exit when guard > 80;
    steps := (t->>'steps')::int;
    if steps > 0 then
      -- the Fork: hop on the treadmill shortcut?
      if p.pos = 9 and not coalesce((t->>'forkdone')::boolean, false) and p.treats >= (cfg->>'shortcutCost')::int then
        t := t || jsonb_build_object('stage', 'fork'); exit;
      end if;
      if p.pos = 9 and coalesce((t->>'shortcut')::boolean, false) then
        p.treats := p.treats - (cfg->>'shortcutCost')::int;
        p.pos := 24;
        perform public.party_log(p_game, p_user, 'move', nm || ' took the treadmill shortcut');
      else
        p.pos := public.party_next(p.pos);
      end if;
      t := (t - 'shortcut' - 'forkdone') || jsonb_build_object('steps', steps - 1, 'path', coalesce(t->'path', '[]'::jsonb) || to_jsonb(p.pos));
      -- passing the Fish Stand or the Fish Cart
      if p.pos = 13 and p.treats >= (cfg->>'fishPrice')::int then
        t := t || jsonb_build_object('stage', 'buy', 'src', 'stand'); exit;
      end if;
      select cart into tmp from public.party_games where id = p_game;
      if p.pos = tmp and not p.cart_bought and p.treats >= (cfg->>'fishPrice')::int then
        t := t || jsonb_build_object('stage', 'buy', 'src', 'cart'); exit;
      end if;
      continue;
    end if;

    if not coalesce((t->>'landed')::boolean, false) then
      t := t || jsonb_build_object('landed', true);
      sp := public.party_space(p.pos);
      if sp in ('plus', 'park') then
        p.treats := p.treats + (cfg->>'plus')::int;
        t := t || jsonb_build_object('note', '+' || (cfg->>'plus') || ' 🍪');
      elsif sp = 'minus' then
        p.treats := greatest(0, p.treats - (cfg->>'minus')::int);
        t := t || jsonb_build_object('note', '−' || (cfg->>'minus') || ' 🍪');
      elsif sp = 'dbl' then
        p.dbl := true;
        t := t || jsonb_build_object('note', 'Double Treats! Your mini-game pays ×2');
        perform public.party_log(p_game, p_user, 'space', nm || ' landed on Double Treats');
      elsif sp = 'cur' then
        r := random() * 13;  -- weights: drop 3, hairball 1, catnip 2, laser 2, nap 1, swap 1, snack 2, shuffle 1
        k := case when r < 3 then 'drop' when r < 4 then 'hairball' when r < 6 then 'catnip' when r < 8 then 'laser'
                  when r < 9 then 'nap' when r < 10 then 'swap' when r < 12 then 'snack' else 'shuffle' end;
        if k = 'drop' then amt := public.party_rnd(5, 10); p.treats := p.treats + amt; t := t || jsonb_build_object('card', 'Treat drop! +' || amt || ' 🍪');
        elsif k = 'hairball' then amt := least(5, p.treats); p.treats := p.treats - amt; t := t || jsonb_build_object('card', 'Hairball… −' || amt || ' 🍪');
        elsif k = 'catnip' then p.catnip := 3; t := t || jsonb_build_object('card', 'Catnip! Your next roll gets +3');
        elsif k = 'snack' then
          update public.party_players set treats = treats + 3 where game_id = p_game and user_id <> p_user;
          p.treats := p.treats + 3; t := t || jsonb_build_object('card', 'Crew snack! Everyone gets +3 🍪');
        elsif k = 'swap' then
          select * into other from public.party_players where game_id = p_game and user_id <> p_user order by random() limit 1;
          if found then
            update public.party_players set pos = p.pos where game_id = p_game and user_id = other.user_id;
            p.pos := other.pos;
            t := t || jsonb_build_object('card', 'Swap! You traded places with ' || public.public_name(other.user_id),
                                         'path', coalesce(t->'path', '[]'::jsonb) || to_jsonb(p.pos));
          else
            t := t || jsonb_build_object('card', 'Swap! …but nobody else is on the board yet');
          end if;
        elsif k = 'shuffle' then
          perform public.party_move_cart(p_game, (select cart from public.party_games where id = p_game));
          t := t || jsonb_build_object('card', 'Stand shuffle! The Fish Cart moved');
        elsif k = 'laser' then
          amt := public.party_rnd(1, 5);
          t := t || jsonb_build_object('card', 'Laser pointer! Chase it ' || amt || ' space' || case when amt > 1 then 's' else '' end || ' forward', 'steps', amt);
        elsif k = 'nap' then
          tmp := (select cart from public.party_games where id = p_game);
          if not p.cart_bought and ((tmp - (case when p.pos >= 24 then 21 else p.pos end) + 24) % 24) < ((13 - (case when p.pos >= 24 then 21 else p.pos end) + 24) % 24) then
            p.pos := tmp;
          else
            p.pos := 13;
          end if;
          t := t || jsonb_build_object('card', 'Nap spot! You curl up at the nearest fish stand', 'path', coalesce(t->'path', '[]'::jsonb) || to_jsonb(p.pos));
          if p.treats >= (cfg->>'fishPrice')::int and (p.pos = 13 or not p.cart_bought) then
            t := t || jsonb_build_object('stage', 'buy', 'src', case when p.pos = 13 then 'stand' else 'cart' end);
          end if;
        end if;
        perform public.party_log(p_game, p_user, 'card', nm || ' drew a Curiosity card: ' || (t->>'card'));
        if t->>'stage' <> 'move' then exit; end if;
        continue;
      elsif sp = 'rac' then
        if p.treats >= (cfg->>'smallCost')::int and exists (select 1 from public.party_players x where x.game_id = p_game and x.user_id <> p_user and (x.treats > 0 or x.fish > 0)) then
          t := t || jsonb_build_object('stage', 'rac'); exit;
        end if;
        t := t || jsonb_build_object('note', 'A raccoon offered a job, but you can’t afford one right now');
      elsif sp = 'gift' then
        if p.treats >= (cfg->>'giftAmount')::int and exists (select 1 from public.party_players x where x.game_id = p_game and x.user_id <> p_user) then
          t := t || jsonb_build_object('stage', 'gift'); exit;
        end if;
      end if;
      continue;
    end if;

    -- moved and landed: on to the mini-game
    t := t || jsonb_build_object('stage', 'game');
  end loop;
  update public.party_players set pos = p.pos, fish = p.fish, treats = p.treats, catnip = p.catnip, dbl = p.dbl,
    cart_bought = p.cart_bought, turn = t, updated_at = now()
  where game_id = p_game and user_id = p_user;
end $$;

/* ---------- reading ---------- */
create or replace function public.party_state(p_clowder uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  gid uuid;
  g public.party_games;
  me public.party_players;
  prev public.party_games;
  wk int;
  goal int;
  cur_try public.party_tries;
begin
  if uid is null or not public.is_clowder_member(p_clowder, uid) then raise exception 'not_member'; end if;
  perform public.party_finalize_due();
  gid := public.party_current(p_clowder);
  if gid is null then
    return jsonb_build_object('game', null, 'cfg', public.party_cfg());
  end if;
  select * into g from public.party_games where id = gid;
  select * into me from public.party_players where game_id = gid and user_id = uid;
  select * into prev from public.party_games where clowder_id = p_clowder and week = g.week - 7;
  wk := public.party_workouts(uid, g.week, g.tz);
  goal := public.goal_for(uid, g.week);
  if me.turn is not null and me.turn->>'stage' = 'game' then
    select * into cur_try from public.party_tries where game_id = gid and user_id = uid and round = (me.turn->>'round')::int;
  end if;
  return jsonb_build_object(
    'cfg', public.party_cfg(),
    'game', jsonb_build_object('id', g.id, 'week', g.week, 'status', g.status, 'cart', g.cart, 'results', g.results,
      'deadline', public.party_deadline(g.week, g.tz), 'tz', g.tz,
      'lineup', jsonb_build_array(public.party_game_for(g.week, 1), public.party_game_for(g.week, 2), public.party_game_for(g.week, 3)),
      'crown', prev.winner),
    'players', coalesce((select jsonb_agg(jsonb_build_object('user', p.user_id, 'name', public.public_name(p.user_id), 'pos', p.pos,
        'fish', p.fish, 'treats', p.treats, 'rolls', p.rolls_used, 'me', p.user_id = uid, 'playing', p.turn is not null)
        order by p.fish desc, p.treats desc) from public.party_players p where p.game_id = gid), '[]'::jsonb),
    'me', case when me.user_id is null then null else jsonb_build_object('pos', me.pos, 'fish', me.fish, 'treats', me.treats,
      'rolls_used', me.rolls_used, 'workouts', wk, 'goal', goal, 'ready', greatest(0, wk - me.rolls_used),
      'cart_bought', me.cart_bought, 'catnip', me.catnip, 'dbl', me.dbl, 'turn', me.turn,
      'tries', coalesce(cur_try.tries, 0), 'best', cur_try.best,
      'wallet', (select fish_wallet from public.profiles where id = uid)) end,
    'events', coalesce((select jsonb_agg(jsonb_build_object('id', e.id, 'at', e.at, 'kind', e.kind, 'body', e.body, 'mine', e.actor = uid) order by e.id desc)
        from (select * from public.party_events where game_id = gid order by id desc limit 40) e), '[]'::jsonb)
  );
end $$;

/* One line per Clowder for the Social page card. */
create or replace function public.party_summary()
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); c record; gid uuid; out jsonb := '[]'::jsonb; g public.party_games; me public.party_players; lead record; rk int; wk int;
begin
  if uid is null then return out; end if;
  perform public.party_finalize_due();
  for c in select m.clowder_id from public.clowder_members m where m.user_id = uid and m.status = 'joined' loop
    gid := public.party_current(c.clowder_id);
    if gid is null then continue; end if;
    select * into g from public.party_games where id = gid;
    select * into me from public.party_players where game_id = gid and user_id = uid;
    select p.user_id, p.fish, public.public_name(p.user_id) as name into lead
      from public.party_players p where p.game_id = gid order by p.fish desc, p.treats desc limit 1;
    select count(*) + 1 into rk from public.party_players p where p.game_id = gid and (p.fish > me.fish or (p.fish = me.fish and p.treats > me.treats));
    wk := public.party_workouts(uid, g.week, g.tz);
    out := out || jsonb_build_array(jsonb_build_object('clowder', c.clowder_id, 'status', g.status,
      'deadline', public.party_deadline(g.week, g.tz), 'ready', case when g.status = 'open' then greatest(0, wk - coalesce(me.rolls_used, 0)) else 0 end,
      'midturn', me.turn is not null, 'fish', coalesce(me.fish, 0), 'treats', coalesce(me.treats, 0), 'rank', rk,
      'players', (select count(*) from public.party_players p where p.game_id = gid),
      'leader', lead.name, 'leaderFish', coalesce(lead.fish, 0), 'leaderMe', lead.user_id = uid,
      'winner', case when g.status = 'done' then public.public_name(g.winner) end));
  end loop;
  return out;
end $$;

/* ---------- playing ---------- */
create or replace function public.party_lock(p_game uuid, p_need_turn boolean)
returns public.party_players
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); g public.party_games; p public.party_players;
begin
  select * into g from public.party_games where id = p_game for update;
  if not found or uid is null or not public.is_clowder_member(g.clowder_id, uid) then raise exception 'not_member'; end if;
  if g.status <> 'open' or now() >= public.party_deadline(g.week, g.tz) then raise exception 'week_over'; end if;
  select * into p from public.party_players where game_id = p_game and user_id = uid for update;
  if not found then raise exception 'not_member'; end if;
  if p_need_turn and p.turn is null then raise exception 'no_turn'; end if;
  return p;
end $$;

create or replace function public.party_roll(p_game uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  cfg jsonb := public.party_cfg();
  uid uuid := auth.uid();
  p public.party_players;
  g public.party_games;
  wk int; goal int; golden boolean; d int[] := '{}'; i int; tot int; isdbl boolean; nm text;
begin
  p := public.party_lock(p_game, false);
  if p.turn is not null then raise exception 'turn_in_progress'; end if;
  select * into g from public.party_games where id = p_game;
  wk := public.party_workouts(uid, g.week, g.tz);
  if wk - p.rolls_used <= 0 then raise exception 'no_rolls'; end if;
  goal := public.goal_for(uid, g.week);
  golden := p.rolls_used + 1 = goal;
  for i in 1 .. case when golden then 3 else 2 end loop d := d || public.party_rnd(1, 6); end loop;
  select sum(x)::int into tot from unnest(d) x;
  isdbl := (select count(distinct x) from unnest(d) x) < array_length(d, 1);
  nm := public.public_name(uid);
  update public.party_players set
    rolls_used = rolls_used + 1,
    treats = treats + (cfg->>'workoutTreats')::int + case when isdbl then (cfg->>'doublesBonus')::int else 0 end,
    catnip = 0,
    turn = jsonb_build_object('stage', 'move', 'dice', to_jsonb(d), 'golden', golden, 'doubles', isdbl, 'catnip', p.catnip,
      'steps', tot + p.catnip, 'path', '[]'::jsonb, 'from', p.pos, 'round', p.rolls_used + 1,
      'game', public.party_game_for(g.week, p.rolls_used + 1)),
    updated_at = now()
  where game_id = p_game and user_id = uid;
  perform public.party_log(p_game, uid, 'roll', nm || ' worked out 💪 and rolled ' || (tot + p.catnip)
    || case when golden then ' (golden roll)' else '' end || case when isdbl then ' · doubles!' else '' end);
  perform public.party_advance(p_game, uid);
  return (select turn from public.party_players where game_id = p_game and user_id = uid);
end $$;

/* Answer the question the turn is waiting on: fork, buy, rac or gift. */
create or replace function public.party_choose(p_game uuid, p_choice jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  cfg jsonb := public.party_cfg();
  uid uuid := auth.uid();
  p public.party_players;
  v public.party_players;
  t jsonb;
  st text;
  nm text;
  job text; ok boolean; amt int; boost int; price int := (cfg->>'fishPrice')::int; cartpos int; vn text;
begin
  p := public.party_lock(p_game, true);
  t := p.turn; st := t->>'stage'; nm := public.public_name(uid);
  if st = 'fork' then
    t := t || jsonb_build_object('stage', 'move', 'forkdone', true, 'shortcut', coalesce((p_choice->>'shortcut')::boolean, false));
    update public.party_players set turn = t where game_id = p_game and user_id = uid;

  elsif st = 'buy' then
    if coalesce((p_choice->>'buy')::boolean, false) and p.treats >= price then
      update public.party_players set treats = treats - price, fish = fish + 1,
        cart_bought = cart_bought or t->>'src' = 'cart' where game_id = p_game and user_id = uid;
      perform public.party_log(p_game, uid, 'fish', nm || ' bought a fish at the ' || case when t->>'src' = 'cart' then 'Fish Cart 🛒' else 'Fish Stand 🐟' end);
      t := t || jsonb_build_object('bought', coalesce((t->>'bought')::int, 0) + 1);
      if t->>'src' = 'cart' then
        perform public.party_move_cart(p_game, p.pos);
        t := t || jsonb_build_object('cartMoved', true);
      end if;
    end if;
    t := (t - 'src') || jsonb_build_object('stage', 'move');
    update public.party_players set turn = t where game_id = p_game and user_id = uid;

  elsif st = 'rac' then
    job := p_choice->>'job';
    if job in ('s', 'b') then
      select * into v from public.party_players where game_id = p_game and user_id = (p_choice->>'target')::uuid and user_id <> uid for update;
      if not found then raise exception 'bad_target'; end if;
      if job = 's' and (p.treats < (cfg->>'smallCost')::int or v.treats <= 0) then raise exception 'cant_afford'; end if;
      if job = 'b' and (p.treats < (cfg->>'bigCost')::int or v.fish <= 0) then raise exception 'cant_afford'; end if;
      -- hidden catch-up: anyone behind the leader gets slightly better odds
      boost := case when p.fish < (select max(fish) from public.party_players where game_id = p_game) then (cfg->>'catchUp')::int else 0 end;
      vn := public.public_name(v.user_id);
      if job = 's' then
        ok := random() * 100 >= greatest(0, (cfg->>'smallBust')::int - boost);
        amt := case when ok then least(v.treats, public.party_rnd((cfg->>'smallMin')::int, (cfg->>'smallMax')::int)) else 0 end;
        update public.party_players set treats = treats - amt where game_id = p_game and user_id = v.user_id;
        update public.party_players set treats = treats - (cfg->>'smallCost')::int + amt where game_id = p_game and user_id = uid;
      else
        ok := random() * 100 < (cfg->>'bigOdds')::int + boost;
        amt := case when ok then 1 else 0 end;
        update public.party_players set fish = fish - amt where game_id = p_game and user_id = v.user_id;
        update public.party_players set treats = treats - (cfg->>'bigCost')::int, fish = fish + amt where game_id = p_game and user_id = uid;
      end if;
      perform public.party_log(p_game, uid, 'heist', '🦝 ' || nm || ' sent a raccoon after ' || vn || '’s ' || case when job = 's' then 'Treats' else 'fish' end
        || ' — ' || case when not ok then 'busted!' when job = 's' then 'stole ' || amt || ' 🍪' else 'stole a fish 🐟' end,
        jsonb_build_object('victim', v.user_id, 'job', job, 'ok', ok, 'amt', amt));
      t := t || jsonb_build_object('heist', jsonb_build_object('job', job, 'ok', ok, 'amt', amt, 'target', vn));
    end if;
    t := t || jsonb_build_object('stage', 'move');
    update public.party_players set turn = t where game_id = p_game and user_id = uid;

  elsif st = 'gift' then
    if p_choice ? 'to' and p_choice->>'to' is not null then
      select * into v from public.party_players where game_id = p_game and user_id = (p_choice->>'to')::uuid and user_id <> uid;
      if not found then raise exception 'bad_target'; end if;
      update public.party_players set treats = treats + (cfg->>'giftAmount')::int + (cfg->>'giftBonus')::int where game_id = p_game and user_id = v.user_id;
      update public.party_players set treats = treats - (cfg->>'giftAmount')::int + (cfg->>'giftBonus')::int where game_id = p_game and user_id = uid;
      perform public.party_log(p_game, uid, 'gift', '🎁 ' || nm || ' gifted ' || public.public_name(v.user_id) || ' ' || (cfg->>'giftAmount') || ' 🍪 (+' || (cfg->>'giftBonus') || ' each)');
      t := t || jsonb_build_object('gave', public.public_name(v.user_id));
    end if;
    t := t || jsonb_build_object('stage', 'move');
    update public.party_players set turn = t where game_id = p_game and user_id = uid;

  else
    raise exception 'nothing_to_choose';
  end if;

  perform public.party_advance(p_game, uid);
  return (select turn from public.party_players where game_id = p_game and user_id = uid);
end $$;

/* One try at this round's mini-game. Best of 3 counts. */
create or replace function public.party_game_try(p_game uuid, p_score int)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  p public.party_players;
  rd int; gm text; tr public.party_tries; s int; cap int;
begin
  p := public.party_lock(p_game, true);
  if p.turn->>'stage' <> 'game' then raise exception 'not_game_time'; end if;
  rd := (p.turn->>'round')::int; gm := p.turn->>'game';
  cap := case gm when 'fishtoss' then 300 when 'dash' then 600 else 12000 end;   -- throw out impossible scores
  s := greatest(0, least(coalesce(p_score, 0), cap));
  insert into public.party_tries (game_id, user_id, round, game) values (p_game, uid, rd, gm) on conflict do nothing;
  select * into tr from public.party_tries where game_id = p_game and user_id = uid and round = rd for update;
  if tr.tries >= (public.party_cfg()->>'tries')::int then raise exception 'no_tries_left'; end if;
  update public.party_tries set tries = tries + 1, best = greatest(coalesce(best, 0), s)
  where game_id = p_game and user_id = uid and round = rd
  returning * into tr;
  return jsonb_build_object('tries', tr.tries, 'best', tr.best, 'medal', public.party_medal(gm, tr.best));
end $$;

/* Finish the turn: pay Treats for the best medal (or let your cat play: bronze at best). */
create or replace function public.party_game_done(p_game uuid, p_cat boolean default false)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  cfg jsonb := public.party_cfg();
  uid uuid := auth.uid();
  p public.party_players;
  rd int; gm text; tr public.party_tries; medal text; pay int; bycat boolean; nm text; title text;
begin
  p := public.party_lock(p_game, true);
  if p.turn->>'stage' <> 'game' then raise exception 'not_game_time'; end if;
  rd := (p.turn->>'round')::int; gm := p.turn->>'game';
  select * into tr from public.party_tries where game_id = p_game and user_id = uid and round = rd;
  bycat := p_cat or tr.best is null;
  if bycat then
    medal := 'cat';
    pay := public.party_rnd(1, (cfg->>'gameBronze')::int);
  else
    medal := public.party_medal(gm, tr.best);
    pay := case medal when 'gold' then (cfg->>'gameGold')::int when 'silver' then (cfg->>'gameSilver')::int
                      when 'bronze' then (cfg->>'gameBronze')::int else (cfg->>'gameNone')::int end;
  end if;
  if p.dbl then pay := pay * 2; end if;
  insert into public.party_tries (game_id, user_id, round, game, paid) values (p_game, uid, rd, gm, pay)
  on conflict (game_id, user_id, round) do update set paid = excluded.paid;
  update public.party_players set treats = treats + pay, dbl = false, turn = null, updated_at = now()
  where game_id = p_game and user_id = uid;
  nm := public.public_name(uid);
  title := case gm when 'fishtoss' then 'Fish Toss' when 'dash' then 'Treadmill Dash' else 'Combo Coach' end;
  perform public.party_log(p_game, uid, 'game',
    case when bycat then nm || '’s cat played ' || title else nm || ' scored ' || tr.best || ' in ' || title
      || case when medal <> 'none' then ' (' || medal || ')' else '' end end || ': +' || pay || ' 🍪');
  return jsonb_build_object('medal', medal, 'pay', pay, 'best', tr.best);
end $$;

/* ---------- permissions ---------- */
revoke execute on function public.party_space(int) from public, anon;
revoke execute on function public.party_next(int) from public, anon;
revoke execute on function public.party_rnd(int, int) from public, anon, authenticated;
revoke execute on function public.party_log(uuid, uuid, text, text, jsonb) from public, anon, authenticated;
revoke execute on function public.party_finalize(uuid) from public, anon, authenticated;
revoke execute on function public.party_finalize_due() from public, anon, authenticated;
revoke execute on function public.party_current(uuid) from public, anon, authenticated;
revoke execute on function public.party_workouts(uuid, date, text) from public, anon, authenticated;
revoke execute on function public.party_move_cart(uuid, int) from public, anon, authenticated;
revoke execute on function public.party_advance(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.party_lock(uuid, boolean) from public, anon, authenticated;
revoke execute on function public.party_state(uuid) from public, anon;
revoke execute on function public.party_summary() from public, anon;
revoke execute on function public.party_roll(uuid) from public, anon;
revoke execute on function public.party_choose(uuid, jsonb) from public, anon;
revoke execute on function public.party_game_try(uuid, int) from public, anon;
revoke execute on function public.party_game_done(uuid, boolean) from public, anon;
grant execute on function public.party_state(uuid) to authenticated;
grant execute on function public.party_summary() to authenticated;
grant execute on function public.party_roll(uuid) to authenticated;
grant execute on function public.party_choose(uuid, jsonb) to authenticated;
grant execute on function public.party_game_try(uuid, int) to authenticated;
grant execute on function public.party_game_done(uuid, boolean) to authenticated;

/* ---------- the Sunday 5am job (every 15 minutes it closes any week that's over) ---------- */
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule('tabby-party-close') where exists (select 1 from cron.job where jobname = 'tabby-party-close');
  perform cron.schedule('tabby-party-close', '*/15 * * * *', 'select public.party_finalize_due()');
exception when others then
  raise notice 'pg_cron not available (%); weeks will still close the next time someone opens the game', sqlerrm;
end $$;
