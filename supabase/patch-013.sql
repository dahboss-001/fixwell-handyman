-- ============================================================
-- FIXWELL HANDYMAN - PATCH 013
-- Booking edit guard + small amendment to patch-012.
--
-- 1) Bookings: before this, the customer could update every column
--    on their own booking (status, quote_amount, artisan, anything),
--    and any approved artisan could update every column on any open
--    "received" booking. This trigger limits what each side may change:
--      customer: cancel a live booking, or approve a quote
--                (quote_sent -> in_progress). Nothing else.
--      artisan:  accept an open lead (assigned to themselves only),
--                send a quote on their own job, set the appointment,
--                mark their own in_progress job completed.
--    Everything else is silently reset to its old value.
--    New bookings are always forced to status "received" with no
--    artisan and no quote, so a fake "completed" booking cannot be
--    inserted directly.
--    Admins and the SQL editor are unrestricted, and the
--    customer_accept_quote function (patch-006) is re-created here
--    with an internal pass flag so its booking update still works.
--
-- 2) Amendment to patch-012's application guard: the artisan
--    "Reapply" button sets a declined application to "withdrawn".
--    Patch-012 blocked every status change by non-admins, which
--    breaks that button. This re-creates the same guard but also
--    lets the owner withdraw a declined application. Running this
--    patch covers patch-012 completely, whether or not patch-012
--    was already run.
--
-- ADDITIVE + RE-RUNNABLE. Safe to run after patches 001-012.
-- ============================================================

-- ---------- 1a) booking guard ----------
create or replace function protect_booking_write() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_rpc      boolean := coalesce(current_setting('fixwell.booking_rpc', true), '') = '1';
  v_customer boolean;
  v_artisan  boolean;
  v_approved boolean;
  v_name     text;
begin
  -- SQL editor (no signed-in user), admins, and the internal pass
  -- used by checked RPC functions: unrestricted.
  if auth.uid() is null or is_admin() or v_rpc then
    return new;
  end if;

  select full_name into v_name from profiles where id = auth.uid();

  if tg_op = 'INSERT' then
    if is_suspended() then raise exception 'Account suspended'; end if;
    -- a new booking is always an open request from the caller
    new.customer_id   := auth.uid();
    new.customer_name := coalesce(v_name, new.customer_name);
    new.status        := 'received';
    new.artisan_id    := null;
    new.artisan_name  := null;
    new.quote_amount  := null;
    return new;
  end if;

  -- UPDATE from here on
  if is_suspended() then
    new := old;
    return new;
  end if;

  v_customer := old.customer_id = auth.uid();
  v_artisan  := old.artisan_id = auth.uid();
  v_approved := exists (
    select 1 from artisan_applications a
    where a.user_id = auth.uid() and a.status = 'approved');

  -- columns only an admin or a checked RPC may ever change
  new.id             := old.id;
  new.ref            := old.ref;
  new.customer_id    := old.customer_id;
  new.customer_name  := old.customer_name;
  new.service        := old.service;
  new.city           := old.city;
  new.area           := old.area;
  new.urgency        := old.urgency;
  new.description    := old.description;
  new.preferred_date := old.preferred_date;
  new.property_id    := old.property_id;
  new.created_at     := old.created_at;

  if v_customer then
    -- customers never touch assignment, quote or appointment fields
    new.artisan_id       := old.artisan_id;
    new.artisan_name     := old.artisan_name;
    new.quote_amount     := old.quote_amount;
    new.appointment_at   := old.appointment_at;
    new.appointment_note := old.appointment_note;
    -- allowed: cancel a live booking; approve a quote that was sent
    if not (
      (new.status = 'cancelled' and old.status in ('received', 'assigned', 'quote_sent', 'in_progress'))
      or (new.status = 'in_progress' and old.status = 'quote_sent')
      or (new.status = old.status)
    ) then
      new.status := old.status;
    end if;
    return new;
  end if;

  if v_approved and (v_artisan or old.status = 'received') then
    if old.status = 'received' then
      -- accepting an open lead: only "assigned", and always to the caller
      new.quote_amount := old.quote_amount;
      if new.status = 'assigned' then
        new.artisan_id   := auth.uid();
        new.artisan_name := coalesce(v_name, new.artisan_name);
      else
        new.status       := old.status;
        new.artisan_id   := old.artisan_id;
        new.artisan_name := old.artisan_name;
      end if;
      -- appointment fields only on jobs already theirs
      new.appointment_at   := old.appointment_at;
      new.appointment_note := old.appointment_note;
    else
      -- their own job: assigned -> quote_sent (amount may change),
      -- in_progress -> completed, appointment edits, nothing else
      new.artisan_id   := old.artisan_id;
      new.artisan_name := old.artisan_name;
      if new.status = 'quote_sent' and old.status = 'assigned' then
        null; -- quote_amount change allowed
      elsif (new.status = 'completed' and old.status = 'in_progress')
         or (new.status = old.status) then
        new.quote_amount := old.quote_amount;
      else
        new.status       := old.status;
        new.quote_amount := old.quote_amount;
      end if;
    end if;
    return new;
  end if;

  -- anyone else: nothing changes (row-level security should already
  -- have blocked this, the reset is a second line of defence)
  new := old;
  return new;
end $$;

drop trigger if exists trg_protect_booking_write on bookings;
create trigger trg_protect_booking_write before insert or update on bookings
  for each row execute function protect_booking_write();

-- ---------- 1b) give the checked quote-accept RPC its internal pass ----------
-- Same function as patch-006, plus the pass flag the guard above trusts.
create or replace function customer_accept_quote(p_quote uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_q quotes%rowtype;
  v_b bookings%rowtype;
  v_other record;
begin
  perform set_config('fixwell.booking_rpc', '1', true);
  select * into v_q from quotes where id = p_quote and status = 'pending';
  if not found then raise exception 'Quote not found or already handled'; end if;
  select * into v_b from bookings where id = v_q.booking_id;
  if v_b.customer_id <> auth.uid() then raise exception 'Only the customer can pick a quote'; end if;
  if v_b.status <> 'received' then raise exception 'This booking already has an artisan'; end if;

  update quotes set status = 'accepted', updated_at = now() where id = v_q.id;
  for v_other in select id, artisan_id from quotes where booking_id = v_b.id and status = 'pending' loop
    update quotes set status = 'declined', updated_at = now() where id = v_other.id;
    perform notify(v_other.artisan_id, 'quote',
      'Your quote on ' || v_b.ref || ' was not chosen this time.', '#/artisan');
  end loop;
  update bookings set
    artisan_id = v_q.artisan_id,
    artisan_name = v_q.artisan_name,
    quote_amount = v_q.amount,
    status = 'in_progress'
    where id = v_b.id;
  perform notify(v_q.artisan_id, 'quote',
    'Your quote of ₦' || v_q.amount || ' on ' || v_b.ref || ' was accepted. The job is yours.', '#/artisan');
end $$;

-- ---------- 2) application guard, amended (supersedes patch-012) ----------
create or replace function protect_application_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_admin() then
    if tg_op = 'INSERT' then
      new.status := 'pending';
    elsif new.status is distinct from old.status then
      -- owners may only withdraw a declined application (reapply flow);
      -- every other status change stays admin-only
      if not (old.status = 'declined' and new.status = 'withdrawn'
              and old.user_id = auth.uid()) then
        new.status := old.status;
      end if;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_app_status on artisan_applications;
create trigger trg_protect_app_status before insert or update on artisan_applications
  for each row execute function protect_application_status();
