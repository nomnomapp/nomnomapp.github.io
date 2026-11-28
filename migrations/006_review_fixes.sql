-- Nom Nom 006: fixes from the critical review. Safe to run more than once. Run after 005.
--
-- Moderation
--   * Authors could write review_restored_at / reviewed_at (and other system columns) through the API, which made
--     their review impossible to hide, pinned it to the top and dodged the 20-a-day limit. The API roles can now
--     only write the columns the site uses, and the review trigger owns the moderation columns.
--   * Clearing a hidden review and posting it again no longer lifts the hide.
--   * Reports: accounts younger than a day can't report, and one account can report at most 10 reviews a day.
--   * The phone/link filter now catches spaced and +91 numbers and short links (t.me, wa.me, bit.ly…). The old
--     '.com' / '.in' check never matched: Postgres reads \b as backspace, not a word boundary.
-- Privacy
--   * All thresholds are server constants (nomnom_settings() lists them; thresholds.js must match).
--   * Periods are fixed (24 hours, 7, 30, 90 days, all time) and windows move once an hour, so results can't be
--     differenced day by day. find_deals ignores the grading numbers the browser sends.
--   * Public prices are rounded to the nearest ₹5; an average rating needs 5 people and is rounded to the half star.
--   * Contributions from accounts less than a day old aren't counted yet.
--   * Reviews filtered by area need 3 different reviewers in that area.
-- Data quality
--   * Every public figure counts each person once (one account adding 300 rows no longer swings anything).
--   * "Log an order" totals (whole orders) no longer count as single-dish prices (new column source).
--   * "Cheapest most often" only counts comparisons with at least two apps.
--   * Names that fail the abuse / personal-details filter (dish, restaurant, app, winner) never reach public figures
--     (new column names_public, set by a trigger).
--   * Typical prices are per quantity and non-member only; best-value contributors are real people counts.
--   * New rows: prices must be ₹0–₹1,00,000, at most 12 apps per comparison, app names at most 40 characters,
--     at most 200 saves per account per day. (Checks are NOT VALID: existing rows are not re-checked or changed.)
-- Load
--   * Long arguments are cut to the column sizes, names are normalised once per call, and correlated subqueries are
--     replaced by joins.
-- Grants
--   * anon can no longer call report_review; signed-in users lose TRUNCATE/REFERENCES/TRIGGER on the tables.
--
-- Existing rows: nothing is deleted. names_public is computed once for existing rows (the trigger re-reads the same
-- values; review statuses are left exactly as they are).

-- ---------------------------------------------------------------------------
-- Constants. Keep in step with thresholds.js (tests/privacy.test.mjs compares nomnom_settings() with it).
create or replace function public.privacy_rating_min_people() returns integer language sql immutable parallel safe set search_path = '' as $$ select 5 $$;
create or replace function public.privacy_price_step() returns integer language sql immutable parallel safe set search_path = '' as $$ select 5 $$;
create or replace function public.review_reports_per_day() returns integer language sql immutable parallel safe set search_path = '' as $$ select 10 $$;
create or replace function public.account_min_age_hours() returns integer language sql immutable parallel safe set search_path = '' as $$ select 24 $$;
create or replace function public.deal_strong_people() returns integer language sql immutable parallel safe set search_path = '' as $$ select 5 $$;
create or replace function public.deal_strong_reports() returns integer language sql immutable parallel safe set search_path = '' as $$ select 5 $$;
create or replace function public.deal_fresh_days() returns integer language sql immutable parallel safe set search_path = '' as $$ select 7 $$;
create or replace function public.saves_per_day() returns integer language sql immutable parallel safe set search_path = '' as $$ select 200 $$;
create or replace function public.privacy_min_people() returns integer language sql immutable parallel safe set search_path = '' as $$ select 3 $$;
create or replace function public.privacy_range_min_people() returns integer language sql immutable parallel safe set search_path = '' as $$ select 5 $$;
create or replace function public.review_report_threshold() returns integer language sql immutable parallel safe set search_path = '' as $$ select 3 $$;

