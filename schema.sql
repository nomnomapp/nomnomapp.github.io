-- Cheapest Plate: run this once in your Supabase project's SQL Editor.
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
