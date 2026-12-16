-- Customizable Progress page: each person's card order, hidden cards, colors, sizes and time ranges.
-- One small JSON value on their own profile row. Existing profile RLS (own row only) already covers it.
alter table public.profiles add column if not exists progress_layout jsonb;
