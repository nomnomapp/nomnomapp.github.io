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
-- ---------------------------------------------------------------------------
-- Find a Deal: community price recommendations (safe to run more than once)
--
-- Adds, without touching existing rows:
--   comparisons.members  text[]   memberships the contributor had when saving, e.g. {Swiggy One}.
--                                  NULL on older rows = unknown; those rows are left out of prices
--                                  for apps that have a membership programme (Swiggy, Zomato).
--   comparisons.qty      smallint portions in the order; NULL on older rows is read as 1.
--   norm_text()                    case- and whitespace-insensitive matching.
--   deal_observations()            one row per (comparison, app) with a valid price. Internal only.
--   find_deals()                   ranked restaurant + app recommendations for one dish. Public, aggregate only.
--   value_stats()                  price-based Discover sections. Public, aggregate only.
-- Individual rows and contributor ids never leave the database.

alter table public.comparisons add column if not exists members text[];
alter table public.comparisons add column if not exists qty smallint check (qty between 1 and 50);

create or replace function public.norm_text(t text)
returns text language sql immutable parallel safe as $$
  select lower(regexp_replace(btrim(coalesce(t, '')), '\s+', ' ', 'g'))
$$;

create index if not exists comparisons_deal_idx on public.comparisons (city, public.norm_text(dish), public.norm_text(variant), created_at desc);
create index if not exists comparisons_deal_area_idx on public.comparisons (city, area_key, public.norm_text(dish), created_at desc);
create index if not exists comparisons_restaurant_idx on public.comparisons (city, public.norm_text(restaurant));

-- One row per (comparison, aggregator) with a usable price, read from the totals JSONB.
-- Invalid, missing, zero or absurd prices are dropped. member: true / false, or NULL when unknown.
create or replace function public.deal_observations(p_city text, p_area text, p_days integer)
returns table (cid uuid, user_id uuid, created_at timestamptz, dkey text, vkey text, qty integer,
               rkey text, restaurant text, dish text, variant text, akey text, app text, price numeric, member boolean)
language sql stable security definer set search_path = public as $$
  select c.id, c.user_id, c.created_at, norm_text(c.dish), norm_text(c.variant), coalesce(c.qty, 1)::int,
         norm_text(c.restaurant), btrim(c.restaurant), btrim(c.dish), nullif(btrim(coalesce(c.variant, '')), ''),
         lower(btrim(t.key)), btrim(t.key), x.price,
         case lower(btrim(t.key))
           when 'swiggy' then case when c.members is null then null else 'Swiggy One' = any(c.members) end
           when 'zomato' then case when c.members is null then null else 'Zomato Gold' = any(c.members) end
           else false end
  from comparisons c
  cross join lateral jsonb_each_text(case when jsonb_typeof(c.totals) = 'object' then c.totals else '{}'::jsonb end) t
  cross join lateral (select case when t.value ~ '^\s*\d{1,6}(\.\d{1,2})?\s*$' then t.value::numeric end as price) x
  where (p_city is null or c.city = p_city)
    and (p_area is null or c.area_key = p_area)
    and (p_days is null or c.created_at > now() - make_interval(days => p_days))
    and norm_text(c.restaurant) <> ''
    and norm_text(c.dish) <> ''
    and btrim(t.key) <> ''
    and x.price between 1 and 100000
$$;
revoke all on function public.deal_observations(text, text, integer) from public, anon, authenticated;

-- Where should I order this dish, and through which app?
--   1. Comparable submissions: same city (and area if given), same dish, same menu item, same quantity, in the period.
--   2. One price per (restaurant, app) per contributor: the median of their own reports, so repeat submissions
--      from one person count once.
--   3. Per (restaurant, app): median across contributors (the ranking figure), lowest and highest single report,
--      number of reports, number of contributors, latest report, and a confidence grade.
--   4. Each restaurant's best app = lowest median among its sufficiently evidenced apps.
--   5. Restaurants ranked by that price; evidence and recency break ties.
-- Membership: p_member_apps lists the apps (lowercase) the searcher has a membership for. Those apps use only
-- reports made with that membership; every other app uses only reports made without one. Unknown is never mixed in.
create or replace function public.find_deals(
  p_city text, p_dish text, p_variant text default '', p_area text default null, p_qty integer default 1,
  p_days integer default 30, p_member_apps text[] default '{}',
  p_min_users integer default 2, p_strong_users integer default 3, p_strong_obs integer default 5, p_fresh_days integer default 7)
