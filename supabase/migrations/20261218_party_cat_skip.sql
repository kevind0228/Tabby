-- Tabby: Clowder Party mini-game skip (18 Dec 2026). Replaces party_game_done only.
--  * Skipping (your cat plays) now pays 1 up to the Silver payout (was 1 up to Bronze), so skipping isn't punished as hard.
--  * Playing still pays your best try's medal.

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
    pay := public.party_rnd(1, (cfg->>'gameSilver')::int);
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
