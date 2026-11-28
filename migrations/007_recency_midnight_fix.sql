-- Nom Nom 007: fixes the "today" recency label just after midnight in India. Safe to run more than once. Run after 006.
--
-- 006 rounded now() down to the hour in the database's own time zone (UTC) and only then converted it to India time.
-- UTC hours start at :30 past the hour in India, so between 00:00 and 00:30 IST the rounded time was still
-- yesterday evening, and anything reported "today" was labelled "this week". The rounding now happens in India time.
-- The other windows (this week, this month, the fixed periods) are unaffected: they measure whole days.
create or replace function public.recency_label(p_ts timestamptz) returns text language sql stable parallel safe as $$
  select case
    when p_ts is null then null
    when (p_ts at time zone 'Asia/Kolkata')::date = date_trunc('hour', now() at time zone 'Asia/Kolkata')::date then 'today'
    when p_ts > date_trunc('hour', now()) - interval '7 days' then 'this week'
    when p_ts > date_trunc('hour', now()) - interval '30 days' then 'this month'
    else 'earlier' end
$$;
