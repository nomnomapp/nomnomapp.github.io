-- Nom Nom 005: review moderation. Safe to run more than once. Run after 004.
--
-- Old rule: any 2 reports hid a review, and the same person could be counted once but nobody checked the author.
-- New rule:
--   * One report per signed-in account per review (primary key), and authors can't report their own review.
--   * After 3 different accounts report it (review_report_threshold()), the review is hidden and its
--     review_status becomes 'pending_review' until the operator restores it.
--   * Hidden reviews stay hidden if the author edits them; the operator decides.
--   * restore_review(id) puts one back. Only the database owner (Supabase SQL Editor) can run it.
-- Existing rows are untouched. A review that two people reported under the old rule keeps its 'reported' status
-- (still hidden); restore it with restore_review() if you want it back.

alter table public.comparisons add column if not exists review_restored_at timestamptz;

-- Allow the new status. Every existing value is still allowed, so no row changes.
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.comparisons'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%review_status%'
  loop
    execute format('alter table public.comparisons drop constraint %I', c);
  end loop;
  alter table public.comparisons add constraint comparisons_review_status_check
    check (review_status in ('ok', 'hidden', 'reported', 'pending_review'));
end $$;

create or replace function public.review_report_threshold() returns integer language sql immutable parallel safe as $$ select 3 $$;

-- A reported review stays hidden until restore_review() runs. report_review() and restore_review() flag their own
-- status change with a transaction-local setting; anything arriving through the API cannot.
create or replace function public.comparisons_review_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.review is not null then new.review := left(btrim(regexp_replace(new.review, '\s+', ' ', 'g')), 280); end if;
  if new.review is null or new.review = '' then
    new.review := null; new.review_status := null;
  elsif tg_op = 'UPDATE' and new.review is not distinct from old.review then
    if current_setting('nomnom.review_status_change', true) = 'on' then
      null;                                            -- set deliberately by report_review() / restore_review()
    elsif old.review_status in ('reported', 'pending_review') then
      new.review_status := old.review_status;          -- hidden until the operator restores it
    else
      new.review_status := moderate_review(new.review);
    end if;
  else
    new.review_status := moderate_review(new.review);
    if tg_op = 'UPDATE' and old.review_status in ('reported', 'pending_review') and new.review_status = 'ok' then
      new.review_status := 'pending_review';           -- an edit does not lift a hide
    end if;
    if tg_op = 'INSERT' or new.review is distinct from old.review then
      new.reviewed_at := now();
      if (select count(*) from comparisons c where c.user_id = new.user_id and c.reviewed_at > now() - interval '1 day') >= 20 then
        raise exception 'You can post up to 20 reviews a day.';
      end if;
    end if;
  end if;
  return new;
end $$;

-- Returns 'reported' (counted), 'already' (you reported it before), 'own' (your own review),
-- 'hidden' (it is hidden now or already was) or 'missing'.
create or replace function public.report_review(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_owner uuid; v_status text; v_restored timestamptz; v_n integer; v_new integer;
begin
  if auth.uid() is null then raise exception 'Sign in to report a review.'; end if;
  select user_id, review_status, review_restored_at into v_owner, v_status, v_restored
  from comparisons where id = p_id and review is not null;
  if not found then return 'missing'; end if;
  if v_owner = auth.uid() then return 'own'; end if;
  if v_status is distinct from 'ok' then return 'hidden'; end if;
  insert into review_reports (comparison_id, reporter) values (p_id, auth.uid()) on conflict do nothing;
  get diagnostics v_new = row_count;
  -- reports made before the operator last restored the review no longer count
  select count(*) into v_n from review_reports where comparison_id = p_id and created_at > coalesce(v_restored, '-infinity'::timestamptz);
  if v_n >= review_report_threshold() then
    perform set_config('nomnom.review_status_change', 'on', true);
    update comparisons set review_status = 'pending_review' where id = p_id;
    perform set_config('nomnom.review_status_change', 'off', true);
    return 'hidden';
  end if;
  return case when v_new = 0 then 'already' else 'reported' end;
end $$;
revoke all on function public.report_review(uuid) from public;
grant execute on function public.report_review(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Operator tools. Run these in the Supabase SQL Editor; the API roles cannot call them.
--
--   See what is waiting:   select * from public.pending_reviews();
--   Put one back:          select public.restore_review('PASTE-THE-ID-HERE');
--   Keep it hidden:        nothing to do (or delete the row: delete from public.comparisons where id = '...';)
create or replace function public.pending_reviews()
returns table (id uuid, review text, status text, reports integer, restaurant text, dish text, city text, reviewed_at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.review, c.review_status,
         (select count(*)::int from review_reports r where r.comparison_id = c.id and r.created_at > coalesce(c.review_restored_at, '-infinity'::timestamptz)),
         c.restaurant, c.dish, c.city, c.reviewed_at
  from comparisons c
  where c.review_status in ('pending_review', 'reported')
  order by c.reviewed_at desc
$$;

-- Restores a hidden review. It still has to pass the abuse filter, so the result is 'ok' or 'hidden'.
-- Earlier reports stop counting, so it takes 3 new reports from different accounts to hide it again.
create or replace function public.restore_review(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_text text; v_new text;
begin
  select review into v_text from comparisons where id = p_id;
  if v_text is null then return 'not found'; end if;
  v_new := moderate_review(v_text);
  perform set_config('nomnom.review_status_change', 'on', true);
  update comparisons set review_status = v_new, review_restored_at = now() where id = p_id;
  perform set_config('nomnom.review_status_change', 'off', true);
  return v_new;
end $$;

revoke all on function public.pending_reviews() from public, anon, authenticated;
revoke all on function public.restore_review(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.pending_reviews() to service_role;
    grant execute on function public.restore_review(uuid) to service_role;
  end if;
end $$;
