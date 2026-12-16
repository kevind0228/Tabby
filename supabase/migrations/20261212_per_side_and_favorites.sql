-- Each-side exercises: one arm / one leg at a time. Reps and volume count both sides.
alter table public.exercises add column if not exists per_side boolean not null default false;
update public.exercises set per_side = true
where name ~* '(single[- ]?(leg|arm)|one[- ]?(leg|arm|legged|armed)|unilateral|bulgarian|split squat|pistol|step[- ]?up|single dumbbell)'
  and name !~* '(alternat|against wall)';
-- Favorite exercises, synced across devices.
alter table public.profiles add column if not exists fav_exercises text[] not null default '{}';