returns jsonb language sql stable security definer set search_path = public as $$
  with scope as (
    select * from deal_observations(p_city, p_area, case when p_days is null or p_days <= 0 then null else least(p_days, 3650) end)
  ), obs as (
    select * from scope o
    where o.dkey = norm_text(p_dish) and o.vkey = norm_text(p_variant) and o.qty = greatest(coalesce(p_qty, 1), 1)
      and ((o.akey = any(coalesce(p_member_apps, '{}')) and o.member is true)
        or (not (o.akey = any(coalesce(p_member_apps, '{}'))) and o.member is false))
  ), per_user as (
    select rkey, akey, user_id, percentile_cont(0.5) within group (order by price) as up,
           min(price) as lo, max(price) as hi, count(*) as n, max(created_at) as last
    from obs group by rkey, akey, user_id
  ), combo as (
    select p.rkey, p.akey,
           round((percentile_cont(0.5) within group (order by p.up))::numeric, 2) as median,
           min(p.lo) as lo, max(p.hi) as hi, sum(p.n)::int as obs, count(*)::int as users, max(p.last) as last
    from per_user p group by p.rkey, p.akey
  ), graded as (
    select c.*,
           (select mode() within group (order by o.app) from obs o where o.akey = c.akey) as app,
           case when c.users >= p_strong_users and c.obs >= p_strong_obs and c.last > now() - make_interval(days => p_fresh_days) then 'strong'
                when c.users >= p_min_users then 'limited' else 'insufficient' end as confidence
    from combo c
    where p_area is null or c.users >= 2          -- privacy: area-level prices need 2 different people
  ), best as (
    select distinct on (rkey) rkey, akey, median, confidence, users, last
    from graded
    order by rkey, (confidence = 'insufficient'), median, users desc, last desc
  ), rest as (
    select b.*, (select mode() within group (order by o.restaurant) from obs o where o.rkey = b.rkey) as name,
           (select count(distinct o.user_id) from obs o where o.rkey = b.rkey)::int as rusers,
           (select count(*) from obs o where o.rkey = b.rkey)::int as robs
    from best b
  )
  select jsonb_build_object(
    'observations', (select count(*) from obs),
    'contributors', (select count(distinct user_id) from obs),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object(
        'name', r.name, 'observations', r.robs, 'contributors', r.rusers,
        'best', (select jsonb_build_object('app', g.app, 'median', g.median, 'low', g.lo, 'high', g.hi, 'observations', g.obs,
                    'contributors', g.users, 'last', g.last, 'confidence', g.confidence)
                 from graded g where g.rkey = r.rkey and g.akey = r.akey),
        'apps', (select jsonb_agg(jsonb_build_object('app', g.app, 'median', g.median, 'low', g.lo, 'high', g.hi, 'observations', g.obs,
                    'contributors', g.users, 'last', g.last, 'confidence', g.confidence) order by g.median, g.users desc)
                 from graded g where g.rkey = r.rkey))
      order by (r.confidence = 'insufficient'), r.median, r.users desc, r.last desc, r.name)
      from rest r), '[]'::jsonb),
    -- Same dish under other menu items, so the searcher can choose; never merged into the results.
    'other_variants', coalesce((select jsonb_agg(jsonb_build_object('variant', v.variant, 'qty', v.qty, 'observations', v.n) order by v.n desc)
      from (select coalesce(initcap(nullif(s.vkey, '')), '') as variant, s.qty, count(*)::int as n
            from scope s where s.dkey = norm_text(p_dish) and not (s.vkey = norm_text(p_variant) and s.qty = greatest(coalesce(p_qty, 1), 1))
            group by s.vkey, s.qty order by count(*) desc limit 6) v), '[]'::jsonb),
    'unknown_membership', (select count(*) from scope s where s.dkey = norm_text(p_dish) and s.vkey = norm_text(p_variant) and s.member is null),
    'thresholds', jsonb_build_object('min_users', p_min_users, 'strong_users', p_strong_users, 'strong_obs', p_strong_obs, 'fresh_days', p_fresh_days)
  );
$$;
revoke all on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) from public;
grant execute on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) to anon, authenticated;

