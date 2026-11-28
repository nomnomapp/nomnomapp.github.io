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

-- ---------------------------------------------------------------------------
-- Areas, reviews and moderation (safe to run again)
alter table public.comparisons add column if not exists area_key      text check (char_length(area_key) <= 40);
alter table public.comparisons add column if not exists review        text check (char_length(review) <= 280);
alter table public.comparisons add column if not exists review_status text check (review_status in ('ok', 'hidden', 'reported'));
alter table public.comparisons add column if not exists reviewed_at   timestamptz;
create index if not exists comparisons_city_area on public.comparisons (city, area_key, created_at desc);

-- Words that hide a review. No policies, so nobody can read or change this list through the API.
-- Add more from the SQL Editor:  insert into public.blocked_terms values ('word');
create table if not exists public.blocked_terms (term text primary key);
alter table public.blocked_terms enable row level security;
insert into public.blocked_terms (term) values
  -- English abuse and threats
  ('fuck'),('fucking'),('fucker'),('motherfucker'),('shit'),('bullshit'),('bitch'),('bastard'),('asshole'),('dick'),('dickhead'),
  ('cunt'),('slut'),('whore'),('retard'),('retarded'),('idiot'),('moron'),('fatso'),('dumbass'),
  ('kill yourself'),('kys'),('go die'),('rape'),('rapist'),('terrorist'),
  -- slurs
  ('nigger'),('nigga'),('faggot'),('fag'),('tranny'),('chink'),('kike'),('spic'),
  -- Hindi / Hinglish
  ('chutiya'),('chutiye'),('madarchod'),('maderchod'),('behenchod'),('bhenchod'),('bhosdi'),('bhosdike'),('bhosadike'),('gandu'),
  ('randi'),('harami'),('haramzada'),('kamina'),('kutta'),('kutti'),('saala'),('lauda'),('lund'),('chod'),('jhaat'),('tatti'),
  ('chamar'),('bhangi'),('katua'),('mulla'),('sanghi'),
  -- Bengali (romanised)
  ('khanki'),('khankir'),('bokachoda'),('chodna'),('shuorer bachcha'),('shuyorer baccha'),('banchod'),('kuttar bachcha')
on conflict do nothing;

-- Returns 'ok' or 'hidden'. Normalises disguises (f*ck, b1tch, fuuuck, f.u.c.k) before matching.
create or replace function public.moderate_review(body text)
returns text language plpgsql stable security definer set search_path = public as $$
declare norm text; squeezed text; squashed text; w text; pat text;
begin
  if body is null or btrim(body) = '' then return null; end if;
  -- personal details or tagging people
  if body ~ '\d{4}[\s-]?\d{3}[\s-]?\d{3}' or body ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
     or body ~* '(https?://|www\.|\.com\b|\.in\b)' or body ~ '(^|\s)@\w' then return 'hidden'; end if;
  -- masked words: "f*ck", "b#tch" match any blocked word they could stand for
  for w in select regexp_replace(x, '[^a-z*#]', '', 'g') from regexp_split_to_table(lower(body), '\s+') x where x ~ '[a-z][*#]+|[*#]+[a-z]' loop
    pat := '^' || regexp_replace(w, '[*#]+', '[a-z]{0,2}', 'g') || '$';
    if length(w) >= 3 and exists (select 1 from blocked_terms t where t.term ~ pat) then return 'hidden'; end if;
  end loop;
  norm := translate(lower(body), '@4310$5!7', 'aaeiossit');
  norm := regexp_replace(norm, '[^a-z\s]', '', 'g');
  squeezed := regexp_replace(norm, '(.)\1+', '\1', 'g');
  squashed := regexp_replace(squeezed, '\s+', '', 'g');
  if exists (
    select 1 from blocked_terms t, lateral (select regexp_replace(t.term, '(.)\1+', '\1', 'g') as k) x
    where squeezed ~ ('(^|[^a-z])' || x.k || '([^a-z]|$)')
       or (length(replace(x.k, ' ', '')) >= 7 and position(replace(x.k, ' ', '') in squashed) > 0)
  ) then return 'hidden'; end if;
  return 'ok';
end $$;

create or replace function public.comparisons_review_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.review is not null then new.review := left(btrim(regexp_replace(new.review, '\s+', ' ', 'g')), 280); end if;
  if new.review is null or new.review = '' then
    new.review := null; new.review_status := null;
  elsif tg_op = 'UPDATE' and old.review_status = 'reported' and new.review is not distinct from old.review then
    new.review_status := 'reported';          -- reports stay hidden unless the author rewrites it
  else
    new.review_status := moderate_review(new.review);
    if tg_op = 'INSERT' or new.review is distinct from old.review then
      new.reviewed_at := now();
      if (select count(*) from comparisons c where c.user_id = new.user_id and c.reviewed_at > now() - interval '1 day') >= 20 then
        raise exception 'You can post up to 20 reviews a day.';
      end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists comparisons_review_guard on public.comparisons;
create trigger comparisons_review_guard before insert or update on public.comparisons
  for each row execute function public.comparisons_review_guard();

-- Reports: two different people hide a review.
create table if not exists public.review_reports (
  comparison_id uuid not null references public.comparisons (id) on delete cascade,
  reporter      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (comparison_id, reporter)
);
alter table public.review_reports enable row level security;

