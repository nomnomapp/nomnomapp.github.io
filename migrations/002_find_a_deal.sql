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