create or replace function public.nomnom_settings() returns jsonb language sql immutable set search_path = public as $$
  select jsonb_build_object(
    'minPeople', privacy_min_people(), 'rangePeople', privacy_range_min_people(), 'ratingPeople', privacy_rating_min_people(),
    'priceStep', privacy_price_step(), 'reportsToHide', review_report_threshold(), 'reportsPerDay', review_reports_per_day(),
    'accountAgeHours', account_min_age_hours(), 'strongPeople', deal_strong_people(), 'strongReports', deal_strong_reports(),
    'freshDays', deal_fresh_days(), 'savesPerDay', saves_per_day())
$$;

create or replace function public.round_price(x numeric) returns numeric language sql immutable parallel safe set search_path = public as $$
  select round(x / privacy_price_step()) * privacy_price_step()
$$;

-- Only these periods exist: 1, 7, 30, 90 days, or 0 = all time. Anything else snaps up to the next one.
create or replace function public.snap_days(p_days integer) returns integer language sql immutable parallel safe set search_path = '' as $$
  select case when p_days is null or p_days <= 0 then 0 when p_days <= 1 then 1 when p_days <= 7 then 7
              when p_days <= 30 then 30 when p_days <= 90 then 90 else 0 end
$$;
-- Windows start on the hour, so they move once an hour rather than continuously.
create or replace function public.period_start(p_days integer) returns timestamptz language sql stable parallel safe set search_path = public as $$
  select case when snap_days(p_days) = 0 then '-infinity'::timestamptz
              else date_trunc('hour', now()) - make_interval(days => snap_days(p_days)) end
$$;

-- Coarse recency, also measured from the hour so the label can't be polled to the minute.
create or replace function public.recency_label(p_ts timestamptz) returns text language sql stable parallel safe as $$
  select case
    when p_ts is null then null
    when (p_ts at time zone 'Asia/Kolkata')::date = (date_trunc('hour', now()) at time zone 'Asia/Kolkata')::date then 'today'
    when p_ts > date_trunc('hour', now()) - interval '7 days' then 'this week'
    when p_ts > date_trunc('hour', now()) - interval '30 days' then 'this month'
    else 'earlier' end
$$;

-- ---------------------------------------------------------------------------
-- Abuse / personal-details filter: also catch spaced or +91 phone numbers and short links.
create or replace function public.moderate_review(body text)
returns text language plpgsql stable security definer set search_path = public as $$
declare norm text; squeezed text; squashed text; w text; pat text; digits text;
begin
  if body is null or btrim(body) = '' then return null; end if;
  digits := regexp_replace(body, '[\s().+/-]', '', 'g');
  if digits ~ '\d{10}' or body ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
     or body ~* '(https?://|www\.|\.(com|in|me|ly|gl|io|co|app|link|xyz|net|org|to|gg|site|shop)\y|\m(t|wa)\.me\M)'   -- \y is a word boundary (\b means backspace here)
     or body ~ '(^|\s)@\w' then return 'hidden'; end if;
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
revoke execute on function public.moderate_review(text) from public, anon, authenticated;

create or replace function public.public_name_ok(t text) returns boolean language sql stable security definer set search_path = public as $$
  select t is null or btrim(t) = '' or (char_length(t) <= 80 and coalesce(moderate_review(t), 'ok') = 'ok')
$$;
revoke execute on function public.public_name_ok(text) from public, anon, authenticated;

-- A comparison's app prices: an object of at most 12 apps, names up to 40 characters, numbers ₹0–₹1,00,000.
create or replace function public.totals_ok(t jsonb) returns boolean language sql immutable set search_path = '' as $$
  select jsonb_typeof(t) = 'object'
     and (select count(*) from pg_catalog.jsonb_each(t)) <= 12
     and not exists (select 1 from pg_catalog.jsonb_each(t) e
                     where char_length(e.key) > 40 or jsonb_typeof(e.value) <> 'number'
                        or (e.value)::text::numeric < 0 or (e.value)::text::numeric > 100000)
$$;

-- ---------------------------------------------------------------------------
-- New columns and checks (checks are NOT VALID, so existing rows are not re-checked)
alter table public.comparisons add column if not exists source text;
alter table public.comparisons add column if not exists names_public boolean;
alter table public.comparisons add column if not exists inserted_at timestamptz not null default now();
create index if not exists comparisons_user_inserted on public.comparisons (user_id, inserted_at desc);


