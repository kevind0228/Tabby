-- Tabby: Clowder Party fixes (10 Dec 2026). Replaces party functions only; nothing else changes.
--  * Results stay hidden until 6am Sunday, so everyone gets the reveal at the same time (the week still closes at 5am).
--  * A mini-game try counts the moment you press Play (party_game_start). Closing the app mid-game no longer
--    gives a free do-over: an unfinished try counts as a score of 0.
--  * The moving Fish Cart uses a fish emoji.

alter table public.party_tries add column if not exists open boolean not null default false;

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
  perform public.party_log(p_game, null, 'cart', '🐟 The Fish Cart rolled to a new spot');
end $$;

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
      perform public.party_log(p_game, uid, 'fish', nm || ' bought a fish at the ' || case when t->>'src' = 'cart' then 'Fish Cart 🐟' else 'Fish Stand 🐟' end);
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
  hide boolean;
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
  hide := g.status = 'done' and now() < public.party_deadline(g.week, g.tz) + interval '1 hour';
  return jsonb_build_object(
    'cfg', public.party_cfg(),
    'game', jsonb_build_object('id', g.id, 'week', g.week, 'status', case when hide then 'closing' else g.status end, 'cart', g.cart,
      'results', case when hide then null else g.results end, 'reveal', public.party_deadline(g.week, g.tz) + interval '1 hour',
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
        from (select * from public.party_events where game_id = gid and not (hide and kind = 'final') order by id desc limit 40) e), '[]'::jsonb)
  );
end $$;

create or replace function public.party_summary()
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare uid uuid := auth.uid(); c record; gid uuid; out jsonb := '[]'::jsonb; g public.party_games; me public.party_players; lead record; rk int; wk int; hide boolean;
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
    hide := g.status = 'done' and now() < public.party_deadline(g.week, g.tz) + interval '1 hour';
    out := out || jsonb_build_array(jsonb_build_object('clowder', c.clowder_id, 'status', case when hide then 'closing' else g.status end,
      'deadline', public.party_deadline(g.week, g.tz), 'ready', case when g.status = 'open' then greatest(0, wk - coalesce(me.rolls_used, 0)) else 0 end,
      'midturn', me.turn is not null, 'fish', coalesce(me.fish, 0), 'treats', coalesce(me.treats, 0), 'rank', rk,
      'players', (select count(*) from public.party_players p where p.game_id = gid),
      'leader', lead.name, 'leaderFish', coalesce(lead.fish, 0), 'leaderMe', lead.user_id = uid,
      'winner', case when g.status = 'done' and not hide then public.public_name(g.winner) end));
  end loop;
  return out;
end $$;

/* Press Play: uses up one try right away. */
create or replace function public.party_game_start(p_game uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path to ''
as $$
declare
  uid uuid := auth.uid();
  p public.party_players;
  rd int; gm text; tr public.party_tries;
begin
  p := public.party_lock(p_game, true);
  if p.turn->>'stage' <> 'game' then raise exception 'not_game_time'; end if;
  rd := (p.turn->>'round')::int; gm := p.turn->>'game';
  insert into public.party_tries (game_id, user_id, round, game) values (p_game, uid, rd, gm) on conflict do nothing;
  select * into tr from public.party_tries where game_id = p_game and user_id = uid and round = rd for update;
  if tr.tries >= (public.party_cfg()->>'tries')::int then raise exception 'no_tries_left'; end if;
  update public.party_tries set tries = tries + 1, open = true,
    best = case when open then greatest(coalesce(best, 0), 0) else best end   -- an unfinished earlier try counts as 0
  where game_id = p_game and user_id = uid and round = rd
  returning * into tr;
  return jsonb_build_object('tries', tr.tries, 'best', tr.best);
end $$;

/* The game ended: record the score for the try that was started. */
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
  select * into tr from public.party_tries where game_id = p_game and user_id = uid and round = rd for update;
  if not found or not tr.open then raise exception 'no_open_try'; end if;
  update public.party_tries set open = false, best = greatest(coalesce(best, 0), s)
  where game_id = p_game and user_id = uid and round = rd
  returning * into tr;
  return jsonb_build_object('tries', tr.tries, 'best', tr.best, 'medal', public.party_medal(gm, tr.best));
end $$;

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
  -- a try that was started but never finished counts as a score of 0
  update public.party_tries set open = false, best = greatest(coalesce(best, 0), 0)
  where game_id = p_game and user_id = uid and round = rd and open;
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

revoke execute on function public.party_game_start(uuid) from public, anon;
grant execute on function public.party_game_start(uuid) to authenticated;
