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