-- ---------------------------------------------------------------------------
-- Reports that still count: those made since the operator last restored the review.
create or replace function public.review_report_count(p_id uuid, p_since timestamptz) returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from review_reports where comparison_id = p_id and created_at > coalesce(p_since, '-infinity'::timestamptz)
$$;
revoke execute on function public.review_report_count(uuid, timestamptz) from public, anon, authenticated;

-- The review trigger owns review_status, reviewed_at and review_restored_at. Only report_review() and
-- restore_review() can change status or restore time, through a transaction-local setting the API can't set.
create or replace function public.comparisons_review_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_operator boolean := coalesce(current_setting('nomnom.review_status_change', true), '') = 'on';
begin
  if not v_operator then
    new.review_restored_at := case when tg_op = 'UPDATE' then old.review_restored_at end;
  end if;
  if new.review is not null then new.review := left(btrim(regexp_replace(new.review, '\s+', ' ', 'g')), 280); end if;

  if new.review is null or new.review = '' then
    new.review := null; new.review_status := null;
    new.reviewed_at := case when tg_op = 'UPDATE' then old.reviewed_at end;   -- reports are kept
  elsif tg_op = 'UPDATE' and new.review is not distinct from old.review then
    new.reviewed_at := old.reviewed_at;
    if v_operator then
      null;                                             -- report_review() / restore_review() decide
    elsif old.review_status in ('reported', 'pending_review') then
      new.review_status := old.review_status;
    else
      new.review_status := moderate_review(new.review);
    end if;
  else
    new.review_status := moderate_review(new.review);
    if tg_op = 'UPDATE' and new.review_status = 'ok'
       and (old.review_status in ('reported', 'pending_review')
            or review_report_count(new.id, new.review_restored_at) >= review_report_threshold()) then
      new.review_status := 'pending_review';            -- neither an edit nor clear-and-repost lifts a hide
    end if;
    new.reviewed_at := now();
    if (select count(*) from comparisons c
        where c.user_id = new.user_id and c.id <> new.id and c.reviewed_at > now() - interval '1 day') >= 20 then
      raise exception 'You can post up to 20 reviews a day.';
    end if;
  end if;
  return new;
end $$;

-- Names that fail the filter stay in the person's own history but never reach public figures.
create or replace function public.comparisons_names_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.names_public := public_name_ok(new.dish) and public_name_ok(new.variant) and public_name_ok(new.restaurant)
    and public_name_ok(new.winner) and public_name_ok(new.ordered_from)
    and not exists (select 1 from jsonb_object_keys(case when jsonb_typeof(new.totals) = 'object' then new.totals else '{}'::jsonb end) k
                    where not public_name_ok(k));
  return new;
end $$;
drop trigger if exists comparisons_names_guard on public.comparisons;
create trigger comparisons_names_guard before insert or update on public.comparisons
  for each row execute function public.comparisons_names_guard();

-- At most saves_per_day() new rows per account per day, counted by when they were really inserted.
create or replace function public.comparisons_rate_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.inserted_at := now();
  if (select count(*) from comparisons c where c.user_id = new.user_id and c.inserted_at > now() - interval '1 day') >= saves_per_day() then
    raise exception 'You can save up to % entries a day.', saves_per_day();
  end if;
  return new;
end $$;
drop trigger if exists comparisons_rate_guard on public.comparisons;
create trigger comparisons_rate_guard before insert on public.comparisons
  for each row execute function public.comparisons_rate_guard();

-- Fill names_public for existing rows. The status setting keeps every review status exactly as it is.
do $$ begin
  perform set_config('nomnom.review_status_change', 'on', true);
  update public.comparisons set names_public = null where names_public is null;
  perform set_config('nomnom.review_status_change', 'off', true);
end $$;

