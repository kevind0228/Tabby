-- Your cat's look (fur, sweatband, backdrop), so it follows you across devices
-- and friends can see your cat in the Live Gym and Clowder lounge later.
alter table public.profiles add column if not exists cat_look jsonb;