create or replace function public.report_review(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in to report a review.'; end if;
  if exists (select 1 from comparisons where id = p_id and user_id = auth.uid()) then return 'own'; end if;
  insert into review_reports (comparison_id, reporter) values (p_id, auth.uid()) on conflict do nothing;
  if (select count(*) from review_reports where comparison_id = p_id) >= 2 then
    update comparisons set review_status = 'reported' where id = p_id;
    return 'hidden';
  end if;
  return 'reported';
end $$;
revoke all on function public.report_review(uuid) from public;
grant execute on function public.report_review(uuid) to authenticated;

-- Public stats v2: adds area scope, people counts, typical prices and which app wins comparisons.
-- Area lists only show items ordered by at least 2 different people.
drop function if exists public.popular_stats(text, integer);
create or replace function public.popular_stats(p_city text default null, p_days integer default 30, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with base as (
    select * from comparisons
    where created_at > now() - make_interval(days => least(greatest(p_days, 1), 365))
      and (p_city is null or city = p_city)
      and (p_area is null or area_key = p_area)
  ), o as (
    select lower(trim(dish)) as dkey, lower(trim(restaurant)) as rkey, ordered_from, rating, price, user_id
    from base where ordered_from is not null
  ), minp as (select case when p_area is null then 1 else 2 end as n)
  select jsonb_build_object(
    'total',  (select count(*) from o),
    'people', (select count(distinct user_id) from o),
    'dishes', coalesce((select jsonb_agg(t) from (
        select initcap(dkey) as name, count(*) as orders, count(distinct user_id) as people,
               round(avg(rating)::numeric, 1) as rating, count(rating) as ratings,
               round(percentile_cont(0.5) within group (order by price))::int as typical_price
        from o where coalesce(dkey, '') <> '' group by dkey
        having count(distinct user_id) >= (select n from minp)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(t) from (
        select initcap(rkey) as name, count(*) as orders, count(distinct user_id) as people,
               round(avg(rating)::numeric, 1) as rating, count(rating) as ratings
        from o where coalesce(rkey, '') <> '' group by rkey
        having count(distinct user_id) >= (select n from minp)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'apps', coalesce((select jsonb_agg(t) from (
        select ordered_from as name, count(*) as orders from o group by ordered_from order by count(*) desc) t), '[]'::jsonb),
    'winners', coalesce((select jsonb_agg(t) from (
        select winner as name, count(*) as wins from base group by winner order by count(*) desc limit 6) t), '[]'::jsonb),
    'comparisons', (select count(*) from base)
  );
$$;
revoke all on function public.popular_stats(text, integer, text) from public;
grant execute on function public.popular_stats(text, integer, text) to anon, authenticated;

-- Public reviews: only approved text, never who wrote it.
create or replace function public.recent_reviews(p_city text default null, p_area text default null, p_limit integer default 10)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(t), '[]'::jsonb) from (
    select id, initcap(lower(trim(dish))) as dish, restaurant, ordered_from as app, rating, review, reviewed_at as at
    from comparisons
    where review_status = 'ok' and review is not null
      and (p_city is null or city = p_city) and (p_area is null or area_key = p_area)
    order by reviewed_at desc limit least(greatest(p_limit, 1), 30)) t;
$$;
revoke all on function public.recent_reviews(text, text, integer) from public;
grant execute on function public.recent_reviews(text, text, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Menu items: one dish name covers several items on a menu (boneless, half plate, family pack...)
alter table public.comparisons add column if not exists variant text check (char_length(variant) <= 60);

create or replace function public.popular_stats(p_city text default null, p_days integer default 30, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with base as (
    select * from comparisons
    where created_at > now() - make_interval(days => least(greatest(p_days, 1), 365))
      and (p_city is null or city = p_city)
      and (p_area is null or area_key = p_area)
  ), o as (
    select lower(trim(dish)) as dkey, coalesce(lower(trim(variant)), '') as vkey, lower(trim(restaurant)) as rkey,
           ordered_from, rating, price, user_id
    from base where ordered_from is not null
  ), minp as (select case when p_area is null then 1 else 2 end as n)
  select jsonb_build_object(
    'total',  (select count(*) from o),
    'people', (select count(distinct user_id) from o),
    'dishes', coalesce((select jsonb_agg(t) from (
        select initcap(dkey) || case when vkey <> '' then ' — ' || initcap(vkey) else '' end as name,
               count(*) as orders, count(distinct user_id) as people,
               round(avg(rating)::numeric, 1) as rating, count(rating) as ratings,
               round(percentile_cont(0.5) within group (order by price))::int as typical_price
        from o where coalesce(dkey, '') <> '' group by dkey, vkey
        having count(distinct user_id) >= (select n from minp)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(t) from (
        select initcap(rkey) as name, count(*) as orders, count(distinct user_id) as people,
               round(avg(rating)::numeric, 1) as rating, count(rating) as ratings
        from o where coalesce(rkey, '') <> '' group by rkey
        having count(distinct user_id) >= (select n from minp)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'apps', coalesce((select jsonb_agg(t) from (
        select ordered_from as name, count(*) as orders from o group by ordered_from order by count(*) desc) t), '[]'::jsonb),
    'winners', coalesce((select jsonb_agg(t) from (
        select winner as name, count(*) as wins from base group by winner order by count(*) desc limit 6) t), '[]'::jsonb),
    'comparisons', (select count(*) from base)
  );
$$;

create or replace function public.recent_reviews(p_city text default null, p_area text default null, p_limit integer default 10)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(t), '[]'::jsonb) from (
    select id, initcap(lower(trim(dish))) as dish, variant, restaurant, ordered_from as app, rating, review, reviewed_at as at
    from comparisons
    where review_status = 'ok' and review is not null
      and (p_city is null or city = p_city) and (p_area is null or area_key = p_area)
    order by reviewed_at desc limit least(greatest(p_limit, 1), 30)) t;
$$;