-- Discover, by price rather than popularity. Non-member prices only, so every figure is like for like.
create or replace function public.value_stats(p_city text default null, p_area text default null, p_days integer default 30, p_min_users integer default 2)
returns jsonb language sql stable security definer set search_path = public as $$
  with obs as (
    select * from deal_observations(p_city, p_area, case when p_days is null or p_days <= 0 then null else least(p_days, 3650) end)
    where member is false
  ), pu as (
    select dkey, vkey, qty, rkey, akey, user_id, percentile_cont(0.5) within group (order by price) as up, count(*) as n, max(created_at) as last
    from obs group by dkey, vkey, qty, rkey, akey, user_id
  ), combo as (
    select dkey, vkey, qty, rkey, akey, percentile_cont(0.5) within group (order by up) as med, count(*)::int as users, sum(n)::int as obs, max(last) as last
    from pu group by dkey, vkey, qty, rkey, akey
    having p_area is null or count(*) >= 2
  ), rbest as (
    select distinct on (dkey, vkey, qty, rkey) * from combo order by dkey, vkey, qty, rkey, med, users desc
  ), dish as (
    select dkey, vkey, qty, percentile_cont(0.5) within group (order by med) as dmed, count(*)::int as nrest,
           (select count(distinct o.user_id) from obs o where o.dkey = r.dkey and o.vkey = r.vkey and o.qty = r.qty)::int as users
    from rbest r group by dkey, vkey, qty
  ), dgood as (                                -- typical price per dish, from restaurants with enough evidence only
    select dkey, vkey, qty, percentile_cont(0.5) within group (order by med) as dmed, count(*)::int as nrest
    from rbest where users >= p_min_users group by dkey, vkey, qty
  ), names as (
    select rkey, mode() within group (order by restaurant) as rname from obs group by rkey
  ), apps as (
    select akey, mode() within group (order by app) as aname from obs group by akey
  ), dnames as (
    select dkey, vkey, qty, mode() within group (order by dish) as dname, mode() within group (order by variant) as vname from obs group by dkey, vkey, qty
  ), cmp as (                                  -- comparisons with at least two app prices
    select cid, min(price) as lo, count(*) as napps from obs group by cid having count(*) >= 2
  ), appstats as (
    select o.akey, count(*)::int as seen, count(*) filter (where o.price = c.lo)::int as wins,
           round((percentile_cont(0.5) within group (order by (o.price - c.lo) / c.lo * 100))::numeric, 1) as premium
    from obs o join cmp c on c.cid = o.cid group by o.akey
  ), rvalue as (
    select r.rkey, avg(r.med / nullif(d.dmed, 0)) as ratio, count(*)::int as dishes, sum(r.users)::int as users
    from rbest r join dgood d using (dkey, vkey, qty) where d.nrest >= 2 and r.users >= p_min_users group by r.rkey
  ), rconsistent as (
    select o.rkey, count(*)::int as obs, count(distinct o.user_id)::int as users,
           avg(case when o.price <= d.dmed then 1.0 else 0 end) as share
    from obs o join dgood d using (dkey, vkey, qty) where d.nrest >= 2 group by o.rkey
  )
  select jsonb_build_object(
    'cheapest_for_popular', coalesce((select jsonb_agg(x order by (x->>'contributors')::int desc, (x->>'restaurants')::int desc) from (
        select jsonb_build_object('dish', dn.dname, 'variant', dn.vname, 'qty', d.qty, 'contributors', d.users, 'restaurants', d.nrest,
               'restaurant', nm.rname, 'app', ap.aname, 'median', round(b.med::numeric, 2), 'restaurant_contributors', b.users, 'last', b.last) as x
        from dish d
        join lateral (select * from rbest r where r.dkey = d.dkey and r.vkey = d.vkey and r.qty = d.qty
                      order by (r.users < p_min_users), r.med, r.users desc limit 1) b on true
        join names nm on nm.rkey = b.rkey join apps ap on ap.akey = b.akey join dnames dn on dn.dkey = d.dkey and dn.vkey = d.vkey and dn.qty = d.qty
        order by d.users desc, d.nrest desc limit 6) s), '[]'::jsonb),
    'best_value', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'below_typical_pct', round(((1 - v.ratio) * 100)::numeric, 1),
               'dishes', v.dishes, 'contributors', v.users) order by v.ratio)
        from (select * from rvalue where ratio < 1 order by ratio limit 6) v join names nm using (rkey)), '[]'::jsonb),
    'consistent', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'at_or_below_typical_pct', round((c.share * 100)::numeric, 0),
               'observations', c.obs, 'contributors', c.users) order by c.share desc, c.obs desc)
        from (select * from rconsistent where obs >= 3 and users >= p_min_users and share >= 0.75 order by share desc, obs desc limit 6) c join names nm using (rkey)), '[]'::jsonb),
    'aggregators', coalesce((select jsonb_agg(jsonb_build_object('app', ap.aname, 'comparisons', a.seen, 'cheapest', a.wins,
               'cheapest_pct', round((a.wins::numeric / a.seen * 100), 0), 'median_premium_pct', a.premium) order by a.wins::numeric / a.seen desc, a.seen desc)
        from appstats a join apps ap using (akey)), '[]'::jsonb),
    'observations', (select count(*) from obs),
    'comparisons', (select count(*) from cmp)
  );
$$;
revoke all on function public.value_stats(text, text, integer, integer) from public;
grant execute on function public.value_stats(text, text, integer, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Nom Nom 003: monthly spending and no stored home address. Safe to run more than once.

-- "Log an order" can record an order placed on an earlier day. Keep the date honest:
-- never in the future, never more than a year back. Edits can't move it.
create or replace function public.guard_created_at()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if tg_op = 'UPDATE' then
    new.created_at := old.created_at;
  elsif new.created_at is null or new.created_at > now() then
    new.created_at := now();
  elsif new.created_at < now() - interval '1 year' then
    new.created_at := now() - interval '1 year';
  end if;
  return new;
end $$;

drop trigger if exists comparisons_created_at_guard on public.comparisons;
create trigger comparisons_created_at_guard
  before insert or update on public.comparisons
  for each row execute function public.guard_created_at();

-- Spending reads a person's own orders by month.
create index if not exists comparisons_user_orders on public.comparisons (user_id, created_at desc) where ordered_from is not null;

-- The site no longer stores a home city or PIN on profiles. Remove any saved earlier.
update public.profiles set home_city = null, other_city = null, area = null
where home_city is not null or other_city is not null or area is not null;
