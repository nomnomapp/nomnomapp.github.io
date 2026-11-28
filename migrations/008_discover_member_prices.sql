-- Nom Nom 008: member prices in Discover's price lists. Safe to run more than once. Run after 007.
--
-- value_stats() gains p_member_apps, the same rule Find a deal uses: for the apps you have a membership on
-- (e.g. {swiggy}), only prices from people who had that membership; for every other app, only non-member prices.
-- Left empty (the default) it returns exactly what it did before: non-member prices only.
-- The old 4-argument version is replaced (not overloaded), so callers that don't send the new argument keep working.

drop function if exists public.value_stats(text, text, integer, integer);

-- Discover, by price; every figure counts each person once.
create or replace function public.value_stats(p_city text default null, p_area text default null, p_days integer default 30, p_min_users integer default 3,
                                              p_member_apps text[] default '{}')
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as materialized (
    select privacy_min_people() as n,
           coalesce((select array_agg(lower(btrim(a))) from unnest((coalesce(p_member_apps, '{}'))[1:4]) a), '{}') as mem
  ),
  -- Apps the viewer has a membership for use only prices from people with that membership; every other app uses
  -- only non-member prices. Unknown membership is never mixed in. With no memberships this is non-member prices only.
  obs as (
    select o.* from deal_observations(p_city, p_area, p_days) o, cfg
    where (o.akey = any(cfg.mem) and o.member is true) or (not (o.akey = any(cfg.mem)) and o.member is false)
  ),
  pu as (
    select dkey, vkey, qty, rkey, akey, user_id, percentile_cont(0.5) within group (order by price) as up, max(created_at) as last
    from obs group by dkey, vkey, qty, rkey, akey, user_id
  ), combo as (
    select dkey, vkey, qty, rkey, akey, percentile_cont(0.5) within group (order by up) as med, count(*)::int as users, max(last) as last
    from pu group by dkey, vkey, qty, rkey, akey
    having count(*) >= (select n from cfg)
  ), rbest as (
    select distinct on (dkey, vkey, qty, rkey) * from combo order by dkey, vkey, qty, rkey, med, users desc
  ), dusers as (
    select dkey, vkey, qty, count(distinct user_id)::int as users from obs group by dkey, vkey, qty
  ), dish as (
    select r.dkey, r.vkey, r.qty, percentile_cont(0.5) within group (order by r.med) as dmed, count(*)::int as nrest, du.users
    from rbest r join dusers du using (dkey, vkey, qty) group by r.dkey, r.vkey, r.qty, du.users
  ), names as (
    select rkey, mode() within group (order by restaurant) as rname, count(distinct user_id)::int as people from obs group by rkey
  ), apps as (
    select akey, mode() within group (order by app) as aname from obs group by akey
  ), dnames as (
    select dkey, vkey, qty, mode() within group (order by dish) as dname, mode() within group (order by variant) as vname from obs group by dkey, vkey, qty
  ), cmp as (                                  -- comparisons with at least two app prices
    select cid, min(price) as lo from obs group by cid having count(*) >= 2
  ), ua as (                                   -- each person's record for each app
    select o.akey, o.user_id, count(*) as seen, count(*) filter (where o.price = c.lo) as wins,
           percentile_cont(0.5) within group (order by (o.price - c.lo) / c.lo * 100) as prem
    from obs o join cmp c on c.cid = o.cid group by o.akey, o.user_id
  ), appstats as (
    select akey, count(*)::int as people, sum(seen)::int as seen,
           round(avg(wins::numeric / seen) * 100)::int as pct,
           round((percentile_cont(0.5) within group (order by prem))::numeric, 1) as premium
    from ua group by akey having count(*) >= (select n from cfg)
  ), rvalue as (
    select r.rkey, avg(r.med / nullif(d.dmed, 0)) as ratio, count(*)::int as dishes
    from rbest r join dish d using (dkey, vkey, qty) where d.nrest >= 2 group by r.rkey
  ), rshare as (                               -- each person's share of reports at or below the typical price
    select o.rkey, o.user_id, avg(case when o.price <= d.dmed then 1.0 else 0 end) as share, count(*) as n
    from obs o join dish d using (dkey, vkey, qty) where d.nrest >= 2 group by o.rkey, o.user_id
  ), rconsistent as (
    select rkey, sum(n)::int as obs, count(*)::int as users, avg(share) as share from rshare group by rkey
  ), seen as (select count(distinct user_id) as people from obs)
  select jsonb_build_object(
    'cheapest_for_popular', coalesce((select jsonb_agg(x order by (x->>'contributors')::int desc, (x->>'restaurants')::int desc) from (
        select jsonb_build_object('dish', dn.dname, 'variant', dn.vname, 'qty', d.qty, 'contributors', d.users, 'restaurants', d.nrest,
               'restaurant', nm.rname, 'app', ap.aname, 'median', round_price(b.med::numeric), 'restaurant_contributors', b.users,
               'recency', recency_label(b.last)) as x
        from dish d
        join lateral (select * from rbest r where r.dkey = d.dkey and r.vkey = d.vkey and r.qty = d.qty
                      order by r.med, r.users desc limit 1) b on true
        join names nm on nm.rkey = b.rkey join apps ap on ap.akey = b.akey join dnames dn on dn.dkey = d.dkey and dn.vkey = d.vkey and dn.qty = d.qty
        order by d.users desc, d.nrest desc limit 6) s), '[]'::jsonb),
    'best_value', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'below_typical_pct', round(((1 - v.ratio) * 100)::numeric),
               'dishes', v.dishes, 'contributors', nm.people) order by v.ratio)
        from (select * from rvalue where ratio < 1 order by ratio limit 6) v join names nm using (rkey)), '[]'::jsonb),
    'consistent', coalesce((select jsonb_agg(jsonb_build_object('restaurant', nm.rname, 'at_or_below_typical_pct', round((c.share * 100)::numeric, -1),
               'observations', c.obs, 'contributors', c.users) order by c.share desc, c.users desc)
        from (select * from rconsistent where users >= (select n from cfg) and share >= 0.75 order by share desc, users desc limit 6) c join names nm using (rkey)), '[]'::jsonb),
    'aggregators', coalesce((select jsonb_agg(jsonb_build_object('app', ap.aname, 'people', a.people, 'comparisons', a.seen,
               'cheapest_pct', a.pct, 'median_premium_pct', a.premium) order by a.pct desc, a.people desc)
        from appstats a join apps ap using (akey)), '[]'::jsonb),
    'observations', (select case when (select people from seen) >= (select n from cfg) then (select count(*) from obs) end),
    'comparisons',  (select case when (select people from seen) >= (select n from cfg) then (select count(*) from cmp) end)
  );
$$;
revoke all on function public.value_stats(text, text, integer, integer, text[]) from public;
grant execute on function public.value_stats(text, text, integer, integer, text[]) to anon, authenticated;
