-- ============================================================
-- FIXWELL HANDYMAN - PATCH 014
-- Stop self-activated plans: before this, anyone could insert their
-- own memberships row with status 'active' (a free paid plan), and
-- their own subscriptions row with any status. Now:
--   subscriptions inserted by a non-admin are forced to 'requested'
--   (the status the app already uses), memberships to 'pending'.
-- Non-admins can never change the status afterwards; only admins
-- (or the SQL editor) can, and admins get a memberships counterpart
-- to admin_set_subscription_status so they can activate a paid plan
-- from the dashboard. The Paystack edge function uses the service
-- key (no signed-in user), so it is unaffected.
-- ADDITIVE + RE-RUNNABLE. Safe to run after patches 001-013.
-- ============================================================

-- ---------- 1) force new plans to a pending state ----------
create or replace function protect_plan_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_admin() then
    if tg_op = 'INSERT' then
      if tg_table_name = 'subscriptions' then
        new.status := 'requested';
      else
        new.status := 'pending';
      end if;
    elsif new.status is distinct from old.status then
      new.status := old.status;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists trg_protect_sub_status on subscriptions;
create trigger trg_protect_sub_status before insert or update on subscriptions
  for each row execute function protect_plan_status();

drop trigger if exists trg_protect_memb_status on memberships;
create trigger trg_protect_memb_status before insert or update on memberships
  for each row execute function protect_plan_status();

-- ---------- 2) admin: activate or close a membership ----------
create or replace function admin_set_membership_status(p_memb uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare v_admin text; v_target text;
begin
  if not is_admin() then raise exception 'Admins only'; end if;
  if p_status not in ('active', 'closed') then raise exception 'Status must be active or closed'; end if;
  select coalesce(m.plan, '?') || ' for ' || coalesce(pr.full_name, 'user') into v_target
    from memberships m left join profiles pr on pr.id = m.user_id
    where m.id = p_memb and m.status = 'pending';
  if not found then raise exception 'Membership request not found or already handled'; end if;
  update memberships set status = p_status where id = p_memb;
  select full_name into v_admin from profiles where id = auth.uid();
  insert into admin_actions (admin_id, admin_name, action, target, reason)
    values (auth.uid(), v_admin, 'membership_' || p_status, v_target, null);
end $$;
