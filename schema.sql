-- Nom Nom: run this in your Supabase project's SQL Editor.
-- Each signed-in person can read and change only their own profile and history.

create table if not exists public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  name        text check (char_length(name) <= 60),
  home_city   text check (char_length(home_city) <= 40),
  other_city  text check (char_length(other_city) <= 60),
  area        text check (char_length(area) <= 80),
  swiggy_one  boolean not null default false,
  zomato_gold boolean not null default false,
  updated_at  timestamptz not null default now()
);

create table if not exists public.comparisons (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users (id) on delete cascade,
  created_at  timestamptz not null default now(),
  city        text not null check (char_length(city) <= 60),
  dish        text check (char_length(dish) <= 80),
  restaurant  text check (char_length(restaurant) <= 80),
  winner      text not null check (char_length(winner) <= 40),
  total       integer not null,
  saved       integer not null default 0,
  totals      jsonb not null default '{}'::jsonb
);
create index if not exists comparisons_user_created on public.comparisons (user_id, created_at desc);

alter table public.profiles    enable row level security;
alter table public.comparisons enable row level security;

drop policy if exists "own profile read"   on public.profiles;
drop policy if exists "own profile insert" on public.profiles;
drop policy if exists "own profile update" on public.profiles;
create policy "own profile read"   on public.profiles for select using (auth.uid() = id);
create policy "own profile insert" on public.profiles for insert with check (auth.uid() = id);
create policy "own profile update" on public.profiles for update using (auth.uid() = id) with check (auth.uid() = id);

drop policy if exists "own history read"   on public.comparisons;
drop policy if exists "own history insert" on public.comparisons;
drop policy if exists "own history delete" on public.comparisons;
create policy "own history read"   on public.comparisons for select using (auth.uid() = user_id);
create policy "own history insert" on public.comparisons for insert with check (auth.uid() = user_id);
create policy "own history delete" on public.comparisons for delete using (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- Orders and ratings (safe to run again on an existing project)
alter table public.comparisons add column if not exists ordered_from text check (char_length(ordered_from) <= 40);
alter table public.comparisons add column if not exists price        integer;
alter table public.comparisons add column if not exists rating       smallint check (rating between 1 and 5);
alter table public.comparisons add column if not exists rated_at     timestamptz;
create index if not exists comparisons_ordered on public.comparisons (created_at desc) where ordered_from is not null;

drop policy if exists "own history update" on public.comparisons;
create policy "own history update" on public.comparisons for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Public, anonymous statistics: only counts and averages leave the database, never anyone's rows.
create or replace function public.popular_stats(p_city text default null, p_days integer default 30)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  with o as (
    select lower(trim(dish)) as dkey, lower(trim(restaurant)) as rkey, dish, restaurant, ordered_from, rating
    from comparisons
    where ordered_from is not null
      and created_at > now() - make_interval(days => least(greatest(p_days, 1), 365))
      and (p_city is null or city = p_city)
  )
  select jsonb_build_object(
    'total', (select count(*) from o),
    'dishes', coalesce((select jsonb_agg(t) from (
        select initcap(dkey) as name, count(*) as orders, round(avg(rating)::numeric, 1) as rating, count(rating) as ratings
        from o where coalesce(dkey, '') <> '' group by dkey
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(t) from (
        select initcap(rkey) as name, count(*) as orders, round(avg(rating)::numeric, 1) as rating, count(rating) as ratings
        from o where coalesce(rkey, '') <> '' group by rkey
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'apps', coalesce((select jsonb_agg(t) from (
        select ordered_from as name, count(*) as orders
        from o group by ordered_from order by count(*) desc) t), '[]'::jsonb)
  );
$$;
revoke all on function public.popular_stats(text, integer) from public;
grant execute on function public.popular_stats(text, integer) to anon, authenticated;
