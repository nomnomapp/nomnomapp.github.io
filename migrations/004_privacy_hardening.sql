-- Nom Nom 004: privacy hardening. Safe to run more than once. Run after 002 and 003.
--
-- What this does (nothing here deletes or rewrites anyone's saved rows):
--   * One privacy floor for every public figure, enforced in the database. A client can no longer ask for a lower one
--     (find_deals used to accept p_min_users = 1 from the browser).
--       privacy_min_people()        3  different people behind any public aggregate, city or area
--       privacy_range_min_people()  5  people needed before a lowest / highest single report is shown
--   * Recency is returned as a coarse label ('today', 'this week', 'this month', 'earlier'), never a timestamp.
--   * Entries flagged "a coupon or offer was applied" (new column comparisons.coupon_applied) never reach public figures.
--   * Names are matched with norm_name(): case, repeated spaces, Unicode form and trailing punctuation are ignored.
--     Different menu items are still never merged.
--   * name_suggestions(): spellings already used in a city, for the autocomplete lists.
--   * Closes direct table access for the anon role and stops anon calling moderate_review().
-- Keep the numbers in sync with thresholds.js (tests/privacy.test.mjs checks that they match).

-- ---------------------------------------------------------------------------
-- Thresholds and small helpers
create or replace function public.privacy_min_people() returns integer language sql immutable parallel safe as $$ select 3 $$;
create or replace function public.privacy_range_min_people() returns integer language sql immutable parallel safe as $$ select 5 $$;

-- 'today' is the calendar day in India; the rest are rolling windows.
create or replace function public.recency_label(p_ts timestamptz) returns text language sql stable parallel safe as $$
  select case
    when p_ts is null then null
    when (p_ts at time zone 'Asia/Kolkata')::date = (now() at time zone 'Asia/Kolkata')::date then 'today'
    when p_ts > now() - interval '7 days' then 'this week'
    when p_ts > now() - interval '30 days' then 'this month'
    else 'earlier' end
$$;

-- Matching key for dish, menu item and restaurant names: Unicode-normalised (NFKC), whitespace collapsed,
-- lower-cased, trailing punctuation and spaces dropped. norm_text() is left in place for old rows and indexes.
create or replace function public.norm_name(t text) returns text language sql immutable parallel safe as $$
  select lower(btrim(regexp_replace(regexp_replace(normalize(coalesce(t, ''), NFKC), '\s+', ' ', 'g'), '[\s[:punct:]]+$', '')))
$$;

alter table public.comparisons add column if not exists coupon_applied boolean not null default false;

create index if not exists comparisons_deal_idx2 on public.comparisons (city, public.norm_name(dish), public.norm_name(variant), created_at desc) where not coupon_applied;
create index if not exists comparisons_deal_area_idx2 on public.comparisons (city, area_key, public.norm_name(dish), created_at desc) where not coupon_applied;
create index if not exists comparisons_restaurant_idx2 on public.comparisons (city, public.norm_name(restaurant));
drop index if exists public.comparisons_deal_idx;
drop index if exists public.comparisons_deal_area_idx;
drop index if exists public.comparisons_restaurant_idx;

-- ---------------------------------------------------------------------------
-- One row per (comparison, app) with a usable price. Internal only. Skips entries that used a coupon or offer.
create or replace function public.deal_observations(p_city text, p_area text, p_days integer)
returns table (cid uuid, user_id uuid, created_at timestamptz, dkey text, vkey text, qty integer,
               rkey text, restaurant text, dish text, variant text, akey text, app text, price numeric, member boolean)
language sql stable security definer set search_path = public as $$
  select c.id, c.user_id, c.created_at, norm_name(c.dish), norm_name(c.variant), coalesce(c.qty, 1)::int,
         norm_name(c.restaurant), btrim(c.restaurant), btrim(c.dish), nullif(btrim(coalesce(c.variant, '')), ''),
         lower(btrim(t.key)), btrim(t.key), x.price,
         case lower(btrim(t.key))
           when 'swiggy' then case when c.members is null then null else 'Swiggy One' = any(c.members) end
           when 'zomato' then case when c.members is null then null else 'Zomato Gold' = any(c.members) end
           else false end
  from comparisons c
  cross join lateral jsonb_each_text(case when jsonb_typeof(c.totals) = 'object' then c.totals else '{}'::jsonb end) t
  cross join lateral (select case when t.value ~ '^\s*\d{1,6}(\.\d{1,2})?\s*$' then t.value::numeric end as price) x
  where not c.coupon_applied
    and (p_city is null or c.city = p_city)
    and (p_area is null or c.area_key = p_area)
    and (p_days is null or c.created_at > now() - make_interval(days => p_days))
    and norm_name(c.restaurant) <> ''
    and norm_name(c.dish) <> ''
    and btrim(t.key) <> ''
    and x.price between 1 and 100000
$$;
revoke all on function public.deal_observations(text, text, integer) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Find a deal. Same arguments as before so the function is replaced in place.
-- Privacy: a (restaurant, app) figure needs at least privacy_min_people() different people, always.
-- The browser's p_min_users / p_strong_users can only raise that, never lower it.
-- Lowest and highest single report need privacy_range_min_people() people. Latest report is a coarse label.
create or replace function public.find_deals(
  p_city text, p_dish text, p_variant text default '', p_area text default null, p_qty integer default 1,
  p_days integer default 30, p_member_apps text[] default '{}',
  p_min_users integer default 3, p_strong_users integer default 5, p_strong_obs integer default 5, p_fresh_days integer default 7)
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as (
    select greatest(coalesce(p_min_users, 0), privacy_min_people()) as min_users,
           privacy_range_min_people() as range_users,
           greatest(coalesce(p_strong_users, 0), privacy_min_people()) as strong_users,
           greatest(coalesce(p_strong_obs, 1), 1) as strong_obs,
           greatest(coalesce(p_fresh_days, 1), 1) as fresh_days
  ), scope as (
    select * from deal_observations(p_city, p_area, case when p_days is null or p_days <= 0 then null else least(p_days, 3650) end)
  ), obs as (
    select * from scope o
    where o.dkey = norm_name(p_dish) and o.vkey = norm_name(p_variant) and o.qty = greatest(coalesce(p_qty, 1), 1)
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
           case when c.users >= cfg.strong_users and c.obs >= cfg.strong_obs and c.last > now() - make_interval(days => cfg.fresh_days) then 'strong'
                else 'limited' end as confidence
    from combo c cross join cfg
    where c.users >= cfg.min_users
  ), best as (
    select distinct on (rkey) rkey, akey, median, confidence, users, last
    from graded
    order by rkey, median, users desc, last desc
  ), rest as (
    select b.*, (select mode() within group (order by o.restaurant) from obs o where o.rkey = b.rkey) as name,
           (select count(distinct o.user_id) from obs o where o.rkey = b.rkey)::int as rusers,
           (select count(*) from obs o where o.rkey = b.rkey)::int as robs
    from best b
  )
  select jsonb_build_object(
    'observations', (select coalesce(sum(g.obs), 0)::int from graded g),
    'contributors', (select count(distinct o.user_id) from obs o join graded g on g.rkey = o.rkey and g.akey = o.akey),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object(
        'name', r.name, 'observations', r.robs, 'contributors', r.rusers,
        'best', (select jsonb_build_object('app', g.app, 'median', g.median,
                    'low', case when g.users >= (select range_users from cfg) then g.lo end,
                    'high', case when g.users >= (select range_users from cfg) then g.hi end,
                    'observations', g.obs, 'contributors', g.users, 'recency', recency_label(g.last), 'confidence', g.confidence)
                 from graded g where g.rkey = r.rkey and g.akey = r.akey),
        'apps', (select jsonb_agg(jsonb_build_object('app', g.app, 'median', g.median,
                    'low', case when g.users >= (select range_users from cfg) then g.lo end,
                    'high', case when g.users >= (select range_users from cfg) then g.hi end,
                    'observations', g.obs, 'contributors', g.users, 'recency', recency_label(g.last), 'confidence', g.confidence)
                    order by g.median, g.users desc)
                 from graded g where g.rkey = r.rkey))
      order by r.median, r.users desc, r.last desc, r.name)
      from rest r), '[]'::jsonb),
    -- Same dish under other menu items, so the searcher can choose; never merged into the results.
    -- Only menu items with enough different people are named.
    'other_variants', coalesce((select jsonb_agg(jsonb_build_object('variant', v.variant, 'qty', v.qty, 'observations', v.n) order by v.n desc)
      from (select coalesce(initcap(nullif(s.vkey, '')), '') as variant, s.qty, count(*)::int as n
            from scope s where s.dkey = norm_name(p_dish) and not (s.vkey = norm_name(p_variant) and s.qty = greatest(coalesce(p_qty, 1), 1))
            group by s.vkey, s.qty
            having count(distinct s.user_id) >= (select min_users from cfg)
            order by count(*) desc limit 6) v), '[]'::jsonb),
    'unknown_membership', (select case when count(distinct s.user_id) >= (select min_users from cfg) then count(*) else 0 end
                           from scope s where s.dkey = norm_name(p_dish) and s.vkey = norm_name(p_variant) and s.member is null),
    'thresholds', (select jsonb_build_object('min_users', min_users, 'range_users', range_users, 'strong_users', strong_users,
                    'strong_obs', strong_obs, 'fresh_days', fresh_days) from cfg)
  );
