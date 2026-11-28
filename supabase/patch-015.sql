-- ============================================================
-- FIXWELL HANDYMAN - PATCH 015
-- Stop fake reviews: before this, anyone signed in could insert a
-- review for any booking id, including bookings that do not exist
-- or were never completed, and reviews are public on the landing
-- page. Now a review is accepted only when:
--   - the booking exists and belongs to the reviewer,
--   - the booking is completed,
--   - the booking has no review yet,
--   - the rating is a whole number from 1 to 5.
-- The reviewer, displayed name, service and city are taken from the
-- booking and the reviewer's profile, so the public text cannot be
-- dressed up as a different job. Admins and the SQL editor are
-- unrestricted. Together with patch-013 (which forces new bookings
-- to "received"), a review now always sits behind a real finished
-- job.
-- ADDITIVE + RE-RUNNABLE. Safe to run after patches 001-014.
-- ============================================================

create or replace function protect_review_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_b bookings%rowtype;
  v_name text;
begin
  if auth.uid() is null or is_admin() then
    return new;
  end if;

  select * into v_b from bookings where id = new.booking_id;
  if not found then raise exception 'Booking not found'; end if;
  if v_b.customer_id <> auth.uid() then
    raise exception 'You can only review your own bookings';
  end if;
  if v_b.status <> 'completed' then
    raise exception 'You can only review a completed job';
  end if;
  if exists (select 1 from reviews r where r.booking_id = new.booking_id) then
    raise exception 'This job already has a review';
  end if;
  if new.rating is null or new.rating < 1 or new.rating > 5 then
    raise exception 'Rating must be between 1 and 5';
  end if;

  select full_name into v_name from profiles where id = auth.uid();
  new.customer_id   := auth.uid();
  new.customer_name := coalesce(v_name, new.customer_name);
  new.service       := v_b.service;
  new.city          := v_b.city;
  return new;
end $$;

drop trigger if exists trg_protect_review_insert on reviews;
create trigger trg_protect_review_insert before insert on reviews
  for each row execute function protect_review_insert();