-- Checks for new and edited rows (added after the fill above, NOT VALID so existing rows aren't re-checked).
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'comparisons_source_check') then
    alter table public.comparisons add constraint comparisons_source_check check (source in ('compare', 'log')) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'comparisons_totals_ok') then
    alter table public.comparisons add constraint comparisons_totals_ok check (public.totals_ok(totals)) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'comparisons_amounts_ok') then
    alter table public.comparisons add constraint comparisons_amounts_ok check (
      (price is null or price between 1 and 100000) and total between 0 and 100000 and saved between 0 and 100000) not valid;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Column-level grants: the site writes only these columns. Everything else is set by triggers or the operator.
revoke insert, update on public.comparisons from authenticated;
grant insert (id, created_at, city, area_key, dish, variant, qty, members, coupon_applied, source, restaurant, winner,
              total, saved, totals, ordered_from, price, rating, rated_at, review) on public.comparisons to authenticated;
grant update (rating, rated_at, review) on public.comparisons to authenticated;
revoke truncate, references, trigger on public.comparisons, public.profiles from authenticated;
revoke all on public.comparisons, public.profiles from anon;

-- ---------------------------------------------------------------------------
-- Reports
create or replace function public.report_review(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_owner uuid; v_status text; v_restored timestamptz; v_new integer; v_age timestamptz;
begin
  if auth.uid() is null then raise exception 'Sign in to report a review.'; end if;
  select user_id, review_status, review_restored_at into v_owner, v_status, v_restored
  from comparisons where id = p_id and review is not null;
  if not found then return 'missing'; end if;
  if v_owner = auth.uid() then return 'own'; end if;
  if v_status is distinct from 'ok' then return 'hidden'; end if;
  select created_at into v_age from auth.users where id = auth.uid();
  if v_age is null or v_age > now() - make_interval(hours => account_min_age_hours()) then return 'new'; end if;
  if exists (select 1 from review_reports where comparison_id = p_id and reporter = auth.uid()) then return 'already'; end if;
  if (select count(*) from review_reports where reporter = auth.uid() and created_at > now() - interval '1 day') >= review_reports_per_day() then
    return 'limit';
  end if;
  insert into review_reports (comparison_id, reporter) values (p_id, auth.uid()) on conflict do nothing;
  get diagnostics v_new = row_count;
  if review_report_count(p_id, v_restored) >= review_report_threshold() then
    perform set_config('nomnom.review_status_change', 'on', true);
    update comparisons set review_status = 'pending_review' where id = p_id;
    perform set_config('nomnom.review_status_change', 'off', true);
    return 'hidden';
  end if;
  return case when v_new = 0 then 'already' else 'reported' end;
end $$;
revoke all on function public.report_review(uuid) from public, anon;
grant execute on function public.report_review(uuid) to authenticated;

create or replace function public.pending_reviews()
returns table (id uuid, review text, status text, reports integer, restaurant text, dish text, city text, reviewed_at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.review, c.review_status, review_report_count(c.id, c.review_restored_at),
         c.restaurant, c.dish, c.city, c.reviewed_at
  from comparisons c
  where c.review_status in ('pending_review', 'reported')
  order by c.reviewed_at desc
$$;
revoke all on function public.pending_reviews() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- One row per (comparison, app) with a usable price. Internal only.
-- Skips: coupon entries, logged whole orders, names that failed the filter, accounts younger than a day.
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
  join auth.users u on u.id = c.user_id and u.created_at <= now() - make_interval(hours => account_min_age_hours())
  cross join lateral jsonb_each_text(case when jsonb_typeof(c.totals) = 'object' then c.totals else '{}'::jsonb end) t
  cross join lateral (select case when t.value ~ '^\s*\d{1,6}(\.\d{1,2})?\s*$' then t.value::numeric end as price) x
  where not c.coupon_applied
    and coalesce(c.source, 'compare') = 'compare'
    and coalesce(c.names_public, true)
    and (p_city is null or c.city = left(p_city, 60))
    and (p_area is null or c.area_key = left(p_area, 40))
    and c.created_at > period_start(p_days)
    and norm_name(c.restaurant) <> ''
    and norm_name(c.dish) <> ''
    and btrim(t.key) <> ''
    and x.price between 1 and 100000
$$;
revoke all on function public.deal_observations(text, text, integer) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Find a deal. Same arguments as before; the grading arguments are now ignored (server constants apply).
create or replace function public.find_deals(
  p_city text, p_dish text, p_variant text default '', p_area text default null, p_qty integer default 1,
  p_days integer default 30, p_member_apps text[] default '{}',
  p_min_users integer default 3, p_strong_users integer default 5, p_strong_obs integer default 5, p_fresh_days integer default 7)
returns jsonb language sql stable security definer set search_path = public as $$
  with args as materialized (
    select norm_name(left(p_dish, 80)) as dkey, norm_name(left(coalesce(p_variant, ''), 60)) as vkey,
           least(greatest(coalesce(p_qty, 1), 1), 50) as qty,
           coalesce((select array_agg(lower(btrim(a))) from unnest((coalesce(p_member_apps, '{}'))[1:4]) a), '{}') as mem,
           privacy_min_people() as min_users, privacy_range_min_people() as range_users,
           deal_strong_people() as strong_users, deal_strong_reports() as strong_obs, deal_fresh_days() as fresh_days
  ), scope as (
    select s.* from deal_observations(p_city, p_area, p_days) s, args a where s.dkey = a.dkey
  ), obs as (
    select s.* from scope s, args a
    where s.vkey = a.vkey and s.qty = a.qty
      and ((s.akey = any(a.mem) and s.member is true) or (not (s.akey = any(a.mem)) and s.member is false))
  ), per_user as (
    select rkey, akey, user_id, percentile_cont(0.5) within group (order by price) as up,
           min(price) as lo, max(price) as hi, count(*) as n, max(created_at) as last
    from obs group by rkey, akey, user_id
  ), combo as (
    select p.rkey, p.akey, percentile_cont(0.5) within group (order by p.up) as med,
           min(p.lo) as lo, max(p.hi) as hi, sum(p.n)::int as obs, count(*)::int as users, max(p.last) as last
    from per_user p group by p.rkey, p.akey
  ), appname as (
    select akey, mode() within group (order by app) as app from obs group by akey
  ), graded as (
    select c.*, an.app,
           case when c.users >= a.strong_users and c.obs >= a.strong_obs
                     and c.last > date_trunc('hour', now()) - make_interval(days => a.fresh_days) then 'strong'
                else 'limited' end as confidence
    from combo c join appname an using (akey) cross join args a
    where c.users >= a.min_users
  ), best as (
    select distinct on (rkey) rkey, akey, med, confidence, users, last from graded order by rkey, med, users desc, last desc
  ), restname as (
    select rkey, mode() within group (order by restaurant) as name, count(distinct user_id)::int as rusers, count(*)::int as robs
    from obs group by rkey
  ), rest as (
    select b.*, rn.name, rn.rusers, rn.robs from best b join restname rn using (rkey)
  ), appjson as (
    select g.rkey, g.akey, jsonb_build_object('app', g.app, 'median', round_price(g.med::numeric),
             'low', case when g.users >= a.range_users then round_price(g.lo) end,
             'high', case when g.users >= a.range_users then round_price(g.hi) end,
             'observations', g.obs, 'contributors', g.users, 'recency', recency_label(g.last), 'confidence', g.confidence) as j,
           g.med, g.users
    from graded g cross join args a
  )
  select jsonb_build_object(
    'observations', (select coalesce(sum(g.obs), 0)::int from graded g),
    'contributors', (select count(distinct o.user_id) from obs o join graded g on g.rkey = o.rkey and g.akey = o.akey),
    'restaurants', coalesce((select jsonb_agg(jsonb_build_object(
        'name', r.name, 'observations', r.robs, 'contributors', r.rusers,
        'best', (select j from appjson x where x.rkey = r.rkey and x.akey = r.akey),
        'apps', (select jsonb_agg(x.j order by x.med, x.users desc) from appjson x where x.rkey = r.rkey))
      order by r.med, r.users desc, r.last desc, r.name)
      from rest r), '[]'::jsonb),
    'other_variants', coalesce((select jsonb_agg(jsonb_build_object('variant', v.variant, 'qty', v.qty, 'observations', v.n) order by v.n desc)
      from (select coalesce(initcap(nullif(s.vkey, '')), '') as variant, s.qty, count(*)::int as n
            from scope s, args a where not (s.vkey = a.vkey and s.qty = a.qty)
            group by s.vkey, s.qty
            having count(distinct s.user_id) >= (select min_users from args)
            order by count(*) desc limit 6) v), '[]'::jsonb),
    'unknown_membership', (select case when count(distinct s.user_id) >= (select min_users from args) then count(*) else 0 end
                           from scope s, args a where s.vkey = a.vkey and s.member is null),
    'thresholds', (select jsonb_build_object('min_users', min_users, 'range_users', range_users, 'strong_users', strong_users,
                    'strong_obs', strong_obs, 'fresh_days', fresh_days, 'price_step', privacy_price_step()) from args)
  );
$$;
revoke all on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) from public;
grant execute on function public.find_deals(text, text, text, text, integer, integer, text[], integer, integer, integer, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Discover, by price. Non-member prices only; every figure counts each person once.
create or replace function public.value_stats(p_city text default null, p_area text default null, p_days integer default 30, p_min_users integer default 3)
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as (select privacy_min_people() as n),
  obs as (select * from deal_observations(p_city, p_area, p_days) where member is false),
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
revoke all on function public.value_stats(text, text, integer, integer) from public;
grant execute on function public.value_stats(text, text, integer, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Discover: what people are eating. Ranked by number of people; each person counts once per dish, restaurant
-- and app. Typical price: non-member orders, per quantity, rounded. Ratings: 5+ people, rounded to the half star.
create or replace function public.popular_stats(p_city text default null, p_days integer default 30, p_area text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with cfg as (select privacy_min_people() as n, privacy_rating_min_people() as rn),
  base as (
    select c.* from comparisons c
    join auth.users u on u.id = c.user_id and u.created_at <= now() - make_interval(hours => account_min_age_hours())
    where not c.coupon_applied and coalesce(c.names_public, true)
      and c.created_at > period_start(p_days)
      and (p_city is null or c.city = left(p_city, 60))
      and (p_area is null or c.area_key = left(p_area, 40))
  ), o as (
    select norm_name(dish) as dkey, norm_name(variant) as vkey, coalesce(qty, 1)::int as qty, norm_name(restaurant) as rkey,
           ordered_from, rating, price, members, user_id
    from base where ordered_from is not null
  ), pd as (                                   -- one entry per person per dish
    select dkey, vkey, qty, user_id, count(*) as n, avg(rating) as r,
           percentile_cont(0.5) within group (order by price) filter (where members = '{}' and price is not null) as p
    from o where dkey <> '' group by dkey, vkey, qty, user_id
  ), pr as (
    select rkey, user_id, count(*) as n, avg(rating) as r from o where rkey <> '' group by rkey, user_id
  ), pa as (
    select ordered_from, user_id, count(*) as n from o group by ordered_from, user_id
  ), wb as (                                   -- comparisons with at least two apps, for "cheapest most often"
    select winner, user_id from base
    where jsonb_typeof(totals) = 'object' and (select count(*) from jsonb_object_keys(totals)) >= 2
  ), op as (select count(distinct user_id) as people from o),
     bp as (select count(distinct user_id) as people from base),
     wp as (select count(distinct user_id) as people from wb)
  select jsonb_build_object(
    'total',  (select case when (select people from op) >= (select n from cfg) then (select count(*) from o) end),
    'people', (select case when (select people from op) >= (select n from cfg) then (select people from op) end),
    'dishes', coalesce((select jsonb_agg(t) from (
        select case when qty > 1 then qty || ' × ' else '' end || initcap(dkey) || case when vkey <> '' then ' — ' || initcap(vkey) else '' end as name,
               qty, sum(n)::int as orders, count(*)::int as people,
               case when count(r) >= (select rn from cfg) then round(avg(r) * 2) / 2 end as rating,
               case when count(r) >= (select rn from cfg) then count(r)::int end as ratings,
               case when count(p) >= (select n from cfg) then round_price((percentile_cont(0.5) within group (order by p))::numeric)::int end as typical_price
        from pd group by dkey, vkey, qty
        having count(*) >= (select n from cfg)
        order by count(*) desc, sum(n) desc limit 10) t), '[]'::jsonb),
    'restaurants', coalesce((select jsonb_agg(t) from (
        select initcap(rkey) as name, sum(n)::int as orders, count(*)::int as people,
               case when count(r) >= (select rn from cfg) then round(avg(r) * 2) / 2 end as rating,
               case when count(r) >= (select rn from cfg) then count(r)::int end as ratings
        from pr group by rkey
        having count(*) >= (select n from cfg)
        order by count(*) desc, sum(n) desc limit 10) t), '[]'::jsonb),
    'apps', coalesce((select jsonb_agg(t) from (
        select ordered_from as name, sum(n)::int as orders, count(*)::int as people from pa group by ordered_from
        having count(*) >= (select n from cfg) order by count(*) desc) t), '[]'::jsonb),
    'winners', coalesce((select jsonb_agg(t) from (
        select winner as name, count(distinct user_id)::int as people from wb group by winner
        having count(distinct user_id) >= (select n from cfg) order by count(distinct user_id) desc limit 6) t), '[]'::jsonb),
    'comparers', (select case when (select people from wp) >= (select n from cfg) then (select people from wp) end),
    'comparisons', (select case when (select people from bp) >= (select n from cfg) then (select count(*) from base) end)
  );
$$;
revoke all on function public.popular_stats(text, integer, text) from public;
grant execute on function public.popular_stats(text, integer, text) to anon, authenticated;

-- Public reviews. Filtering by area needs at least privacy_min_people() different reviewers there.
create or replace function public.recent_reviews(p_city text default null, p_area text default null, p_limit integer default 10)
returns jsonb language sql stable security definer set search_path = public as $$
  with r as (
    select * from comparisons
    where review_status = 'ok' and review is not null and coalesce(names_public, true)
      and (p_city is null or city = left(p_city, 60)) and (p_area is null or area_key = left(p_area, 40))
  )
  select coalesce(jsonb_agg(t), '[]'::jsonb) from (
    select id, initcap(norm_name(dish)) as dish, variant, restaurant, ordered_from as app, rating, review, recency_label(reviewed_at) as recency
    from r
    where p_area is null or (select count(distinct user_id) from r) >= privacy_min_people()
    order by reviewed_at desc limit least(greatest(p_limit, 1), 30)) t;
$$;
revoke all on function public.recent_reviews(text, text, integer) from public;
grant execute on function public.recent_reviews(text, text, integer) to anon, authenticated;

-- Autocomplete: as before, but only from rows whose names passed the filter, and with bounded arguments.
create or replace function public.name_suggestions(p_city text, p_kind text, p_dish text default null)
returns jsonb language sql stable security definer set search_path = public as $$
  with args as materialized (select left(p_city, 60) as city, norm_name(left(p_dish, 80)) as dkey),
  src as (
    select case p_kind when 'dish' then c.dish when 'variant' then c.variant when 'restaurant' then c.restaurant end as raw
    from comparisons c, args a
    where a.city is not null and c.city = a.city and p_kind in ('dish', 'variant', 'restaurant')
      and coalesce(c.names_public, true) and coalesce(c.source, 'compare') = 'compare'
      and (p_kind <> 'variant' or (p_dish is not null and norm_name(c.dish) = a.dkey))
  ), named as (
    select norm_name(raw) as k, btrim(regexp_replace(raw, '\s+', ' ', 'g')) as shown
    from src where raw is not null and char_length(raw) <= 80 and norm_name(raw) <> ''
  ), top as (
    select k, mode() within group (order by shown) as shown, count(*) as n
    from named group by k order by count(*) desc, k limit 30
  )
  select coalesce(jsonb_agg(shown order by n desc, k), '[]'::jsonb) from top;
$$;
revoke all on function public.name_suggestions(text, text, text) from public;
grant execute on function public.name_suggestions(text, text, text) to anon, authenticated;

-- Small public helpers stay callable; the sensitive ones were revoked above.
grant execute on function public.nomnom_settings() to anon, authenticated;
