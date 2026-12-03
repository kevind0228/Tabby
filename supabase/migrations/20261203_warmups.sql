-- Warm-ups: a whole exercise can be marked as a warm-up (logged, but never counts
-- toward streak, score, volume or cardio). Plus a saved warm-up routine per user.

alter table public.exercise_entries add column if not exists is_warmup boolean not null default false;
alter table public.profiles add column if not exists warmup_routine jsonb not null default '[]'::jsonb;

create or replace function public.save_day(p_day date, p_entries jsonb, p_rest boolean, p_note text default null)
 returns void
 language plpgsql
 set search_path to ''
as $function$
declare
  uid uuid := auth.uid();
  e jsonb; s jsonb; new_id uuid; i int := 0; j int; k text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  delete from public.exercise_entries where user_id = uid and day = p_day;
  for e in select * from jsonb_array_elements(coalesce(p_entries, '[]'::jsonb)) loop
    k := coalesce(e->>'kind', 'weight');
    if k not in ('weight','bodyweight','time','cardio') then k := 'weight'; end if;
    insert into public.exercise_entries (user_id, day, position, name, kind, note, completed, import_id, is_warmup)
      values (uid, p_day, i, left(trim(e->>'name'), 80), k, left(coalesce(e->>'note', ''), 300),
              coalesce((e->>'fin')::boolean, false), nullif(left(coalesce(e->>'imp', ''), 40), ''),
              coalesce((e->>'warm')::boolean, false)) returning id into new_id;
    j := 0;
    for s in select * from jsonb_array_elements(coalesce(e->'sets', '[]'::jsonb)) loop
      insert into public.exercise_sets (entry_id, user_id, position, weight, reps, duration_s, distance, warmup, done, target)
        values (new_id, uid, j,
          nullif(s->>'w', '')::numeric,
          nullif(s->>'r', '')::int,
          nullif(s->>'t', '')::int,
          nullif(s->>'d', '')::numeric,
          coalesce((s->>'wu')::boolean, false),
          coalesce((s->>'done')::boolean, false),
          left(coalesce(s->>'g', ''), 20));
      j := j + 1;
    end loop;
    i := i + 1;
  end loop;
  if p_rest then
    insert into public.rest_days (user_id, day) values (uid, p_day) on conflict do nothing;
  else
    delete from public.rest_days where user_id = uid and day = p_day;
  end if;
  if p_note is not null then
    if char_length(trim(p_note)) = 0 then
      delete from public.day_notes where user_id = uid and day = p_day;
    else
      insert into public.day_notes (user_id, day, note) values (uid, p_day, left(p_note, 1000))
        on conflict (user_id, day) do update set note = excluded.note;
    end if;
  end if;
end; $function$;

create or replace function public.load_log()
 returns jsonb
 language sql
 stable
 set search_path to ''
as $function$
  select jsonb_build_object(
    'logs', coalesce((
      select jsonb_object_agg(d.day::text, d.items) from (
        select e.day, jsonb_agg(jsonb_build_object(
          'id', e.id, 'name', e.name, 'kind', e.kind, 'note', e.note, 'fin', e.completed, 'imp', e.import_id, 'warm', e.is_warmup,
          'list', coalesce((select jsonb_agg(jsonb_build_object(
                    'w', coalesce(s.weight::float8::text, ''),
                    'r', coalesce(s.reps::text, ''),
                    't', coalesce(s.duration_s::text, ''),
                    'd', coalesce(s.distance::float8::text, ''),
                    'wu', s.warmup, 'done', s.done, 'g', s.target) order by s.position)
                  from public.exercise_sets s where s.entry_id = e.id), '[]'::jsonb)
        ) order by e.position) as items
        from public.exercise_entries e where e.user_id = auth.uid() group by e.day
      ) d), '{}'::jsonb),
    'rest', coalesce((select jsonb_object_agg(r.day::text, true) from public.rest_days r where r.user_id = auth.uid()), '{}'::jsonb),
    'notes', coalesce((select jsonb_object_agg(n.day::text, n.note) from public.day_notes n where n.user_id = auth.uid()), '{}'::jsonb)
  );
$function$;

-- Warm-up exercises don't count for friends / Clowder stats or Clowder streak days either.
do $$
declare d text;
begin
  d := pg_get_functiondef('public.workout_days(uuid,date,date)'::regprocedure);
  d := replace(d, 'where e.user_id = p_user and e.day between p_from and p_to', 'where e.user_id = p_user and e.day between p_from and p_to and not e.is_warmup');
  execute d;

  d := pg_get_functiondef('public.chat_history(uuid,timestamptz)'::regprocedure);
  d := replace(d, 'and s.done and not s.warmup)', 'and s.done and not s.warmup and not e.is_warmup)');
  execute d;

  d := pg_get_functiondef('public.clowder_events(uuid,uuid,timestamptz,integer)'::regprocedure);
  d := replace(d, 'and s.done and not s.warmup)', 'and s.done and not s.warmup and not e.is_warmup)');
  execute d;

  d := pg_get_functiondef('public.friends_gym()'::regprocedure);
  d := replace(d, 'where e.user_id = fr.other and e.day = s.day), 0) as exercises', 'where e.user_id = fr.other and e.day = s.day and not e.is_warmup), 0) as exercises');
  d := replace(d, 'and x.done and not x.warmup)', 'and x.done and not x.warmup and not e.is_warmup)');
  execute d;
end $$;