$$;
revoke all on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) from public;
grant execute on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Discover, by price. Non-member prices only. Every list needs privacy_min_people() different people, city or area.
create or replace function public.value_stats(p_city text default null, p_area text default null, p_days integer default 30, p_min_users integer default 3)
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as (select greatest(coalesce(p_min_users, 0), privacy_min_people()) as n),
  obs as (
    select * from deal_observations(p_city, p_area, case when p_days is null or p_days <= 0 then null else least(p_days, 3650) end)
    where member is false
  ), pu as (
    select dkey, vkey, qty, rkey, akey, user_id, percentile_cont(0.5) within group (order by price) as up, count(*) as n, max(created_at) as last
    from obs group by dkey, vkey, qty, rkey, akey, user_id
  ), combo as (
    select dkey, vkey, qty, rkey, akey, percentile_cont(0.5) within group (order by up) as med, count(*)::int as users, sum(n)::int as obs, max(last) as last
    from pu group by dkey, vkey, qty, rkey, akey
    having count(*) >= (select n from cfg)
  ), rbest as (
    select distinct on (dkey, vkey, qty, rkey) * from combo order by dkey, vkey, qty, rkey, med, users desc
  ), dish as (
    select dkey, vkey, qty, percentile_cont(0.5) within group (order by med) as dmed, count(*)::int as nrest,
           (select count(distinct o.user_id) from obs o where o.dkey = r.dkey and o.vkey = r.vkey and o.qty = r.qty)::int as users
    from rbest r group by dkey, vkey, qty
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
    having count(distinct o.user_id) >= (select n from cfg)
  ), rvalue as (
    select r.rkey, avg(r.med / nullif(d.dmed, 0)) as ratio, count(*)::int as dishes, sum(r.users)::int as users
    from rbest r join dish d using (dkey, vkey, qty) where d.nrest >= 2 group by r.rkey
  ), rconsistent as (
    select o.rkey, count(*)::int as obs, count(distinct o.user_id)::int as users,
           avg(case when o.price <= d.dmed then 1.0 else 0 end) as share
    from obs o join dish d using (dkey, vkey, qty) where d.nrest >= 2 group by o.rkey
  ), seen as (select count(distinct user_id) as people from obs)
  select jsonb_build_object(
    'cheapest_for_popular', coalesce((select jsonb_agg(x order by (x->>'contributors')::int desc, (x->>'restaurants')::int desc) from (
        select jsonb_build_object('dish', dn.dname, 'variant', dn.vname, 'qty', d.qty, 'contributors', d.users, 'restaurants', d.nrest,
               'restaurant', nm.rname, 'app', ap.aname, 'median', round(b.med::numeric, 2), 'restaurant_contributors', b.users, 'recency', recency_label(b.last)) as x
        from dish d
        join lateral (select * from rbest r where r.dkey = d.dkey and r.vkey = d.vkey and r.qty = d.qty
                      order by r.med, r.users desc limit 1) b on true
        join names nm on nm.rkey = b.rkey join apps ap on ap.akey = b.akey join dnames dn on dn.dkey = d.dkey and dn.vkey = d.vkey and dn.qty = d.qty
        order by d.users desc, d.nrest desc limit 6) s), '[]'::jsonb),
    'best_value', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'below_typical_pct', round(((1 - v.ratio) * 100)::numeric, 1),
               'dishes', v.dishes, 'contributors', v.users) order by v.ratio)
        from (select * from rvalue where ratio < 1 order by ratio limit 6) v join names nm using (rkey)), '[]'::jsonb),
    'consistent', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'at_or_below_typical_pct', round((c.share * 100)::numeric, 0),
               'observations', c.obs, 'contributors', c.users) order by c.share desc, c.obs desc)
        from (select * from rconsistent where obs >= 3 and users >= (select n from cfg) and share >= 0.75 order by share desc, obs desc limit 6) c join names nm using (rkey)), '[]'::jsonb),
    'aggregators', coalesce((select jsonb_agg(jsonb_build_object('app', ap.aname, 'comparisons', a.seen, 'cheapest', a.wins,
               'cheapest_pct', round((a.wins::numeric / a.seen * 100), 0), 'median_premium_pct', a.premium) order by a.wins::numeric / a.seen desc, a.seen desc)
        from appstats a join apps ap using (akey)), '[]'::jsonb),
    'observations', (select case when (select people from seen) >= (select n from cfg) then (select count(*) from obs) end),
    'comparisons',  (select case when (select people from seen) >= (select n from cfg) then (select count(*) from cmp) end)
  );
$$;
revoke all on function public.value_stats(text, text, integer, integer) from public;
grant execute on function public.value_stats(text, text, integer, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Discover: what people are eating. p_days <= 0 means all time. Entries that used a coupon or offer are left out.
-- Every list needs privacy_min_people() different people; ratings need that many different raters.
create or replace function public.popular_stats(p_city text default null, p_days integer default 30, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as (select privacy_min_people() as n),
  base as (
    select * from comparisons
    where not coupon_applied
      and (p_days is null or p_days <= 0 or created_at > now() - make_interval(days => least(p_days, 3650)))
      and (p_city is null or city = p_city)
      and (p_area is null or area_key = p_area)
  ), o as (
    select norm_name(dish) as dkey, norm_name(variant) as vkey, norm_name(restaurant) as rkey,
           ordered_from, rating, price, user_id
    from base where ordered_from is not null
  ), op as (select count(distinct user_id) as people from o), bp as (select count(distinct user_id) as people from base)
  select jsonb_build_object(
    'total',  (select case when (select people from op) >= (select n from cfg) then (select count(*) from o) end),
    'people', (select case when (select people from op) >= (select n from cfg) then (select people from op) end),
    'dishes', coalesce((select jsonb_agg(t) from (
        select initcap(dkey) || case when vkey <> '' then ' — ' || initcap(vkey) else '' end as name,
               count(*) as orders, count(distinct user_id) as people,
               case when count(distinct user_id) filter (where rating is not null) >= (select n from cfg) then round(avg(rating)::numeric, 1) end as rating,
               case when count(distinct user_id) filter (where rating is not null) >= (select n from cfg) then count(rating) end as ratings,
               round(percentile_cont(0.5) within group (order by price))::int as typical_price
        from o where dkey <> '' group by dkey, vkey
        having count(distinct user_id) >= (select n from cfg)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(t) from (
        select initcap(rkey) as name, count(*) as orders, count(distinct user_id) as people,
               case when count(distinct user_id) filter (where rating is not null) >= (select n from cfg) then round(avg(rating)::numeric, 1) end as rating,
               case when count(distinct user_id) filter (where rating is not null) >= (select n from cfg) then count(rating) end as ratings
        from o where rkey <> '' group by rkey
        having count(distinct user_id) >= (select n from cfg)
        order by count(*) desc, avg(rating) desc nulls last limit 10) t), '[]'::jsonb),
    'apps', coalesce((select jsonb_agg(t) from (
        select ordered_from as name, count(*) as orders from o group by ordered_from
        having count(distinct user_id) >= (select n from cfg) order by count(*) desc) t), '[]'::jsonb),
    'winners', coalesce((select jsonb_agg(t) from (
        select winner as name, count(*) as wins from base group by winner
        having count(distinct user_id) >= (select n from cfg) order by count(*) desc limit 6) t), '[]'::jsonb),
    'comparisons', (select case when (select people from bp) >= (select n from cfg) then (select count(*) from base) end)
  );
$$;
revoke all on function public.popular_stats(text, integer, text) from public;
grant execute on function public.popular_stats(text, integer, text) to anon, authenticated;

-- Public reviews: only approved text, never who wrote it, and a coarse recency instead of a timestamp.
create or replace function public.recent_reviews(p_city text default null, p_area text default null, p_limit integer default 10)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(t), '[]'::jsonb) from (
    select id, initcap(norm_name(dish)) as dish, variant, restaurant, ordered_from as app, rating, review, recency_label(reviewed_at) as recency
    from comparisons
    where review_status = 'ok' and review is not null
      and (p_city is null or city = p_city) and (p_area is null or area_key = p_area)
    order by reviewed_at desc limit least(greatest(p_limit, 1), 30)) t;
$$;
revoke all on function public.recent_reviews(text, text, integer) from public;
grant execute on function public.recent_reviews(text, text, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Autocomplete: spellings already used in a city, most used first. Names only: no prices, dates or people.
-- p_kind is 'dish', 'variant' (menu item, for the given dish) or 'restaurant'. Text that trips the review
-- filter (abuse, phone numbers, e-mail addresses, links) is never suggested.
create or replace function public.name_suggestions(p_city text, p_kind text, p_dish text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with src as (
    select case p_kind when 'dish' then c.dish when 'variant' then c.variant when 'restaurant' then c.restaurant end as raw
    from comparisons c
    where p_city is not null and c.city = p_city and p_kind in ('dish', 'variant', 'restaurant')
      and (p_kind <> 'variant' or (p_dish is not null and norm_name(c.dish) = norm_name(p_dish)))
  ), named as (
    select norm_name(raw) as k, btrim(regexp_replace(raw, '\s+', ' ', 'g')) as shown
    from src where raw is not null and char_length(raw) <= 80 and norm_name(raw) <> ''
  ), top as (
    select k, mode() within group (order by shown) as shown, count(*) as n
    from named group by k order by count(*) desc, k limit 60
  )
  select coalesce(jsonb_agg(shown order by n desc, k), '[]'::jsonb)
  from (select * from top where moderate_review(shown) = 'ok' order by n desc, k limit 30) s;
$$;
revoke all on function public.name_suggestions(text, text, text) from public;
grant execute on function public.name_suggestions(text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Defence in depth. Row level security already limits each signed-in person to their own rows. This also removes
-- the anon role's direct table access (the site never reads tables while signed out) and closes the helper
-- functions that were callable through the API. Public figures come only from the functions above.
revoke all on public.comparisons, public.profiles from anon;
revoke all on public.review_reports, public.blocked_terms from anon, authenticated;
revoke execute on function public.moderate_review(text) from public, anon, authenticated;
